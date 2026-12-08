#!/usr/bin/env bash
set -euo pipefail

BIN="${1:-./build/door}"
BIN="$(realpath "$BIN")"

TMP="$(mktemp -d)"
SERVER_PID=""
ECHO_PID=""
HOLD_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  if [ -n "$ECHO_PID" ]; then kill "$ECHO_PID" 2>/dev/null || true; fi
  if [ -n "$HOLD_PID" ]; then kill "$HOLD_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

PORT=19310
TUNNEL_PORT=19311
BACKEND_PORT=19312
HOLD_PORT=19313

# 1. Start a private TCP echo backend + a long-lived hold backend (to test live kill-switch)
python3 - "$BACKEND_PORT" <<'PY' &
import socket, sys
port = int(sys.argv[1])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(8)
while True:
    c, _ = s.accept()
    data = c.recv(4096)
    if data:
        c.sendall(b"PRIVATE-ECHO:" + data)
    c.close()
PY
ECHO_PID=$!

python3 - "$HOLD_PORT" <<'PY' &
import socket, sys, time
port = int(sys.argv[1])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(8)
while True:
    c, _ = s.accept()
    c.sendall(b"READY\n")
    try:
        while c.recv(1024):
            pass
    except Exception:
        pass
    c.close()
PY
HOLD_PID=$!

# 2. Write a declarative door.dcf config
cat >"$TMP/door.dcf" <<EOF
name = "smoke-gw"
targets {
  "echo-open" {
    protocol = "tcp"
    address = "127.0.0.1:${BACKEND_PORT}"
    description = "Internal echo service"
    max_session_secs = 600
    require_approval = false
    record_session = true
    allowed_roles = ["dev", "admin"]
  }
  "prod-db" {
    protocol = "postgres"
    address = "127.0.0.1:${BACKEND_PORT}"
    description = "JIT-protected database"
    max_session_secs = 600
    require_approval = true
    record_session = true
    allowed_roles = ["dba", "admin"]
  }
  "hold-ssh" {
    protocol = "ssh"
    address = "127.0.0.1:${HOLD_PORT}"
    description = "Long-lived SSH target for kill-switch test"
    max_session_secs = 600
    require_approval = false
    record_session = true
    allowed_roles = ["admin"]
  }
}
EOF

# 3. Start door server
"$BIN" server --dev --bind 127.0.0.1 --port "$PORT" --tunnel-port "$TUNNEL_PORT" \
  --config "$TMP/door.dcf" --state "$TMP/door.db" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!

for _ in $(seq 1 50); do
  if curl -fsS "http://127.0.0.1:${PORT}/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

export DOOR_ADDR="http://127.0.0.1:${PORT}"
export DOOR_TOKEN="door-dev-admin"

# 4. Verify CLI works with zero external shell binaries (PATH=/nonexistent)
PATH=/nonexistent "$BIN" targets list | grep "echo-open" >/dev/null
PATH=/nonexistent "$BIN" targets list | grep "prod-db" >/dev/null

# 5. Create a scoped non-admin token for "bob" (role=dba) and verify RBAC enforcement
BOB_JSON="$(PATH=/nonexistent "$BIN" token create --subject bob --roles dba --ttl 600)"
BOB_TOK="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["token"])' "$BOB_JSON")"
[ -n "$BOB_TOK" ]

# bob (role=dba) MUST be denied on echo-open (allowed_roles=dev,admin)
DENY_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:${PORT}/v1/sessions/authorize" \
  -H "X-Door-Token: ${BOB_TOK}" -H 'Content-Type: application/json' -d '{"target":"echo-open","reason":"unauthorized"}')"
[ "$DENY_CODE" = "403" ]

# 6. JIT Break-Glass flow on prod-db: bob gets HTTP 202 pending approval request!
JIT_RESP="$(curl -s -w '\n%{http_code}' -X POST "http://127.0.0.1:${PORT}/v1/sessions/authorize" \
  -H "X-Door-Token: ${BOB_TOK}" -H 'Content-Type: application/json' -d '{"target":"prod-db","reason":"INC-42 schema hotfix"}')"
JIT_CODE="$(echo "$JIT_RESP" | tail -n1)"
JIT_BODY="$(echo "$JIT_RESP" | sed '$d')"
[ "$JIT_CODE" = "202" ]
REQ_ID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["request_id"])' "$JIT_BODY")"
[ -n "$REQ_ID" ]

# Admin approves bob's JIT request, which mints the single-use session grant directly!
AUTH_JSON="$(PATH=/nonexistent "$BIN" requests approve "$REQ_ID")"
echo "$AUTH_JSON" | grep '"approved":true' >/dev/null
SID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["session_id"])' "$AUTH_JSON")"
GRANT="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["grant_token"])' "$AUTH_JSON")"
[ -n "$SID" ] && [ -n "$GRANT" ]

# 7. Connect through live audited zero-trust TCP tunnel and verify payload + single-use replay rejection
python3 - "$TUNNEL_PORT" "$SID" "$GRANT" <<'PY'
import socket, sys
port, sid, grant = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(f"DOOR-V1 {sid} {grant}\n".encode())
line = b""
while not line.endswith(b"\n"):
    ch = s.recv(1)
    if not ch:
        break
    line += ch
assert line.strip() == b"OK", f"unexpected handshake: {line!r}"
s.sendall(b"SELECT version();")
resp = b""
while True:
    chunk = s.recv(4096)
    if not chunk:
        break
    resp += chunk
s.close()
assert resp == b"PRIVATE-ECHO:SELECT version();", f"unexpected tunnel resp: {resp!r}"

# Replay with same single-use grant MUST fail
s2 = socket.create_connection(("127.0.0.1", port), timeout=5)
s2.sendall(f"DOOR-V1 {sid} {grant}\n".encode())
line2 = s2.recv(256)
s2.close()
assert line2.startswith(b"ERR "), f"replay should have been rejected: {line2!r}"
PY

# 8. Verify session recording captured transcript
sleep 0.2
PATH=/nonexistent "$BIN" sessions recording "$SID" | grep "SELECT version();" >/dev/null

# 9. Test live kill-switch on an active hold-ssh session!
HOLD_AUTH="$(curl -fsS -X POST "http://127.0.0.1:${PORT}/v1/sessions/authorize" \
  -H "X-Door-Token: ${DOOR_TOKEN}" -H 'Content-Type: application/json' -d '{"target":"hold-ssh","reason":"kill test"}')"
HSID="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["session_id"])' "$HOLD_AUTH")"
HGRANT="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["grant_token"])' "$HOLD_AUTH")"

python3 - "$TUNNEL_PORT" "$HSID" "$HGRANT" "$BIN" "$DOOR_ADDR" "$DOOR_TOKEN" <<'PY'
import os, socket, subprocess, sys
port, sid, grant, bin_path, addr, tok = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(f"DOOR-V1 {sid} {grant}\n".encode())
line = b""
while not line.endswith(b"\n"):
    line += s.recv(1)
assert line.strip() == b"OK"
banner = s.recv(64)
assert b"READY" in banner
env = {"PATH": "/nonexistent", "DOOR_ADDR": addr, "DOOR_TOKEN": tok}
out = subprocess.check_output([bin_path, "sessions", "kill", sid], env=env, text=True)
assert "terminated" in out, f"unexpected kill output: {out}"
s.settimeout(3)
tail = s.recv(64)
s.close()
assert tail == b"", f"expected EOF after kill-switch, got {tail!r}"
PY

# 10. Verify SHA-256 tamper-evident audit chain & embedded Web UI
PATH=/nonexistent "$BIN" audit --verify | grep '"ok":true' >/dev/null
curl -fsS "http://127.0.0.1:${PORT}/ui" | grep "door" >/dev/null

echo "ALL SMOKE CHECKS PASSED ($("$BIN" version))"
