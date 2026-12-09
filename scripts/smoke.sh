#!/usr/bin/env bash
set -euo pipefail

BIN="${1:-./build/door}"
BIN="$(realpath "$BIN")"

TMP="$(mktemp -d)"
SERVER_PID=""
ECHO_PID=""
HOLD_PID=""
CONNECT_PID=""
CONN_PIDS=""
cleanup() {
  for p in $CONN_PIDS; do kill "$p" 2>/dev/null || true; done
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  if [ -n "$CONNECT_PID" ]; then kill "$CONNECT_PID" 2>/dev/null || true; fi
  if [ -n "$ECHO_PID" ]; then kill "$ECHO_PID" 2>/dev/null || true; fi
  if [ -n "$HOLD_PID" ]; then kill "$HOLD_PID" 2>/dev/null || true; fi
  chmod -R u+rwx "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# 0. --help / -h on every subcommand prints its usage, exits 0 and has no side effects: it
#    creates no state DB or schema files, and starts no listener (a server that started would
#    not exit). Each runs in an empty directory that is also its HOME.
HELPDIR="$TMP/help"
mkdir -p "$HELPDIR"
help_check() {
  (cd "$HELPDIR" && HOME="$HELPDIR" XDG_CONFIG_HOME="$HELPDIR/xdg" PATH=/nonexistent \
    DOOR_ADDR=http://127.0.0.1:1 exec "$BIN" "$@") >"$TMP/help.out" 2>&1 &
  local hp=$!
  for _ in $(seq 1 50); do
    if ! kill -0 "$hp" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if kill -0 "$hp" 2>/dev/null; then
    kill "$hp" 2>/dev/null || true
    echo "door $* did not exit (started a server?)" >&2
    exit 1
  fi
  local rc=0
  wait "$hp" || rc=$?
  if [ "$rc" != "0" ]; then echo "door $* exited $rc" >&2; cat "$TMP/help.out" >&2; exit 1; fi
  if ! grep -i 'usage' "$TMP/help.out" >/dev/null; then echo "door $* printed no usage" >&2; exit 1; fi
  if [ -n "$(ls -A "$HELPDIR")" ]; then echo "door $* created files: $(ls -A "$HELPDIR")" >&2; exit 1; fi
}
for c in server targets connect sessions requests token tokens connector connectors audit validate schemas version help; do
  help_check "$c" --help
  help_check "$c" -h
done
help_check server --port 19398 --tunnel-port 19399 --connector-port 0 --dev --help
help_check connector run --gateway 127.0.0.1:1 --insecure-dev --help
help_check targets add x 127.0.0.1:1 -h
help_check connect echo-open --listen-port 19397 --help
help_check help server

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
import socket, sys, threading
port = int(sys.argv[1])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(8)
def hold(c):
    try:
        c.sendall(b"READY\n")
        while c.recv(1024):
            pass
    except Exception:
        pass
    c.close()
while True:
    c, _ = s.accept()
    threading.Thread(target=hold, args=(c,), daemon=True).start()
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
  "no-roles" {
    protocol = "tcp"
    address = "127.0.0.1:${BACKEND_PORT}"
    description = "Declares no allowed_roles, so it must default to admin-only"
  }
}
EOF

wait_health() {
  for _ in $(seq 1 50); do
    if curl -fsS "http://127.0.0.1:$1/v1/health" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  return 1
}

stop_server() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}

# jget JSON KEY: print one top-level field ("" when absent).
jget() {
  python3 -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2], ""); print(json.dumps(v) if isinstance(v,(bool,list,dict)) else v)' "$1" "$2"
}

# http_code METHOD PATH TOKEN [BODY]: print only the HTTP status code.
http_code() {
  curl -s -o /dev/null -w '%{http_code}' -X "$1" "${DOOR_ADDR}$2" \
    -H "X-Door-Token: $3" -H 'Content-Type: application/json' ${4:+-d "$4"}
}

# 3. Start door server
"$BIN" server --dev --bind 127.0.0.1 --port "$PORT" --tunnel-port "$TUNNEL_PORT" --connector-port 19321 \
  --config "$TMP/door.dcf" --state "$TMP/door.db" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!
wait_health "$PORT"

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

# Unknown request ids are a 404 for both approve and deny.
[ "$(http_code POST /v1/requests/req_nope/approve "$DOOR_TOKEN" '{}')" = "404" ]
[ "$(http_code POST /v1/requests/req_nope/deny "$DOOR_TOKEN" '{}')" = "404" ]

# While pending, bob sees the request but no grant.
PENDING="$(curl -fsS "${DOOR_ADDR}/v1/requests/${REQ_ID}" -H "X-Door-Token: ${BOB_TOK}")"
[ "$(jget "$PENDING" status)" = "pending" ]
[ -z "$(jget "$PENDING" grant_token)" ]

# Admin approves bob's JIT request. The approver never sees the grant.
AUTH_JSON="$(PATH=/nonexistent "$BIN" requests approve "$REQ_ID")"
echo "$AUTH_JSON" | grep '"approved":true' >/dev/null
[ -z "$(jget "$AUTH_JSON" grant_token)" ]
SID="$(jget "$AUTH_JSON" session_id)"
[ -n "$SID" ]

# Approving again is a 409 and mints no second session.
[ "$(http_code POST "/v1/requests/${REQ_ID}/approve" "$DOOR_TOKEN" '{}')" = "409" ]
[ "$(curl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | grep -o '"target_name":"prod-db"' | wc -l | tr -d ' ')" = "1" ]

# The admin's view of the request carries no grant; the requester picks it up exactly once.
ADMIN_VIEW="$(curl -fsS "${DOOR_ADDR}/v1/requests/${REQ_ID}" -H "X-Door-Token: ${DOOR_TOKEN}")"
[ -z "$(jget "$ADMIN_VIEW" grant_token)" ]
# Another token with bob's subject cannot collect the grant: only the requesting token can.
BOB2_TOK="$(jget "$(PATH=/nonexistent "$BIN" token create --subject bob --roles dba --ttl 600)" token)"
[ -n "$BOB2_TOK" ]
[ "$(http_code GET "/v1/requests/${REQ_ID}" "$BOB2_TOK")" = "403" ]
PICKUP="$(curl -fsS "${DOOR_ADDR}/v1/requests/${REQ_ID}" -H "X-Door-Token: ${BOB_TOK}")"
[ "$(jget "$PICKUP" status)" = "approved" ]
[ "$(jget "$PICKUP" session_id)" = "$SID" ]
GRANT="$(jget "$PICKUP" grant_token)"
[ -n "$GRANT" ]
PICKUP2="$(curl -fsS "${DOOR_ADDR}/v1/requests/${REQ_ID}" -H "X-Door-Token: ${BOB_TOK}")"
[ -z "$(jget "$PICKUP2" grant_token)" ]
[ "$(jget "$PICKUP2" grant_picked_up)" = "true" ]

# Denying a pending request works once; a second deny is a 409.
DENY_RESP="$(curl -s -X POST "${DOOR_ADDR}/v1/sessions/authorize" -H "X-Door-Token: ${BOB_TOK}" \
  -H 'Content-Type: application/json' -d '{"target":"prod-db","reason":"to be denied"}')"
DENY_REQ="$(jget "$DENY_RESP" request_id)"
[ "$(http_code POST "/v1/requests/${DENY_REQ}/deny" "$DOOR_TOKEN" '{}')" = "200" ]
[ "$(http_code POST "/v1/requests/${DENY_REQ}/deny" "$DOOR_TOKEN" '{}')" = "409" ]
[ "$(http_code POST "/v1/requests/${DENY_REQ}/approve" "$DOOR_TOKEN" '{}')" = "409" ]

# Denying an already-approved request revokes its session, so its grant no longer works.
REV_RESP="$(curl -s -X POST "${DOOR_ADDR}/v1/sessions/authorize" -H "X-Door-Token: ${BOB_TOK}" \
  -H 'Content-Type: application/json' -d '{"target":"prod-db","reason":"approve then revoke"}')"
REV_REQ="$(jget "$REV_RESP" request_id)"
REV_SID="$(jget "$(PATH=/nonexistent "$BIN" requests approve "$REV_REQ")" session_id)"
REV_GRANT="$(jget "$(curl -fsS "${DOOR_ADDR}/v1/requests/${REV_REQ}" -H "X-Door-Token: ${BOB_TOK}")" grant_token)"
[ -n "$REV_GRANT" ]
REVOKED="$(PATH=/nonexistent "$BIN" requests deny "$REV_REQ")"
[ "$(jget "$REVOKED" revoked_session)" = "$REV_SID" ]
[ "$(jget "$(curl -fsS "${DOOR_ADDR}/v1/requests/${REV_REQ}" -H "X-Door-Token: ${BOB_TOK}")" status)" = "revoked" ]
python3 - "$TUNNEL_PORT" "$REV_SID" "$REV_GRANT" <<'PY'
import socket, sys
port, sid, grant = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=5)
s.sendall(f"DOOR-V1 {sid} {grant}\n".encode())
line = s.recv(256)
s.close()
assert line.startswith(b"ERR "), f"revoked JIT session must be refused: {line!r}"
PY

# A request against a target that has since been deleted is a 404 on approve.
GONE_RESP="$(curl -s -X POST "${DOOR_ADDR}/v1/targets" -H "X-Door-Token: ${DOOR_TOKEN}" -H 'Content-Type: application/json' \
  -d "{\"name\":\"temp-jit\",\"address\":\"127.0.0.1:${BACKEND_PORT}\",\"require_approval\":true,\"allowed_roles\":\"dba\"}")"
echo "$GONE_RESP" | grep '"ok":true' >/dev/null
GONE_REQ="$(jget "$(curl -s -X POST "${DOOR_ADDR}/v1/sessions/authorize" -H "X-Door-Token: ${BOB_TOK}" \
  -H 'Content-Type: application/json' -d '{"target":"temp-jit","reason":"x"}')" request_id)"
PATH=/nonexistent "$BIN" targets rm temp-jit >/dev/null
[ "$(http_code POST "/v1/requests/${GONE_REQ}/approve" "$DOOR_TOKEN" '{}')" = "404" ]

# RBAC is re-checked on approve: the target no longer allows the requester's role.
curl -fsS -X POST "${DOOR_ADDR}/v1/targets" -H "X-Door-Token: ${DOOR_TOKEN}" -H 'Content-Type: application/json' \
  -d "{\"name\":\"temp-jit\",\"address\":\"127.0.0.1:${BACKEND_PORT}\",\"require_approval\":true,\"allowed_roles\":\"dba\"}" >/dev/null
RBAC_REQ="$(jget "$(curl -s -X POST "${DOOR_ADDR}/v1/sessions/authorize" -H "X-Door-Token: ${BOB_TOK}" \
  -H 'Content-Type: application/json' -d '{"target":"temp-jit","reason":"x"}')" request_id)"
curl -fsS -X POST "${DOOR_ADDR}/v1/targets" -H "X-Door-Token: ${DOOR_TOKEN}" -H 'Content-Type: application/json' \
  -d "{\"name\":\"temp-jit\",\"address\":\"127.0.0.1:${BACKEND_PORT}\",\"require_approval\":true,\"allowed_roles\":\"sre\"}" >/dev/null
[ "$(http_code POST "/v1/requests/${RBAC_REQ}/approve" "$DOOR_TOKEN" '{}')" = "403" ]
PATH=/nonexistent "$BIN" targets rm temp-jit >/dev/null

# `door connect` as the requester waits for approval, picks up the grant and opens the tunnel.
LISTEN_PORT=19316
DOOR_TOKEN="$BOB_TOK" PATH=/nonexistent "$BIN" connect prod-db --listen-port "$LISTEN_PORT" --wait 60 \
  --reason "connect picks up grant" >"$TMP/connect.log" 2>&1 &
CONNECT_PID=$!
CONNECT_REQ=""
for _ in $(seq 1 50); do
  CONNECT_REQ="$(grep -o 'req_[0-9a-f]*' "$TMP/connect.log" | head -n1 || true)"
  if [ -n "$CONNECT_REQ" ]; then break; fi
  sleep 0.1
done
[ -n "$CONNECT_REQ" ]
PATH=/nonexistent "$BIN" requests approve "$CONNECT_REQ" | grep '"approved":true' >/dev/null
for _ in $(seq 1 100); do
  if grep 'door tunnel ready' "$TMP/connect.log" >/dev/null; then break; fi
  sleep 0.1
done
grep 'door tunnel ready' "$TMP/connect.log" >/dev/null
python3 - "$LISTEN_PORT" <<'PY'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5)
s.sendall(b"via-connect")
resp = b""
while True:
    chunk = s.recv(4096)
    if not chunk:
        break
    resp += chunk
s.close()
assert resp == b"PRIVATE-ECHO:via-connect", f"unexpected connect resp: {resp!r}"
PY
wait "$CONNECT_PID"
CONNECT_PID=""
grep 'approval-gated sessions carry one connection' "$TMP/connect.log" >/dev/null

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

# 10. Verify SHA-256 tamper-evident audit chain (with its head exposed) & embedded Web UI
VERIFY1="$(PATH=/nonexistent "$BIN" audit --verify)"
echo "$VERIFY1" | grep '"ok":true' >/dev/null
[ -n "$(jget "$VERIFY1" head_hash)" ]
[ "$(jget "$VERIFY1" last_id)" -gt 0 ]
[ "$(jget "$VERIFY1" checkpoint)" = "meta" ]
curl -fsS "http://127.0.0.1:${PORT}/ui" | grep "door" >/dev/null

# 11. Recordings and the session/request/audit lists are scoped to the caller.
[ "$(http_code GET "/v1/sessions/${HSID}/recording" "$BOB_TOK")" = "403" ]
[ "$(http_code GET "/v1/sessions/${SID}/recording" "$BOB_TOK")" = "200" ]
BOB_SESS="$(curl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${BOB_TOK}")"
echo "$BOB_SESS" | grep "$SID" >/dev/null
if echo "$BOB_SESS" | grep "$HSID" >/dev/null; then echo "bob can list admin's session" >&2; exit 1; fi
python3 - "$BOB_SESS" "$(curl -fsS "${DOOR_ADDR}/v1/requests" -H "X-Door-Token: ${BOB_TOK}")" \
  "$(curl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${BOB_TOK}")" <<'PY'
import json, sys
sess, reqs, audit = (json.loads(a) for a in sys.argv[1:4])
assert sess["sessions"] and all(s["subject"] == "bob" for s in sess["sessions"]), sess
assert reqs["requests"] and all(r["subject"] == "bob" for r in reqs["requests"]), reqs
assert audit["audit"] and all(a["subject"] == "bob" for a in audit["audit"]), audit
PY
curl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | grep '"subject":"root"' >/dev/null

# 12. A config target without allowed_roles is admin-only.
NOROLES="$(curl -fsS "${DOOR_ADDR}/v1/targets" -H "X-Door-Token: ${DOOR_TOKEN}")"
python3 - "$NOROLES" <<'PY'
import json, sys
t = {x["name"]: x for x in json.loads(sys.argv[1])["targets"]}
assert t["no-roles"]["allowed_roles"] == "admin", t["no-roles"]
assert t["no-roles"]["source"] == "config", t["no-roles"]
PY
[ "$(http_code POST /v1/sessions/authorize "$BOB_TOK" '{"target":"no-roles","reason":"x"}')" = "403" ]

# 13. TTLs are validated and field types are strict (400, never a silent default).
[ "$(http_code POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":-1}')" = "400" ]
[ "$(http_code POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":0}')" = "400" ]
[ "$(http_code POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":9223372036854775807}')" = "400" ]
[ "$(http_code POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":"10"}')" = "400" ]
[ "$(http_code POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":1.5}')" = "400" ]
[ "$(http_code POST /v1/targets "$DOOR_TOKEN" '{"name":"bad","address":"127.0.0.1:1","max_session_secs":9223372036854775807}')" = "400" ]
[ "$(http_code POST /v1/targets "$DOOR_TOKEN" '{"name":"bad","address":"127.0.0.1:1","max_session_secs":-5}')" = "400" ]
[ "$(http_code POST /v1/targets "$DOOR_TOKEN" '{"name":"bad","address":"127.0.0.1:1","require_approval":"true"}')" = "400" ]
[ "$(http_code POST /v1/sessions/authorize "$DOOR_TOKEN" '{"target":["echo-open"]}')" = "400" ]
NOEXP="$(curl -fsS -X POST "${DOOR_ADDR}/v1/tokens" -H "X-Door-Token: ${DOOR_TOKEN}" -H 'Content-Type: application/json' \
  -d '{"subject":"svc","roles":"dba","no_expiry":true}')"
[ "$(jget "$NOEXP" expires_at)" = "0" ]
if PATH=/nonexistent "$BIN" token create --subject x --ttl -5 >/dev/null 2>&1; then echo "negative --ttl accepted" >&2; exit 1; fi

# 14. max_session_secs is enforced on a live tunnel, not just at the handshake.
curl -fsS -X POST "${DOOR_ADDR}/v1/targets" -H "X-Door-Token: ${DOOR_TOKEN}" -H 'Content-Type: application/json' \
  -d "{\"name\":\"short-hold\",\"address\":\"127.0.0.1:${HOLD_PORT}\",\"max_session_secs\":2,\"allowed_roles\":\"admin\"}" >/dev/null
SHORT_AUTH="$(curl -fsS -X POST "${DOOR_ADDR}/v1/sessions/authorize" -H "X-Door-Token: ${DOOR_TOKEN}" \
  -H 'Content-Type: application/json' -d '{"target":"short-hold","reason":"deadline test"}')"
SSID="$(jget "$SHORT_AUTH" session_id)"
python3 - "$TUNNEL_PORT" "$SSID" "$(jget "$SHORT_AUTH" grant_token)" <<'PY'
import socket, sys, time
port, sid, grant = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=10)
s.sendall(f"DOOR-V1 {sid} {grant}\n".encode())
line = b""
while not line.endswith(b"\n"):
    line += s.recv(1)
assert line.strip() == b"OK", line
assert b"READY" in s.recv(64)
start = time.time()
tail = s.recv(64)
s.close()
assert tail == b"", f"expected EOF at the session deadline, got {tail!r}"
assert time.time() - start < 6, "tunnel outlived max_session_secs"
PY
sleep 0.3
curl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = {x["id"]: x for x in json.load(sys.stdin)["sessions"]}
assert s[sys.argv[1]]["status"] == "expired", s[sys.argv[1]]' "$SSID"

# 14b. `door connect` keeps listening: each local connection, sequential or concurrent, runs over
#      its own new session; the kill switch cuts one tunnel without stopping the listener.
KEEP_PORT=19324
PATH=/nonexistent "$BIN" connect echo-open --listen-port "$KEEP_PORT" --reason keep >"$TMP/keep.log" 2>&1 &
KEEP_PID=$!
CONN_PIDS="$CONN_PIDS $KEEP_PID"
for _ in $(seq 1 50); do
  if grep 'door tunnel ready' "$TMP/keep.log" >/dev/null; then break; fi
  sleep 0.1
done
grep 'door tunnel ready' "$TMP/keep.log" >/dev/null
python3 - "$KEEP_PORT" <<'PY'
import socket, sys, threading
port = int(sys.argv[1])
def echo(msg):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.sendall(msg)
    resp = b""
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        resp += chunk
    s.close()
    return resp
for m in (b"seq-1", b"seq-2"):
    r = echo(m)
    assert r == b"PRIVATE-ECHO:" + m, f"sequential {m!r}: {r!r}"
out = {}
ts = [threading.Thread(target=lambda m=m: out.__setitem__(m, echo(m))) for m in (b"par-1", b"par-2")]
for t in ts:
    t.start()
for t in ts:
    t.join()
for m in (b"par-1", b"par-2"):
    assert out.get(m) == b"PRIVATE-ECHO:" + m, f"concurrent: {out!r}"
PY
kill -0 "$KEEP_PID"
KEEP_SIDS="$(sed -n 's/^door: connection -> session \([^ ]*\) .*/\1/p' "$TMP/keep.log" | sort -u)"
[ "$(echo "$KEEP_SIDS" | wc -l | tr -d ' ')" = "4" ]
sleep 0.3
curl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
want = set(sys.argv[1].split())
s = {x["id"]: x for x in json.load(sys.stdin)["sessions"]}
for sid in want:
    assert s[sid]["status"] == "closed" and s[sid]["target_name"] == "echo-open", s.get(sid)' "$KEEP_SIDS"

PATH=/nonexistent "$BIN" connect hold-ssh --listen-port $((KEEP_PORT + 1)) --reason keep-kill >"$TMP/keep-kill.log" 2>&1 &
KEEPK_PID=$!
CONN_PIDS="$CONN_PIDS $KEEPK_PID"
for _ in $(seq 1 50); do
  if grep 'door tunnel ready' "$TMP/keep-kill.log" >/dev/null; then break; fi
  sleep 0.1
done
python3 - $((KEEP_PORT + 1)) "$TMP/keep-kill.log" "$BIN" <<'PY'
import os, re, socket, subprocess, sys, time
port, log, bin_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
def sids():
    with open(log) as f:
        return re.findall(r"^door: connection -> session (\S+) ", f.read(), re.M)
def open_one(n):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    assert b"READY" in s.recv(64)
    for _ in range(50):
        if len(sids()) >= n:
            break
        time.sleep(0.1)
    return s, sids()[n - 1]
a, sid_a = open_one(1)
b, sid_b = open_one(2)
assert sid_a != sid_b, (sid_a, sid_b)
out = subprocess.check_output([bin_path, "sessions", "kill", sid_a], env=dict(os.environ, PATH="/nonexistent"), text=True)
assert "terminated" in out, out
a.settimeout(5)
assert a.recv(64) == b"", "killed tunnel survived the kill switch"
a.close()
b.settimeout(1)
try:
    tail = b.recv(64)
    raise AssertionError(f"the other tunnel was cut too: {tail!r}")
except socket.timeout:
    pass
b.close()
c, sid_c = open_one(3)
assert sid_c not in (sid_a, sid_b)
c.close()
PY
kill -0 "$KEEPK_PID"
kill "$KEEP_PID" "$KEEPK_PID" 2>/dev/null || true
wait "$KEEP_PID" 2>/dev/null || true
wait "$KEEPK_PID" 2>/dev/null || true

# 15. Token revocation through the CLI and API.
BOB_ID="$(jget "$BOB_JSON" id)"
PATH=/nonexistent "$BIN" token revoke "$BOB_ID" | grep '"revoked":true' >/dev/null
[ "$(http_code GET /v1/sessions "$BOB_TOK")" = "401" ]
PATH=/nonexistent "$BIN" token list | grep "\"id\":\"${BOB_ID}\"[^}]*\"revoked\":true" >/dev/null
if PATH=/nonexistent "$BIN" token revoke dtok_missing >/dev/null 2>&1; then echo "revoking unknown token succeeded" >&2; exit 1; fi
[ "$(http_code POST /v1/tokens/dtok_missing/revoke "$DOOR_TOKEN" '{}')" = "404" ]

# 16. Restart WITHOUT --dev (and without --admin-token) on the same state DB, with hold-ssh
#     removed from door.dcf, authenticating with an API-issued admin token:
#     the dev token is revoked, the undeclared config target is deleted (and audited),
#     API-created targets survive, and the audit head is anchored to a sidecar file.
ADMIN2="$(jget "$(PATH=/nonexistent "$BIN" token create --subject ops --roles admin --ttl 3600)" token)"
[ -n "$ADMIN2" ]
stop_server
"$BIN" server --admin-token door-dev-admin --state "$TMP/door.db" --port 19317 --tunnel-port 19320 --connector-port 0 >"$TMP/refuse.log" 2>&1 &
REFUSE_PID=$!
for _ in $(seq 1 50); do
  if ! kill -0 "$REFUSE_PID" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$REFUSE_PID" 2>/dev/null; then
  kill "$REFUSE_PID"; echo "non-dev server accepted the well-known dev admin token" >&2; exit 1
fi
REFUSE_RC=0
wait "$REFUSE_PID" || REFUSE_RC=$?
[ "$REFUSE_RC" = "2" ]
grep 'refusing the well-known dev admin token' "$TMP/refuse.log" >/dev/null
python3 - "$TMP/door.dcf" <<'PY'
import re, sys
p = sys.argv[1]
src = open(p).read()
src = re.sub(r'  "hold-ssh" \{.*?\n  \}\n', "", src, flags=re.S)
assert "hold-ssh" not in src
open(p, "w").write(src)
PY
PORT2=19318
TUNNEL_PORT2=19319
# The anchor lives in its own directory so a later check can make it unwritable.
mkdir -p "$TMP/anchor"
start_nondev() {
  "$BIN" server --bind 127.0.0.1 --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" --connector-port 19322 \
    --config "$TMP/door.dcf" --state "$TMP/door.db" --audit-anchor "$TMP/anchor/audit.anchor" >>"$TMP/server2.log" 2>&1 &
  SERVER_PID=$!
  wait_health "$PORT2"
}
start_nondev
export DOOR_ADDR="http://127.0.0.1:${PORT2}"
grep 'revoked the well-known --dev admin token' "$TMP/server2.log" >/dev/null
[ "$(http_code GET /v1/targets door-dev-admin)" = "401" ]
export DOOR_TOKEN="$ADMIN2"
TARGETS2="$(PATH=/nonexistent "$BIN" targets list)"
if echo "$TARGETS2" | grep '"hold-ssh"' >/dev/null; then echo "removed config target still present" >&2; exit 1; fi
echo "$TARGETS2" | grep '"echo-open"' >/dev/null
echo "$TARGETS2" | grep '"short-hold"' >/dev/null
curl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
a = json.load(sys.stdin)["audit"]
assert any(r["action"] == "target_delete" and r["target"] == "hold-ssh" and r["subject"] == "config" for r in a), a
assert any(r["action"] == "token_revoke" and r["subject"] == "system" for r in a), a'
VERIFY2="$(PATH=/nonexistent "$BIN" audit --verify)"
echo "$VERIFY2" | grep '"ok":true' >/dev/null
[ "$(jget "$VERIFY2" checkpoint)" = "meta+file" ]
[ "$(jget "$VERIFY2" last_id) $(jget "$VERIFY2" count) $(jget "$VERIFY2" head_hash)" = "$(cat "$TMP/anchor/audit.anchor")" ]

# 17. Truncating the newest audit rows is detected, and stays detected after new writes.
stop_server
python3 - "$TMP/door.db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("DELETE FROM audit_log WHERE id = (SELECT MAX(id) FROM audit_log)")
# A request left pending by a door before 0.3.0: no requester credential was recorded.
db.execute("INSERT INTO access_requests (id, subject, target_name, reason, status, created_at) VALUES ('req_legacy', 'bob', 'prod-db', 'old', 'pending', 1)")
db.commit()
PY
start_nondev
LEGACY="$(curl -s -w '\n%{http_code}' -X POST "${DOOR_ADDR}/v1/requests/req_legacy/approve" -H "X-Door-Token: ${DOOR_TOKEN}" \
  -H 'Content-Type: application/json' -d '{}')"
[ "$(echo "$LEGACY" | tail -n1)" = "409" ]
echo "$LEGACY" | grep 'predates door 0.3.0 and must be made again' >/dev/null
PATH=/nonexistent "$BIN" token create --subject carol --roles dba --ttl 60 >/dev/null
VERIFY3="$(curl -s "${DOOR_ADDR}/v1/audit/verify" -H "X-Door-Token: ${DOOR_TOKEN}")"
echo "$VERIFY3" | grep '"ok":false' >/dev/null
echo "$VERIFY3" | grep 'checkpoint' >/dev/null

# 18. After investigating, an admin re-anchors by confirming the reported head; a wrong
#     hash is refused, and the re-anchor itself is audited.
if PATH=/nonexistent "$BIN" audit reanchor --confirm 0000 >/dev/null 2>&1; then echo "re-anchor accepted a wrong head hash" >&2; exit 1; fi
PATH=/nonexistent "$BIN" audit reanchor --confirm "$(jget "$VERIFY3" head_hash)" | grep '"reanchored":true' >/dev/null
VERIFY4="$(PATH=/nonexistent "$BIN" audit --verify)"
echo "$VERIFY4" | grep '"ok":true' >/dev/null
[ "$(jget "$VERIFY4" last_id) $(jget "$VERIFY4" count) $(jget "$VERIFY4" head_hash)" = "$(cat "$TMP/anchor/audit.anchor")" ]
curl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | grep '"action":"audit_reanchor"' >/dev/null

# 19. A failed anchor update is warned about, verify then reports the anchor stale, and
#     reanchor repairs it. (root ignores directory permissions, so this needs a normal user.)
if [ "$(id -u)" != "0" ]; then
  chmod 500 "$TMP/anchor"
  PATH=/nonexistent "$BIN" token create --subject dave --roles dba --ttl 60 >/dev/null
  chmod 700 "$TMP/anchor"
  grep 'warning: failed to update audit anchor file' "$TMP/server2.log" >/dev/null
  STALE="$(curl -s "${DOOR_ADDR}/v1/audit/verify" -H "X-Door-Token: ${DOOR_TOKEN}")"
  echo "$STALE" | grep '"ok":false' >/dev/null
  echo "$STALE" | grep 'audit anchor file is stale' >/dev/null
  PATH=/nonexistent "$BIN" audit reanchor --confirm "$(jget "$STALE" head_hash)" | grep '"reanchored":true' >/dev/null
  VERIFY5="$(PATH=/nonexistent "$BIN" audit --verify)"
  echo "$VERIFY5" | grep '"ok":true' >/dev/null
  [ "$(jget "$VERIFY5" last_id) $(jget "$VERIFY5" count) $(jget "$VERIFY5" head_hash)" = "$(cat "$TMP/anchor/audit.anchor")" ]
fi

# 20. A revoked --admin-token stays revoked across restarts; only a new value rotates it.
#     A pre-created empty anchor file is initialised on start instead of failing verify.
stop_server
start_admin() {
  DOOR_ADMIN_TOKEN="$1" "$BIN" server --bind 127.0.0.1 --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" --connector-port 19322 \
    --state "$TMP/door.db" --audit-anchor "$TMP/anchor/fresh.anchor" >>"$TMP/server3.log" 2>&1 &
  SERVER_PID=$!
}
: >"$TMP/anchor/fresh.anchor"
start_admin smoke-admin-1
wait_health "$PORT2"
[ -s "$TMP/anchor/fresh.anchor" ]
[ "$(http_code GET /v1/whoami smoke-admin-1)" = "200" ]
DOOR_TOKEN=smoke-admin-1 PATH=/nonexistent "$BIN" audit --verify | grep '"ok":true' >/dev/null
[ "$(http_code POST /v1/tokens/admin/revoke "$DOOR_TOKEN" '{}')" = "200" ]
[ "$(http_code GET /v1/whoami smoke-admin-1)" = "401" ]
stop_server
start_admin smoke-admin-1
for _ in $(seq 1 50); do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$SERVER_PID" 2>/dev/null; then echo "a revoked admin token was re-enabled by a restart" >&2; exit 1; fi
REVOKED_RC=0
wait "$SERVER_PID" || REVOKED_RC=$?
SERVER_PID=""
[ "$REVOKED_RC" = "2" ]
grep 'the configured admin token was revoked; set a new --admin-token / DOOR_ADMIN_TOKEN' "$TMP/server3.log" >/dev/null
start_admin smoke-admin-2
wait_health "$PORT2"
[ "$(http_code GET /v1/whoami smoke-admin-2)" = "200" ]
[ "$(http_code GET /v1/whoami smoke-admin-1)" = "401" ]

# 21. Outbound connectors and TLS: a gateway serving TLS on every port (Linux; macOS builds
#     of door cannot serve TLS, so there the gateway is plain and connectors use
#     --insecure-dev), connectors that dial out and listen on no port, `via` targets reached
#     only through a connector, the kill switch, connector allowlists, failover, revocation,
#     certificate pins, connectors refusing a plain-TCP gateway, and UDP targets (direct and
#     through a connector) over the same tunnels.
stop_server
CPORT=19330
CTUNNEL=19331
CCONN=19332
CECHO=19333
CHOLD=19334
CFAKE=19336
CECHO6=19337
CUDP=19338
GW_CA=""
CONN_TLS="--insecure-dev"
SCHEME="http"
TLS_FLAGS=""
if [ "$(uname)" != "Darwin" ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=localhost" \
    -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" -keyout "$TMP/gw.key" -out "$TMP/gw.crt" >/dev/null 2>&1
  GW_CA="$TMP/gw.crt"
  CONN_TLS="--ca $GW_CA"
  SCHEME="https"
  TLS_FLAGS="--tls-cert $TMP/gw.crt --tls-key $TMP/gw.key"
fi
ccurl() {
  if [ -n "$GW_CA" ]; then curl --cacert "$GW_CA" "$@"; else curl "$@"; fi
}
python3 - "$CECHO" "$CHOLD" <<'PY' &
import socket, sys, threading
def serve(port, hold):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
    s.listen(16)
    while True:
        c, _ = s.accept()
        def one(c=c):
            try:
                if hold:
                    c.sendall(b"READY\n")
                    while c.recv(1024):
                        pass
                else:
                    data = c.recv(4096)
                    if data:
                        c.sendall(b"PRIVATE-ECHO:" + data)
            except Exception:
                pass
            c.close()
        threading.Thread(target=one, daemon=True).start()
threading.Thread(target=serve, args=(int(sys.argv[2]), True), daemon=True).start()
serve(int(sys.argv[1]), False)
PY
CONN_PIDS="$CONN_PIDS $!"
# An IPv6-only echo target on [::1] (skipped where the host has no IPv6 loopback).
HAVE_V6=0
if python3 -c 'import socket; s = socket.socket(socket.AF_INET6); s.bind(("::1", 0))' 2>/dev/null; then
  HAVE_V6=1
  python3 - "$CECHO6" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_INET6)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("::1", int(sys.argv[1])))
s.listen(16)
while True:
    c, _ = s.accept()
    data = c.recv(4096)
    if data:
        c.sendall(b"V6-ECHO:" + data)
    c.close()
PY
  CONN_PIDS="$CONN_PIDS $!"
fi

# A UDP echo target (for syslog-style UDP targets).
python3 - "$CUDP" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", int(sys.argv[1])))
while True:
    data, peer = s.recvfrom(65535)
    s.sendto(b"UDP-ECHO:" + data, peer)
PY
CONN_PIDS="$CONN_PIDS $!"

CADMIN="smoke-conn-admin"
# shellcheck disable=SC2086
DOOR_ADMIN_TOKEN="$CADMIN" "$BIN" server --bind 127.0.0.1 --port "$CPORT" --tunnel-port "$CTUNNEL" \
  --connector-port "$CCONN" --connector-heartbeat 1 --state "$TMP/conn.db" $TLS_FLAGS >"$TMP/conn-server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
  if ccurl -fsS "${SCHEME}://127.0.0.1:${CPORT}/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
ccurl -fsS "${SCHEME}://127.0.0.1:${CPORT}/v1/health" | grep "\"connector_port\":${CCONN}" >/dev/null
# Every URL in the startup output uses the scheme the gateway actually serves.
grep "door admin token ready (ui=${SCHEME}://127.0.0.1:${CPORT}/ui)" "$TMP/conn-server.log" >/dev/null
grep "door gateway listening on ${SCHEME}://127.0.0.1:${CPORT} " "$TMP/conn-server.log" >/dev/null
if [ "$SCHEME" = "https" ] && grep 'http://' "$TMP/conn-server.log" >/dev/null; then echo "TLS gateway printed an http:// URL" >&2; exit 1; fi
export DOOR_ADDR="${SCHEME}://127.0.0.1:${CPORT}"
export DOOR_TOKEN="$CADMIN"
if [ -n "$GW_CA" ]; then
  export DOOR_CA="$GW_CA"
  # Without --ca / DOOR_CA the self-signed gateway is not trusted.
  if DOOR_CA= PATH=/nonexistent "$BIN" connector list >"$TMP/untrusted.log" 2>&1; then echo "untrusted gateway certificate accepted" >&2; exit 1; fi
  grep 'not trusted' "$TMP/untrusted.log" >/dev/null
  # A pin alone is enough when it matches, and a wrong pin is refused even with a trusted CA.
  GW_PIN="$(sed -n 's/.*DOOR_PIN): *\(sha256:[0-9a-f]*\).*/\1/p' "$TMP/conn-server.log" | head -n1)"
  OSSL_PIN="sha256:$(openssl x509 -pubkey -noout -in "$GW_CA" | openssl pkey -pubin -outform der | openssl dgst -sha256 -hex | sed 's/^.*= *//')"
  [ "$GW_PIN" = "$OSSL_PIN" ]
  DOOR_CA= DOOR_PIN="$GW_PIN" PATH=/nonexistent "$BIN" connector list | grep '"connectors"' >/dev/null
  BAD_PIN="sha256:0000000000000000000000000000000000000000000000000000000000000001"
  if PATH=/nonexistent "$BIN" connector list --pin "$BAD_PIN" >"$TMP/badpin.log" 2>&1; then echo "wrong --pin accepted" >&2; exit 1; fi
  grep 'pin mismatch' "$TMP/badpin.log" >/dev/null
fi

# Connectors: one-time tokens, never shown again, refused while active.
TOK_A="$(jget "$(PATH=/nonexistent "$BIN" connector create c-a)" token)"
TOK_B="$(jget "$(PATH=/nonexistent "$BIN" connector create c-b)" token)"
case "$TOK_A" in dcn_*) ;; *) echo "bad connector token" >&2; exit 1 ;; esac
if PATH=/nonexistent "$BIN" connector create c-a >/dev/null 2>&1; then echo "second create replaced an active token" >&2; exit 1; fi
if PATH=/nonexistent "$BIN" connector list | grep "$TOK_A" >/dev/null; then echo "connector list shows a token" >&2; exit 1; fi
PATH=/nonexistent "$BIN" targets add c-echo "127.0.0.1:${CECHO}" --via c-a,c-b >/dev/null
PATH=/nonexistent "$BIN" targets add c-hold "127.0.0.1:${CHOLD}" --via c-a,c-b >/dev/null
PATH=/nonexistent "$BIN" targets add c-out "127.0.0.1:${CFAKE}" --via c-a >/dev/null
if PATH=/nonexistent "$BIN" targets add c-bad "127.0.0.1:${CECHO}" --via nope >/dev/null 2>&1; then echo "via an unknown connector accepted" >&2; exit 1; fi
PATH=/nonexistent "$BIN" targets add c-echo6 "[::1]:${CECHO6}" --via c-a >/dev/null
PATH=/nonexistent "$BIN" targets add c-out6 "[::1]:${CFAKE}" --via c-a >/dev/null
PATH=/nonexistent "$BIN" targets add u-direct "127.0.0.1:${CUDP}" --protocol udp >/dev/null
PATH=/nonexistent "$BIN" targets add u-via "127.0.0.1:${CUDP}" --protocol udp --via c-a >/dev/null
PATH=/nonexistent "$BIN" targets add u-tcprule "127.0.0.1:${CECHO}" --protocol udp --via c-a >/dev/null
PATH=/nonexistent "$BIN" targets add u-both "127.0.0.1:${CUDP}" --protocol tcp+udp >/dev/null
if PATH=/nonexistent "$BIN" targets add c-bad6 "::1:${CECHO6}" --via c-a >/dev/null 2>&1; then echo "unbracketed IPv6 via address accepted" >&2; exit 1; fi

# conn_echo TARGET LISTEN_PORT: `door connect` through the gateway; prints what came back.
conn_echo() {
  PATH=/nonexistent "$BIN" connect "$1" --listen-port "$2" --once --no-wait --reason smoke >"$TMP/cc-$2.log" 2>&1 &
  local cpid=$!
  for _ in $(seq 1 50); do
    if grep 'door tunnel ready' "$TMP/cc-$2.log" >/dev/null; then break; fi
    sleep 0.1
  done
  python3 - "$2" <<'PY' || true
import socket, sys
resp = b""
try:
    s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
    s.sendall(b"via-connector")
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        resp += chunk
    s.close()
except OSError:
    pass  # a refused tunnel may reset the local connection: that prints nothing
print(resp.decode())
PY
  wait "$cpid" 2>/dev/null || true
}

# A via target is never dialed by the gateway itself: with no connector linked it is unreachable,
# although the gateway could reach the address directly.
[ -z "$(conn_echo c-echo 19340)" ]
grep 'no connector for this target is connected' "$TMP/cc-19340.log" >/dev/null

# udp_echo TARGET LISTEN_PORT [--udp]: `door connect --once` to a UDP target, two datagrams
# (after an oversized one that must be dropped); prints the first reply ("" when none came
# back), and MISSING-SECOND when the second datagram got no reply.
udp_echo() {
  # shellcheck disable=SC2086
  PATH=/nonexistent "$BIN" connect "$1" --listen-port "$2" --once --no-wait --udp-idle 1 --reason smoke ${3:-} >"$TMP/cu-$2.log" 2>&1 &
  local cpid=$!
  for _ in $(seq 1 50); do
    if grep 'door tunnel ready' "$TMP/cu-$2.log" >/dev/null; then break; fi
    sleep 0.1
  done
  python3 - "$2" <<'PY' || true
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
# macOS refuses UDP datagrams over its 9216-byte default send buffer.
s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
s.settimeout(5)
dst = ("127.0.0.1", int(sys.argv[1]))
s.sendto(b"x" * 20000, dst)
s.sendto(b"via-udp", dst)
try:
    first = s.recvfrom(65535)[0].decode()
except OSError:
    print("")
    sys.exit(0)
s.sendto(b"again", dst)
try:
    second = s.recvfrom(65535)[0]
except OSError:
    second = b""
if second != b"UDP-ECHO:again":
    first += " MISSING-SECOND"
s.settimeout(1)
try:
    extra = s.recvfrom(65535)[0]
    first += " UNEXPECTED:" + extra[:32].decode(errors="replace")
except OSError:
    pass
print(first)
PY
  for _ in $(seq 1 100); do
    if ! kill -0 "$cpid" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if kill -0 "$cpid" 2>/dev/null; then kill "$cpid"; echo "door connect --once (udp) did not exit" >&2; fi
  wait "$cpid" 2>/dev/null || true
}

# UDP, direct: datagrams reach the target and replies come back, over the TLS tunnel; the
# oversized datagram is dropped at door connect, and the session is closed and audited.
[ "$(udp_echo u-direct 19350)" = "UDP-ECHO:via-udp" ]
grep 'tunnel ready on 127.0.0.1:19350/udp' "$TMP/cu-19350.log" >/dev/null
grep 'dropped an oversized datagram' "$TMP/cu-19350.log" >/dev/null
# tcp+udp targets carry UDP when asked; --udp on a TCP-only target is refused.
[ "$(udp_echo u-both 19351 --udp)" = "UDP-ECHO:via-udp" ]
if PATH=/nonexistent "$BIN" connect c-echo --listen-port 19352 --once --udp >"$TMP/cu-19352.log" 2>&1; then echo "--udp accepted for a TCP target" >&2; exit 1; fi
grep 'does not carry UDP' "$TMP/cu-19352.log" >/dev/null
ccurl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
d = [a["detail"] for a in json.load(sys.stdin)["audit"] if a["action"] == "session_close" and a["target"] == "u-direct"]
assert d and "transport=udp datagrams_in=2 datagrams_out=2" in d[0], d'

# The connector dials out (token from the environment, never argv) and listens on no port.
# shellcheck disable=SC2086
DOOR_CONNECTOR_TOKEN="$TOK_A" "$BIN" connector run --gateway "127.0.0.1:${CCONN}" \
  --allow "127.0.0.1:${CECHO},127.0.0.0/8:${CHOLD},[::1/128]:${CECHO6},udp:127.0.0.1:${CUDP}" $CONN_TLS >"$TMP/conn-a.log" 2>&1 &
CONN_A=$!
CONN_PIDS="$CONN_PIDS $CONN_A"
wait_connector() {
  for _ in $(seq 1 100); do
    if PATH=/nonexistent "$BIN" connector list | python3 -c '
import json, sys
c = {x["name"]: x for x in json.load(sys.stdin)["connectors"]}
sys.exit(0 if c.get(sys.argv[1], {}).get("status") == sys.argv[2] else 1)' "$1" "$2"; then return 0; fi
    sleep 0.1
  done
  echo "connector $1 never became $2" >&2
  return 1
}
wait_connector c-a connected
if ps -o args= -p "$CONN_A" | grep "$TOK_A" >/dev/null; then echo "connector token visible in argv" >&2; exit 1; fi
listening_of() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltnp 2>/dev/null | grep "pid=$1," || true
  else
    lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN 2>/dev/null | sed 1d || true
  fi
}
if command -v ss >/dev/null 2>&1 || command -v lsof >/dev/null 2>&1; then
  [ -n "$(listening_of "$SERVER_PID")" ]
  [ -z "$(listening_of "$CONN_A")" ]
else
  echo "note: neither ss nor lsof found; skipped the no-listening-port check" >&2
fi

[ "$(conn_echo c-echo 19341)" = "PRIVATE-ECHO:via-connector" ]
grep "open sid=" "$TMP/conn-a.log" >/dev/null
ccurl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = [x for x in json.load(sys.stdin)["sessions"] if x["target_name"] == "c-echo" and x["status"] == "closed"]
assert s and s[0]["connector"] == "c-a", s'

# The connector's allowlist refuses what it does not list, whatever the gateway asks for.
[ -z "$(conn_echo c-out 19342)" ]
grep "refused sid=.*not in connector allowlist" "$TMP/conn-a.log" >/dev/null
grep "not in connector allowlist" "$TMP/cc-19342.log" >/dev/null

# IPv6: a [::1] target is reached through the connector's IPv6 allowlist rule; another port is refused.
if [ "$HAVE_V6" = "1" ]; then
  [ "$(conn_echo c-echo6 19347)" = "V6-ECHO:via-connector" ]
  grep "open sid=.*target=\[::1\]:${CECHO6} (0:0:0:0:0:0:0:1)" "$TMP/conn-a.log" >/dev/null
  [ -z "$(conn_echo c-out6 19348)" ]
  grep "not in connector allowlist" "$TMP/cc-19348.log" >/dev/null
else
  echo "note: no IPv6 loopback; skipped the IPv6 connector check" >&2
fi

# UDP through a connector: the connector holds the UDP socket. Its TCP rule for CECHO does
# not let a UDP session through.
[ "$(udp_echo u-via 19353)" = "UDP-ECHO:via-udp" ]
grep "open sid=.*target=udp:127.0.0.1:${CUDP} (127.0.0.1 udp)" "$TMP/conn-a.log" >/dev/null
[ -z "$(udp_echo u-tcprule 19354)" ]
grep "refused sid=.*target=udp:127.0.0.1:${CECHO}: not in connector allowlist (udp)" "$TMP/conn-a.log" >/dev/null
grep "not in connector allowlist (udp)" "$TMP/cu-19354.log" >/dev/null

# The kill switch cuts a UDP session: door connect --once sees its session end and exits.
PATH=/nonexistent "$BIN" connect u-via --listen-port 19355 --once --no-wait --udp-idle 600 --reason kill >"$TMP/cu-19355.log" 2>&1 &
CONNECT_PID=$!
for _ in $(seq 1 50); do
  if grep 'door tunnel ready' "$TMP/cu-19355.log" >/dev/null; then break; fi
  sleep 0.1
done
python3 - 19355 "$BIN" "$TMP/cu-19355.log" <<'PY'
import os, re, socket, subprocess, sys, time
port, bin_path, log = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(5)
s.sendto(b"before-kill", ("127.0.0.1", port))
assert s.recvfrom(65535)[0] == b"UDP-ECHO:before-kill"
sid = re.search(r"udp peer \S+ -> session (\S+)", open(log).read()).group(1)
env = dict(os.environ, PATH="/nonexistent")
out = subprocess.check_output([bin_path, "sessions", "kill", sid], env=env, text=True)
assert "terminated" in out, out
time.sleep(0.5)
s.settimeout(1)
s.sendto(b"after-kill", ("127.0.0.1", port))
try:
    got = s.recvfrom(65535)[0]
    raise SystemExit("UDP session survived the kill switch: %r" % got)
except socket.timeout:
    pass
PY
for _ in $(seq 1 50); do
  if ! kill -0 "$CONNECT_PID" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$CONNECT_PID" 2>/dev/null; then echo "door connect kept a killed UDP session" >&2; exit 1; fi
wait "$CONNECT_PID" 2>/dev/null || true
CONNECT_PID=""
ccurl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = [x for x in json.load(sys.stdin)["sessions"] if x["target_name"] == "u-via"]
assert any(x["status"] == "terminated" and x["connector"] == "c-a" for x in s), s
assert any(x["status"] == "closed" for x in s), s'

# Kill switch on a session carried by a connector.
PATH=/nonexistent "$BIN" connect c-hold --listen-port 19343 --once --no-wait --reason kill >"$TMP/cc-19343.log" 2>&1 &
CONNECT_PID=$!
for _ in $(seq 1 50); do
  if grep 'door tunnel ready' "$TMP/cc-19343.log" >/dev/null; then break; fi
  sleep 0.1
done
KSID="$(sed -n 's/.*session=\([^)]*\)).*/\1/p' "$TMP/cc-19343.log" | head -n1)"
[ -n "$KSID" ]
python3 - 19343 "$BIN" "$KSID" <<'PY'
import os, socket, subprocess, sys, time
port, bin_path, sid = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=10)
assert b"READY" in s.recv(64)
env = dict(os.environ, PATH="/nonexistent")
out = subprocess.check_output([bin_path, "sessions", "kill", sid], env=env, text=True)
assert "terminated" in out, out
s.settimeout(5)
assert s.recv(64) == b"", "connector tunnel survived the kill switch"
s.close()
PY
wait "$CONNECT_PID" 2>/dev/null || true
CONNECT_PID=""

# Failover: a second connector serves the same targets; kill the first and sessions move.
# shellcheck disable=SC2086
DOOR_CONNECTOR_TOKEN="$TOK_B" "$BIN" connector run --gateway "127.0.0.1:${CCONN}" \
  --allow "127.0.0.0/8:${CECHO}-${CHOLD}" $CONN_TLS >"$TMP/conn-b.log" 2>&1 &
CONN_B=$!
CONN_PIDS="$CONN_PIDS $CONN_B"
wait_connector c-b connected
kill -9 "$CONN_A"
wait "$CONN_A" 2>/dev/null || true
wait_connector c-a disconnected
[ "$(conn_echo c-echo 19344)" = "PRIVATE-ECHO:via-connector" ]
[ "$(conn_echo c-echo 19345)" = "PRIVATE-ECHO:via-connector" ]
ccurl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = [x for x in json.load(sys.stdin)["sessions"] if x["target_name"] == "c-echo" and x["status"] == "closed"]
assert len(s) >= 3 and sum(1 for x in s if x["connector"] == "c-b") >= 2, s'

# Revoking a connector drops its link; it stops (exit 3) instead of retrying forever.
PATH=/nonexistent "$BIN" connector revoke c-b | grep '"revoked":true' >/dev/null
for _ in $(seq 1 100); do
  if ! kill -0 "$CONN_B" 2>/dev/null; then break; fi
  sleep 0.1
done
B_RC=0
wait "$CONN_B" || B_RC=$?
[ "$B_RC" = "3" ]
grep 'rejected the connector token' "$TMP/conn-b.log" >/dev/null
wait_connector c-b revoked
[ -z "$(conn_echo c-echo 19346)" ]

# A connector never sends its token to a gateway that does not speak TLS.
if [ -n "$GW_CA" ]; then
  python3 - "$CFAKE" "$TMP/fake-gw.bin" <<'PY' &
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(4)
with open(sys.argv[2], "ab") as f:
    while True:
        c, _ = s.accept()
        c.sendall(b"OK fake 10\n")
        c.settimeout(3)
        try:
            f.write(c.recv(4096))
            f.flush()
        except Exception:
            pass
        c.close()
PY
  FAKE_PID=$!
  CONN_PIDS="$CONN_PIDS $FAKE_PID"
  TOK_C="$(jget "$(PATH=/nonexistent "$BIN" connector create c-c)" token)"
  DOOR_CONNECTOR_TOKEN="$TOK_C" "$BIN" connector run --gateway "127.0.0.1:${CFAKE}" --allow "127.0.0.1:1" \
    >"$TMP/conn-plain.log" 2>&1 &
  CONN_C=$!
  CONN_PIDS="$CONN_PIDS $CONN_C"
  for _ in $(seq 1 50); do
    if grep 'is the gateway serving TLS' "$TMP/conn-plain.log" >/dev/null; then break; fi
    sleep 0.1
  done
  kill "$CONN_C" 2>/dev/null || true
  kill "$FAKE_PID" 2>/dev/null || true
  grep 'is the gateway serving TLS' "$TMP/conn-plain.log" >/dev/null
  if grep "$TOK_C" "$TMP/fake-gw.bin" >/dev/null; then echo "connector sent its token to a plain gateway" >&2; exit 1; fi
  if grep 'DOOR-CONN' "$TMP/fake-gw.bin" >/dev/null; then echo "connector spoke its protocol in clear text" >&2; exit 1; fi
  if grep 'connected to gateway' "$TMP/conn-plain.log" >/dev/null; then echo "connector linked to a plain gateway" >&2; exit 1; fi
fi
ccurl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
acts = {a["action"] for a in json.load(sys.stdin)["audit"]}
for want in ("connector_create", "connector_connect", "connector_disconnect", "connector_open", "connector_revoke"):
    assert want in acts, (want, sorted(acts))'
PATH=/nonexistent "$BIN" audit --verify | grep '"ok":true' >/dev/null
stop_server
unset DOOR_CA

# Without TLS, a gateway on a non-loopback address warns loudly.
DOOR_ADMIN_TOKEN="$CADMIN" "$BIN" server --bind 0.0.0.0 --port "$CPORT" --tunnel-port "$CTUNNEL" --connector-port 0 \
  --state "$TMP/conn-plain.db" >"$TMP/plain-warn.log" 2>&1 &
SERVER_PID=$!
wait_health "$CPORT"
stop_server
grep 'WARNING: door is serving the API, tunnel and connector ports WITHOUT TLS' "$TMP/plain-warn.log" >/dev/null

# 22. Connector client tunnels: a process on a connector host reaches a gateway-side target,
#     a target behind ANOTHER connector, and a UDP target through the connector's own link,
#     with that connector talking to nothing but the gateway's connector port; RBAC is by the
#     connector's roles (none: nothing), and removing its role or revoking it cuts sessions.
GPORT=19360
GTUN=19361
GCONN=19362
L_SIEM=19363
L_REMOTE=19364
L_SECRET=19365
L_UDP=19366
L_HOLD=19367
cat >"$TMP/ct.dcf" <<EOF
//@schema \$door/config
name = "ct-gateway"
connectors {
  "c-srv" { description = "serves targets behind it" }
  "c-ship" {
    description = "cloud VM with a log shipper"
    roles = ["siem-shipper"]
    max_client_sessions = 4
  }
}
targets {
  siem { address = "127.0.0.1:${CECHO}"
    allowed_roles = ["siem-shipper", "admin"]
    record_session = true }
  "siem-hold" { address = "127.0.0.1:${CHOLD}"
    allowed_roles = ["siem-shipper"] }
  remote { address = "127.0.0.1:${CECHO}"
    via = "c-srv"
    allowed_roles = ["siem-shipper"] }
  secret { address = "127.0.0.1:${CECHO}"
    allowed_roles = ["dba"] }
  syslog { protocol = "udp"
    address = "127.0.0.1:${CUDP}"
    allowed_roles = ["siem-shipper"] }
}
EOF
PATH=/nonexistent "$BIN" validate "$TMP/ct.dcf" | grep '2 connector(s)' >/dev/null
printf 'connectors { bad { roles = "admin" } }\n' >"$TMP/ct-bad.dcf"
if PATH=/nonexistent "$BIN" validate "$TMP/ct-bad.dcf" >"$TMP/ct-bad.log" 2>&1; then echo "admin role accepted for a connector" >&2; exit 1; fi
grep 'cannot be given to a connector' "$TMP/ct-bad.log" >/dev/null
# shellcheck disable=SC2086
DOOR_ADMIN_TOKEN="$CADMIN" "$BIN" server --bind 127.0.0.1 --port "$GPORT" --tunnel-port "$GTUN" \
  --connector-port "$GCONN" --connector-heartbeat 1 --config "$TMP/ct.dcf" --state "$TMP/ct.db" $TLS_FLAGS >"$TMP/ct-server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
  if ccurl -fsS "${SCHEME}://127.0.0.1:${GPORT}/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
export DOOR_ADDR="${SCHEME}://127.0.0.1:${GPORT}"
export DOOR_TOKEN="$CADMIN"
if [ -n "$GW_CA" ]; then export DOOR_CA="$GW_CA"; fi
TOK_SRV="$(jget "$(PATH=/nonexistent "$BIN" connector create c-srv)" token)"
TOK_SHIP="$(jget "$(PATH=/nonexistent "$BIN" connector create c-ship)" token)"
PATH=/nonexistent "$BIN" connector list | python3 -c '
import json, sys
c = {x["name"]: x for x in json.load(sys.stdin)["connectors"]}
assert c["c-ship"]["roles"] == "siem-shipper" and c["c-ship"]["max_client_sessions"] == 4, c
assert c["c-srv"]["roles"] == "", c'
# shellcheck disable=SC2086
DOOR_CONNECTOR_TOKEN="$TOK_SRV" "$BIN" connector run --gateway "127.0.0.1:${GCONN}" \
  --allow "127.0.0.1:${CECHO}" $CONN_TLS >"$TMP/ct-srv.log" 2>&1 &
CT_SRV=$!
CONN_PIDS="$CONN_PIDS $CT_SRV"
# The shipper's connector has no client credentials and no gateway address but its connector
# port: no DOOR_ADDR, no DOOR_TOKEN, an empty allowlist (it serves nothing).
# shellcheck disable=SC2086
env -u DOOR_ADDR -u DOOR_TOKEN DOOR_CONNECTOR_TOKEN="$TOK_SHIP" "$BIN" connector run --gateway "127.0.0.1:${GCONN}" \
  --client-tunnels "siem=127.0.0.1:${L_SIEM},remote=127.0.0.1:${L_REMOTE},secret=127.0.0.1:${L_SECRET},udp:syslog=127.0.0.1:${L_UDP},siem-hold=127.0.0.1:${L_HOLD}" \
  $CONN_TLS >"$TMP/ct-ship.log" 2>&1 &
CT_SHIP=$!
CONN_PIDS="$CONN_PIDS $CT_SHIP"
wait_connector c-srv connected
wait_connector c-ship connected
grep "client tunnel siem -> tcp:127.0.0.1:${L_SIEM} (sessions ride the gateway link)" "$TMP/ct-ship.log" >/dev/null
grep "client tunnel syslog -> udp:127.0.0.1:${L_UDP}" "$TMP/ct-ship.log" >/dev/null
for _ in $(seq 1 50); do
  if grep 'connected to gateway' "$TMP/ct-ship.log" >/dev/null; then break; fi
  sleep 0.1
done

# local_send PORT MSG: one TCP connection to a client tunnel; prints the reply ("" if refused).
local_send() {
  python3 - "$1" "$2" <<'PY' || true
import socket, sys
resp = b""
try:
    s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
    s.sendall(sys.argv[2].encode())
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        resp += chunk
    s.close()
except OSError:
    pass
print(resp.decode())
PY
}

# TCP to a gateway-side target, and to a target behind the other connector.
[ "$(local_send "$L_SIEM" from-ship)" = "PRIVATE-ECHO:from-ship" ]
[ "$(local_send "$L_REMOTE" relayed)" = "PRIVATE-ECHO:relayed" ]
grep "client tunnel siem: open (tcp)" "$TMP/ct-ship.log" >/dev/null
grep "open sid=.*target=127.0.0.1:${CECHO}" "$TMP/ct-srv.log" >/dev/null
# UDP: the shipper's datagrams reach the UDP target and replies come back.
UDP_REPLY="$(python3 - "$L_UDP" <<'PY'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(10)
s.sendto(b"log-line", ("127.0.0.1", int(sys.argv[1])))
try:
    print(s.recvfrom(65535)[0].decode())
except OSError:
    print("")
PY
)"
[ "$UDP_REPLY" = "UDP-ECHO:log-line" ]
ccurl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = [x for x in json.load(sys.stdin)["sessions"] if x["subject"] == "connector:c-ship"]
by = {x["target_name"]: x for x in s}
assert by["siem"]["status"] == "closed" and by["siem"]["connector"] == "", by
assert by["remote"]["connector"] == "c-srv", by
assert "syslog" in by, by'
ccurl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = [x for x in json.load(sys.stdin)["sessions"] if x["subject"] == "connector:c-ship" and x["target_name"] == "siem"]
assert s and s[0]["bytes_in"] == len("from-ship"), s'

# RBAC: the connector's role is not in the target's allowed_roles; the refusal is audited.
[ -z "$(local_send "$L_SECRET" nope)" ]
grep "client tunnel secret: refused: access denied to target 'secret'" "$TMP/ct-ship.log" >/dev/null
ccurl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
a = json.load(sys.stdin)["audit"]
assert any(x["subject"] == "connector:c-ship" and x["action"] == "session_authorize" and x["target"] == "secret" and x["outcome"] == "denied" for x in a), a[:5]
assert any(x["subject"] == "connector:c-ship" and x["action"] == "session_connect" and "origin=connector-link" in x["detail"] for x in a)'

# hold_session PORT FIFO: opens a held session through a client tunnel; prints READY once it is
# up, then waits for the gateway to cut it and writes CUT (or ALIVE after 15 s) to FIFO.
hold_session() {
  python3 - "$1" "$2" <<'PY' &
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
got = s.recv(64)
with open(sys.argv[2], "w") as f:
    f.write(("READY" if b"READY" in got else "NOREADY:%r" % got) + "\n")
s.settimeout(15)
try:
    tail = s.recv(64)
    out = "CUT" if tail == b"" else "DATA"
except OSError as e:
    out = "CUT" if not isinstance(e, socket.timeout) else "ALIVE"
with open(sys.argv[2], "a") as f:
    f.write(out + "\n")
PY
}
wait_line() {
  for _ in $(seq 1 100); do
    if grep -x "$2" "$1" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  echo "expected '$2' in $1: $(cat "$1" 2>/dev/null)" >&2
  return 1
}

# Only the connector port: while a client session is open, every connection the shipper's
# connector dialed goes to the gateway's connector port, none to its API or tunnel port.
: >"$TMP/hold1.out"
hold_session "$L_HOLD" "$TMP/hold1.out"
HOLD1=$!
wait_line "$TMP/hold1.out" READY
dialed_ports() {
  if command -v ss >/dev/null 2>&1; then
    ss -Htnp state established 2>/dev/null | grep "pid=$1," | awk '{print $3, $4}'
  else
    lsof -nP -a -p "$1" -iTCP -sTCP:ESTABLISHED 2>/dev/null | sed 1d | awk '{print $9}' | sed 's/->/ /'
  fi
}
if command -v ss >/dev/null 2>&1 || command -v lsof >/dev/null 2>&1; then
  dialed_ports "$CT_SHIP" >"$TMP/ct-ports.txt"
  python3 - "$TMP/ct-ports.txt" "$GCONN" "$GPORT" "$GTUN" "$L_SIEM,$L_REMOTE,$L_SECRET,$L_HOLD" <<'PY'
import sys
lines = [l.split() for l in open(sys.argv[1]) if l.strip()]
gconn, api, tun = sys.argv[2], sys.argv[3], sys.argv[4]
local = set(sys.argv[5].split(","))
dialed = [peer.rsplit(":", 1)[1] for loc, peer in lines if loc.rsplit(":", 1)[1] not in local]
assert dialed, lines
assert all(p == gconn for p in dialed), ("connector dialed something other than the connector port", lines)
assert api not in dialed and tun not in dialed, lines
assert len(dialed) >= 2, ("expected the control link and a data connection", lines)
PY
  [ -z "$(listening_of "$CT_SHIP" | grep -v '127\.0\.0\.1:' || true)" ]
else
  echo "note: neither ss nor lsof found; skipped the connector-port-only check" >&2
fi
# The live client session counts against the connector's limit.
PATH=/nonexistent "$BIN" connector list | python3 -c '
import json, sys
c = {x["name"]: x for x in json.load(sys.stdin)["connectors"]}
assert c["c-ship"]["client_sessions"] >= 1, c["c-ship"]'

# Removing the connector's role cuts its live session at once and refuses new ones.
PATH=/nonexistent "$BIN" connector roles c-ship | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["roles"] == "" and r["client_sessions_cut"] >= 1, r'
wait_line "$TMP/hold1.out" CUT
wait "$HOLD1" 2>/dev/null || true
[ -z "$(local_send "$L_SIEM" no-role)" ]
grep "holds no roles" "$TMP/ct-ship.log" >/dev/null
ccurl -fsS "${DOOR_ADDR}/v1/sessions" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
s = [x for x in json.load(sys.stdin)["sessions"] if x["subject"] == "connector:c-ship" and x["target_name"] == "siem-hold"]
assert s and s[0]["status"] == "terminated", s'

# Revoking the connector cuts its client sessions too; it exits with 3.
PATH=/nonexistent "$BIN" connector roles c-ship siem-shipper | grep '"roles":"siem-shipper"' >/dev/null
: >"$TMP/hold2.out"
hold_session "$L_HOLD" "$TMP/hold2.out"
HOLD2=$!
wait_line "$TMP/hold2.out" READY
PATH=/nonexistent "$BIN" connector revoke c-ship | grep '"revoked":true' >/dev/null
wait_line "$TMP/hold2.out" CUT
wait "$HOLD2" 2>/dev/null || true
for _ in $(seq 1 100); do
  if ! kill -0 "$CT_SHIP" 2>/dev/null; then break; fi
  sleep 0.1
done
SHIP_RC=0
wait "$CT_SHIP" || SHIP_RC=$?
[ "$SHIP_RC" = "3" ]
# Its listeners are gone with it; the serving connector never noticed.
[ -z "$(local_send "$L_SIEM" after-revoke)" ]
wait_connector c-srv connected
[ "$(conn_echo remote 19368)" = "PRIVATE-ECHO:via-connector" ]
ccurl -fsS "${DOOR_ADDR}/v1/audit" -H "X-Door-Token: ${DOOR_TOKEN}" | python3 -c '
import json, sys
acts = {a["action"] for a in json.load(sys.stdin)["audit"]}
for want in ("connector_roles", "session_terminate", "connector_revoke"):
    assert want in acts, (want, sorted(acts))'
PATH=/nonexistent "$BIN" audit --verify | grep '"ok":true' >/dev/null
stop_server
unset DOOR_CA

echo "ALL SMOKE CHECKS PASSED ($("$BIN" version))"
