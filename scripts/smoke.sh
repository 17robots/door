#!/usr/bin/env bash
set -euo pipefail

BIN="${1:-./build/door}"
BIN="$(realpath "$BIN")"

TMP="$(mktemp -d)"
SERVER_PID=""
ECHO_PID=""
HOLD_PID=""
CONNECT_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  if [ -n "$CONNECT_PID" ]; then kill "$CONNECT_PID" 2>/dev/null || true; fi
  if [ -n "$ECHO_PID" ]; then kill "$ECHO_PID" 2>/dev/null || true; fi
  if [ -n "$HOLD_PID" ]; then kill "$HOLD_PID" 2>/dev/null || true; fi
  chmod -R u+rwx "$TMP" 2>/dev/null || true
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
"$BIN" server --dev --bind 127.0.0.1 --port "$PORT" --tunnel-port "$TUNNEL_PORT" \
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
"$BIN" server --admin-token door-dev-admin --state "$TMP/door.db" --port 19317 --tunnel-port 19320 >"$TMP/refuse.log" 2>&1 &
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
  "$BIN" server --bind 127.0.0.1 --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" \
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
  DOOR_ADMIN_TOKEN="$1" "$BIN" server --bind 127.0.0.1 --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" \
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

echo "ALL SMOKE CHECKS PASSED ($("$BIN" version))"
