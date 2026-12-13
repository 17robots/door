#!/usr/bin/env bash
# Live end-to-end smoke suite: ./scripts/smoke.sh [./build/door]
#
#  1. --help and usage            6. tunnels, recordings, deadlines and the kill switch
#  2. shared backends and helpers  7. tokens and validation
#  3. config targets and RBAC      8. restarts: config sync, dev token, admin token
#  4. JIT approvals                9. the audit chain and its checkpoints
#  5. `door connect`              10. connectors over TLS (allowlists, UDP, failover, revocation)
#                                 11. connector client tunnels
#                                 12. --bind on one address (IPv4 and IPv6)
set -euo pipefail
# Name the line of any unexpected failure at the top level (set -e alone exits silently).
trap 'echo "smoke: stopped at line $LINENO: $BASH_COMMAND" >&2' ERR

BIN="${1:-./build/door}"
BIN="$(realpath "$BIN")"
LIB="$(cd "$(dirname "$0")" && pwd)/smoke_lib.py"

TMP="$(mktemp -d)"
SERVER_PID=""
CONNECT_PID=""
BG_PIDS=""
cleanup() {
  for p in $BG_PIDS $SERVER_PID $CONNECT_PID; do kill "$p" 2>/dev/null || true; done
  # Reap them, or bash 3.2 reports each one as "Terminated".
  for p in $BG_PIDS $SERVER_PID $CONNECT_PID; do wait "$p" 2>/dev/null || true; done
  chmod -R u+rwx "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
# door ARGS: the CLI with no other binaries on PATH (it must need none).
door() { PATH=/nonexistent "$BIN" "$@"; }
lib() { python3 "$LIB" "$@"; }
jget() { lib get "$1" "$2"; }
# jassert EXPR [ARGS]: EXPR holds for d = the JSON on stdin, A = ARGS.
jassert() { lib assert "$@"; }
# bg_lib ARGS...: a smoke_lib.py helper in the background, stopped by cleanup.
bg_lib() {
  python3 "$LIB" "$@" &
  BG_PIDS="$BG_PIDS $!"
}

# free_ports VAR...: sets each VAR to its own free port (smoke_lib.py ports), so two runs at
# once do not collide. Each section takes its ports just before it binds them.
free_ports() {
  local ports p
  ports="$(lib ports $#)" || fail "smoke_lib.py ports failed"
  for p in $ports; do
    printf -v "$1" '%s' "$p"
    shift
  done
}

# wait_until CMD...: retry CMD for up to 10 s.
wait_until() {
  for _ in $(seq 1 100); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  return 1
}
# wait_log FILE TEXT: wait for TEXT to appear in FILE.
wait_log() { wait_until grep -F -- "$2" "$1" || fail "expected '$2' in $1: $(cat "$1" 2>/dev/null)"; }
# wait_exit PID: wait up to 10 s for PID to exit and set EXIT_RC ("running" if it did not; it is
# then killed).
wait_exit() {
  for _ in $(seq 1 100); do
    if ! kill -0 "$1" 2>/dev/null; then break; fi
    sleep 0.1
  done
  EXIT_RC=0
  if kill -0 "$1" 2>/dev/null; then
    kill "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
    EXIT_RC=running
    return
  fi
  wait "$1" || EXIT_RC=$?
}

GW_CA=""
ccurl() {
  if [ -n "$GW_CA" ]; then curl --cacert "$GW_CA" "$@"; else curl "$@"; fi
}
wait_health() { wait_until ccurl -fsS "$1/v1/health" || fail "no gateway at $1"; }
stop_server() {
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}
# api METHOD PATH [BODY] [TOKEN]: call the gateway at DOOR_ADDR (default token DOOR_TOKEN);
# fails on an HTTP error. api_s does not.
api() { api_s "$1" "$2" "${3:-}" "${4:-}" -f; }
api_s() {
  local method="$1" path="$2" body="${3:-}" token="${4:-$DOOR_TOKEN}"
  shift 2
  if [ $# -ge 2 ]; then shift 2; else shift $#; fi
  # ${1+"$@"}: macOS bash 3.2 expands an empty "${@:5}" to one empty argument (a stray URL).
  ccurl -sS -X "$method" "${DOOR_ADDR}$path" -H "X-Door-Token: ${token}" -H 'Content-Type: application/json' \
    ${body:+-d "$body"} ${1+"$@"}
}
# expect_code CODE METHOD PATH TOKEN [BODY]: the call must answer CODE; otherwise fail with what
# it did answer.
expect_code() {
  local out
  out="$(api_s "$2" "$3" "${5:-}" "$4" -w '\n%{http_code}')" || true
  [ "$(printf '%s\n' "$out" | tail -n1)" = "$1" ] || fail "$2 $3: expected HTTP $1, got: $out"
}

# ============================================================================================
# 1. --help / -h on every subcommand prints its usage, exits 0 and has no side effects: it
#    creates no state DB or schema files, and starts no listener (a server that started would
#    not exit). Each runs in an empty directory that is also its HOME.
HELPDIR="$TMP/help"
mkdir -p "$HELPDIR"
in_helpdir() {
  (cd "$HELPDIR" && HOME="$HELPDIR" XDG_CONFIG_HOME="$HELPDIR/xdg" PATH=/nonexistent \
    DOOR_ADDR=http://127.0.0.1:1 exec "$BIN" "$@") >"$TMP/help.out" 2>&1 &
  wait_exit $!
  [ "$EXIT_RC" != "running" ] || fail "door $* did not exit (started a server?)"
  [ -z "$(ls -A "$HELPDIR")" ] || fail "door $* created files: $(ls -A "$HELPDIR")"
}
help_check() {
  in_helpdir "$@"
  [ "$EXIT_RC" = "0" ] || fail "door $* exited $EXIT_RC: $(cat "$TMP/help.out")"
  grep -i 'usage' "$TMP/help.out" >/dev/null || fail "door $* printed no usage"
}
for c in init server targets connect sessions requests token connector audit validate schemas completions version help; do
  help_check "$c" --help
  help_check "$c" -h
done
# None of these may bind a port; free ones keep a mistake from hitting another run's server.
free_ports H_API H_TUN H_LISTEN
help_check server --port "$H_API" --tunnel-port "$H_TUN" --connector-port 0 --dev --help
help_check connector run --gateway 127.0.0.1:1 --insecure-dev --help
help_check targets add x 127.0.0.1:1 -h
help_check connect echo-open --listen-port "$H_LISTEN" --help
help_check help server
# `door schemas` rejects unknown flags and extra positional args without writing anything.
in_helpdir schemas --bogus
[ "$EXIT_RC" = "2" ] || fail "door schemas --bogus exited $EXIT_RC"
in_helpdir schemas dir1 dir2
[ "$EXIT_RC" = "2" ] || fail "door schemas dir1 dir2 exited $EXIT_RC"
# Listener options that are not usable are refused before anything starts: a --bind that is
# not an IP address, has a zone id, or is on no interface of this host (192.0.2.1 is reserved
# for documentation), and a port that is not a number.
for bad in "--bind door.internal" "--bind 10.0.0.256" "--bind fe80::1%lo" "--bind 192.0.2.1" \
  "--port abc" "--tunnel-port 0"; do
  # shellcheck disable=SC2086
  in_helpdir server --dev $bad
  [ "$EXIT_RC" = "2" ] || fail "door server $bad exited $EXIT_RC: $(cat "$TMP/help.out")"
  case "$bad" in
    --bind*) grep -e '--bind' "$TMP/help.out" >/dev/null || fail "door server $bad: $(cat "$TMP/help.out")" ;;
  esac
done
in_helpdir connect echo-open --listen-port nope
[ "$EXIT_RC" = "2" ] || fail "door connect --listen-port nope exited $EXIT_RC"
grep 'must be a port number' "$TMP/help.out" >/dev/null || fail "door connect --listen-port nope: $(cat "$TMP/help.out")"

# ============================================================================================
# 2. Backends shared by every section: a TCP echo, a TCP hold (sends READY, then keeps the
#    connection), a UDP echo, and an IPv6-only echo on [::1] (where the host has IPv6 loopback).
free_ports ECHO_PORT HOLD_PORT UDP_PORT ECHO6_PORT
bg_lib echo 127.0.0.1 "$ECHO_PORT" PRIVATE-ECHO:
bg_lib hold "$HOLD_PORT"
bg_lib udp-echo "$UDP_PORT"
HAVE_V6=0
if python3 -c 'import socket; s = socket.socket(socket.AF_INET6); s.bind(("::1", 0))' 2>/dev/null; then
  HAVE_V6=1
  bg_lib echo ::1 "$ECHO6_PORT" V6-ECHO:
fi
wait_until python3 -c "import socket; socket.create_connection(('127.0.0.1', $HOLD_PORT), timeout=1)" || fail "backends did not start"

# ============================================================================================
# 3. A declarative door.dcf, the dev gateway, a CLI that needs no other binaries, and RBAC.
cat >"$TMP/door.dcf" <<EOF
name = "smoke-gw"
targets {
  "echo-open" {
    protocol = "tcp"
    address = "127.0.0.1:${ECHO_PORT}"
    description = "Internal echo service"
    max_session_secs = 600
    require_approval = false
    record_session = true
    allowed_roles = ["dev", "admin"]
  }
  "prod-db" {
    protocol = "postgres"
    address = "127.0.0.1:${ECHO_PORT}"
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
    address = "127.0.0.1:${ECHO_PORT}"
    description = "Declares no allowed_roles, so it must default to admin-only"
  }
}
EOF

free_ports PORT TUNNEL_PORT CONN_PORT
# shellcheck disable=SC2153 # free_ports set PORT
"$BIN" server --dev --bind 127.0.0.1 --port "$PORT" --tunnel-port "$TUNNEL_PORT" --connector-port "$CONN_PORT" \
  --config "$TMP/door.dcf" --state "$TMP/door.db" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!
export DOOR_ADDR="http://127.0.0.1:${PORT}"
export DOOR_TOKEN="door-dev-admin"
wait_health "$DOOR_ADDR"

TARGETS="$(door targets list)"
echo "$TARGETS" | grep "echo-open" >/dev/null
echo "$TARGETS" | grep "prod-db" >/dev/null

# A scoped non-admin token for bob (role dba) is denied on echo-open (allowed_roles dev, admin).
BOB_JSON="$(door token create --subject bob --roles dba --ttl 600)"
BOB_TOK="$(jget "$BOB_JSON" token)"
[ -n "$BOB_TOK" ]
expect_code 403 POST /v1/sessions/authorize "$BOB_TOK" '{"target":"echo-open","reason":"unauthorized"}'
# A config target without allowed_roles is admin-only.
api GET /v1/targets | jassert '
(lambda t: t["allowed_roles"] == "admin" and t["source"] == "config")(
  [t for t in d["targets"] if t["name"] == "no-roles"][0])'
expect_code 403 POST /v1/sessions/authorize "$BOB_TOK" '{"target":"no-roles","reason":"x"}'
# ============================================================================================
# 4. JIT break-glass on prod-db: bob's request is pending (202) until an admin approves it.
# jit_request REASON [TOKEN]: file a JIT request on prod-db; prints its id.
jit_request() {
  local resp id
  resp="$(api_s POST /v1/sessions/authorize "{\"target\":\"${3:-prod-db}\",\"reason\":\"$1\"}" "${2:-$BOB_TOK}" -w '\n%{http_code}')"
  id="$(jget "$(printf '%s\n' "$resp" | sed '$d')" request_id)"
  [ -n "$id" ] || fail "JIT request '$1' got no request id: $resp"
  printf '%s\n' "$id"
}
JIT_RESP="$(api_s POST /v1/sessions/authorize '{"target":"prod-db","reason":"INC-42 schema hotfix"}' "$BOB_TOK" -w '\n%{http_code}')"
[ "$(echo "$JIT_RESP" | tail -n1)" = "202" ]
REQ_ID="$(jget "$(echo "$JIT_RESP" | sed '$d')" request_id)"
[ -n "$REQ_ID" ]

# Unknown request ids are a 404 for both approve and deny.
expect_code 404 POST /v1/requests/req_nope/approve "$DOOR_TOKEN" '{}'
expect_code 404 POST /v1/requests/req_nope/deny "$DOOR_TOKEN" '{}'
# While pending, bob sees the request but no grant.
PENDING="$(api GET "/v1/requests/${REQ_ID}" "" "$BOB_TOK")"
[ "$(jget "$PENDING" status)" = "pending" ]
[ -z "$(jget "$PENDING" grant_token)" ]

# The admin approves. The approver never sees the grant.
AUTH_JSON="$(door requests approve "$REQ_ID")"
echo "$AUTH_JSON" | grep '"approved":true' >/dev/null
[ -z "$(jget "$AUTH_JSON" grant_token)" ]
SID="$(jget "$AUTH_JSON" session_id)"
[ -n "$SID" ]

# Approving again is a 409 and mints no second session.
expect_code 409 POST "/v1/requests/${REQ_ID}/approve" "$DOOR_TOKEN" '{}'
api GET /v1/sessions | jassert 'sum(1 for s in d["sessions"] if s["target_name"] == "prod-db") == 1'

# The admin's view carries no grant; another token with bob's subject cannot collect it; the
# requesting token collects it exactly once.
[ -z "$(jget "$(api GET "/v1/requests/${REQ_ID}")" grant_token)" ]
BOB2_TOK="$(jget "$(door token create --subject bob --roles dba --ttl 600)" token)"
[ -n "$BOB2_TOK" ]
expect_code 403 GET "/v1/requests/${REQ_ID}" "$BOB2_TOK"
PICKUP="$(api GET "/v1/requests/${REQ_ID}" "" "$BOB_TOK")"
[ "$(jget "$PICKUP" status)" = "approved" ]
[ "$(jget "$PICKUP" session_id)" = "$SID" ]
GRANT="$(jget "$PICKUP" grant_token)"
[ -n "$GRANT" ]
PICKUP2="$(api GET "/v1/requests/${REQ_ID}" "" "$BOB_TOK")"
[ -z "$(jget "$PICKUP2" grant_token)" ]
[ "$(jget "$PICKUP2" grant_picked_up)" = "true" ]

# Denying a pending request works once; a second deny, or a later approve, is a 409.
DENY_REQ="$(jit_request "to be denied")"
expect_code 200 POST "/v1/requests/${DENY_REQ}/deny" "$DOOR_TOKEN" '{}'
expect_code 409 POST "/v1/requests/${DENY_REQ}/deny" "$DOOR_TOKEN" '{}'
expect_code 409 POST "/v1/requests/${DENY_REQ}/approve" "$DOOR_TOKEN" '{}'
# Denying an already-approved request revokes its session, so its grant no longer works.
REV_REQ="$(jit_request "approve then revoke")"
REV_SID="$(jget "$(door requests approve "$REV_REQ")" session_id)"
REV_GRANT="$(jget "$(api GET "/v1/requests/${REV_REQ}" "" "$BOB_TOK")" grant_token)"
[ -n "$REV_GRANT" ]
[ "$(jget "$(door requests deny "$REV_REQ")" revoked_session)" = "$REV_SID" ]
[ "$(jget "$(api GET "/v1/requests/${REV_REQ}" "" "$BOB_TOK")" status)" = "revoked" ]
lib tunnel-refused "$TUNNEL_PORT" "$REV_SID" "$REV_GRANT"

# Approving a request whose target was deleted since is a 404; one whose target no longer
# allows the requester's role is a 403 (RBAC is re-checked on approve).
temp_jit() {
  api POST /v1/targets "{\"name\":\"temp-jit\",\"address\":\"127.0.0.1:${ECHO_PORT}\",\"require_approval\":true,\"allowed_roles\":\"$1\"}"
}
temp_jit dba | grep '"ok":true' >/dev/null
GONE_REQ="$(jit_request x "$BOB_TOK" temp-jit)"
door targets rm temp-jit >/dev/null
expect_code 404 POST "/v1/requests/${GONE_REQ}/approve" "$DOOR_TOKEN" '{}'
temp_jit dba >/dev/null
RBAC_REQ="$(jit_request x "$BOB_TOK" temp-jit)"
temp_jit sre >/dev/null
expect_code 403 POST "/v1/requests/${RBAC_REQ}/approve" "$DOOR_TOKEN" '{}'
door targets rm temp-jit >/dev/null

# ============================================================================================
# 5. `door connect`: as the JIT requester it waits for approval, picks up the grant and opens a
#    one-connection tunnel; on an open target it keeps listening, one session per connection.
# connect_bg LOG ARGS...: `door connect ARGS` in the background (CONNECT_PID), once it is ready.
connect_bg() {
  local log="$1"
  shift
  PATH=/nonexistent "$BIN" connect "$@" >"$log" 2>&1 &
  CONNECT_PID=$!
}
free_ports CONNECT_PORT KEEP_PORT KEEPK_PORT
DOOR_TOKEN="$BOB_TOK" connect_bg "$TMP/connect.log" prod-db --listen-port "$CONNECT_PORT" --wait 60 --reason "connect picks up grant"
wait_log "$TMP/connect.log" "req_"
CONNECT_REQ="$(grep -o 'req_[0-9a-f]*' "$TMP/connect.log" | head -n1)"
door requests approve "$CONNECT_REQ" | grep '"approved":true' >/dev/null
wait_log "$TMP/connect.log" 'door tunnel ready'
[ "$(lib send "$CONNECT_PORT" via-connect)" = "PRIVATE-ECHO:via-connect" ]
wait "$CONNECT_PID"
CONNECT_PID=""
grep 'approval-gated sessions carry one connection' "$TMP/connect.log" >/dev/null

# Sequential and concurrent connections each run over their own new session, all closed.
connect_bg "$TMP/keep.log" echo-open --listen-port "$KEEP_PORT" --reason keep
KEEP_PID=$CONNECT_PID
BG_PIDS="$BG_PIDS $KEEP_PID"
wait_log "$TMP/keep.log" 'door tunnel ready'
lib keep-listening "$KEEP_PORT"
kill -0 "$KEEP_PID"
KEEP_SIDS="$(sed -n 's/^door: connection -> session \([^ ]*\) .*/\1/p' "$TMP/keep.log" | sort -u)"
[ "$(echo "$KEEP_SIDS" | wc -l | tr -d ' ')" = "4" ]
sleep 0.3
api GET /v1/sessions | jassert '
set(A[0].split()) <= {s["id"] for s in d["sessions"]}
and all(s["status"] == "closed" and s["target_name"] == "echo-open"
    for s in d["sessions"] if s["id"] in A[0].split())' "$KEEP_SIDS"

# The kill switch cuts one tunnel without stopping the listener or the other tunnel.
connect_bg "$TMP/keep-kill.log" hold-ssh --listen-port "$KEEPK_PORT" --reason keep-kill
KEEPK_PID=$CONNECT_PID
BG_PIDS="$BG_PIDS $KEEPK_PID"
wait_log "$TMP/keep-kill.log" 'door tunnel ready'
lib kill-one "$KEEPK_PORT" "$TMP/keep-kill.log" "$BIN"
kill -0 "$KEEPK_PID"
kill "$KEEP_PID" "$KEEPK_PID" 2>/dev/null || true
wait "$KEEP_PID" 2>/dev/null || true
wait "$KEEPK_PID" 2>/dev/null || true
CONNECT_PID=""

# ============================================================================================
# 6. Raw tunnels: the JIT grant carries the payload once (a replay is refused), the session is
#    recorded, and max_session_secs cuts a live tunnel at its deadline.
[ "$(lib tunnel-echo "$TUNNEL_PORT" "$SID" "$GRANT" 'SELECT version();')" = "PRIVATE-ECHO:SELECT version();" ]
lib tunnel-refused "$TUNNEL_PORT" "$SID" "$GRANT"
sleep 0.2
door sessions recording "$SID" | grep "SELECT version();" >/dev/null

api POST /v1/targets "{\"name\":\"short-hold\",\"address\":\"127.0.0.1:${HOLD_PORT}\",\"max_session_secs\":2,\"allowed_roles\":\"admin\"}" >/dev/null
SHORT_AUTH="$(api POST /v1/sessions/authorize '{"target":"short-hold","reason":"deadline test"}')"
SSID="$(jget "$SHORT_AUTH" session_id)"
lib tunnel-deadline "$TUNNEL_PORT" "$SSID" "$(jget "$SHORT_AUTH" grant_token)" 6
sleep 0.3
api GET /v1/sessions | jassert '[s for s in d["sessions"] if s["id"] == A[0]][0]["status"] == "expired"' "$SSID"

# Recordings and the session, request and audit lists are scoped to the caller.
HSID="$(jget "$(api POST /v1/sessions/authorize '{"target":"hold-ssh","reason":"admin session"}')" session_id)"
expect_code 403 GET "/v1/sessions/${HSID}/recording" "$BOB_TOK"
expect_code 200 GET "/v1/sessions/${SID}/recording" "$BOB_TOK"
api GET /v1/sessions "" "$BOB_TOK" | jassert '
d["sessions"] and all(s["subject"] == "bob" for s in d["sessions"])
and A[0] in [s["id"] for s in d["sessions"]] and A[1] not in [s["id"] for s in d["sessions"]]' "$SID" "$HSID"
api GET /v1/requests "" "$BOB_TOK" | jassert 'd["requests"] and all(r["subject"] == "bob" for r in d["requests"])'
api GET /v1/audit "" "$BOB_TOK" | jassert 'd["audit"] and all(a["subject"] == "bob" for a in d["audit"])'
api GET /v1/audit | grep '"subject":"root"' >/dev/null

# The audit chain verifies and exposes its head; the embedded Web UI is served.
VERIFY1="$(door audit --verify)"
echo "$VERIFY1" | grep '"ok":true' >/dev/null
[ -n "$(jget "$VERIFY1" head_hash)" ]
[ "$(jget "$VERIFY1" last_id)" -gt 0 ]
[ "$(jget "$VERIFY1" checkpoint)" = "meta" ]
curl -fsS "${DOOR_ADDR}/ui" | grep "door" >/dev/null

# ============================================================================================
# 7. Tokens: TTLs are validated and field types are strict (400, never a silent default);
#    revocation works through the CLI and the API.
expect_code 400 POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":-1}'
expect_code 400 POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":0}'
expect_code 400 POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":9223372036854775807}'
expect_code 400 POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":"10"}'
expect_code 400 POST /v1/tokens "$DOOR_TOKEN" '{"subject":"x","roles":"dba","ttl_secs":1.5}'
expect_code 400 POST /v1/targets "$DOOR_TOKEN" '{"name":"bad","address":"127.0.0.1:1","max_session_secs":9223372036854775807}'
expect_code 400 POST /v1/targets "$DOOR_TOKEN" '{"name":"bad","address":"127.0.0.1:1","max_session_secs":-5}'
expect_code 400 POST /v1/targets "$DOOR_TOKEN" '{"name":"bad","address":"127.0.0.1:1","require_approval":"true"}'
expect_code 400 POST /v1/sessions/authorize "$DOOR_TOKEN" '{"target":["echo-open"]}'
[ "$(jget "$(api POST /v1/tokens '{"subject":"svc","roles":"dba","no_expiry":true}')" expires_at)" = "0" ]
if door token create --subject x --ttl -5 >/dev/null 2>&1; then fail "negative --ttl accepted"; fi

BOB_ID="$(jget "$BOB_JSON" id)"
door token revoke "$BOB_ID" | grep '"revoked":true' >/dev/null
expect_code 401 GET /v1/sessions "$BOB_TOK"
door token list | grep "\"id\":\"${BOB_ID}\"[^}]*\"revoked\":true" >/dev/null
if door token revoke dtok_missing >/dev/null 2>&1; then fail "revoking unknown token succeeded"; fi
expect_code 404 POST /v1/tokens/dtok_missing/revoke "$DOOR_TOKEN" '{}'
# ============================================================================================
# 8. Restarts on the same state DB.
#    Without --dev, the well-known dev admin token is refused as --admin-token (exit 2).
ADMIN2="$(jget "$(door token create --subject ops --roles admin --ttl 3600)" token)"
[ -n "$ADMIN2" ]
stop_server
free_ports PORT2 TUNNEL_PORT2 CONN_PORT2
"$BIN" server --admin-token door-dev-admin --state "$TMP/door.db" --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" --connector-port 0 >"$TMP/refuse.log" 2>&1 &
wait_exit $!
[ "$EXIT_RC" = "2" ] || fail "non-dev server with the dev admin token: exit $EXIT_RC"
grep 'refusing the well-known dev admin token' "$TMP/refuse.log" >/dev/null

#    Restarted without --dev, with hold-ssh removed from door.dcf: the dev token is revoked,
#    the undeclared config target is deleted (and audited), API-created targets survive, and
#    the audit head is anchored to a sidecar file (in its own directory, made unwritable below).
python3 - "$TMP/door.dcf" <<'PY'
import re, sys
p = sys.argv[1]
src = re.sub(r'  "hold-ssh" \{.*?\n  \}\n', "", open(p).read(), flags=re.S)
assert "hold-ssh" not in src
open(p, "w").write(src)
PY
mkdir -p "$TMP/anchor"
start_nondev() {
  "$BIN" server --bind 127.0.0.1 --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" --connector-port "$CONN_PORT2" \
    --config "$TMP/door.dcf" --state "$TMP/door.db" --audit-anchor "$TMP/anchor/audit.anchor" >>"$TMP/server2.log" 2>&1 &
  SERVER_PID=$!
  wait_health "$DOOR_ADDR"
}
export DOOR_ADDR="http://127.0.0.1:${PORT2}"
start_nondev
grep 'revoked the well-known --dev admin token' "$TMP/server2.log" >/dev/null
expect_code 401 GET /v1/targets door-dev-admin
export DOOR_TOKEN="$ADMIN2"
TARGETS2="$(door targets list)"
if echo "$TARGETS2" | grep '"hold-ssh"' >/dev/null; then fail "removed config target still present"; fi
echo "$TARGETS2" | grep '"echo-open"' >/dev/null
echo "$TARGETS2" | grep '"short-hold"' >/dev/null
api GET /v1/audit | jassert '
any(r["action"] == "target_delete" and r["target"] == "hold-ssh" and r["subject"] == "config" for r in d["audit"])
and any(r["action"] == "token_revoke" and r["subject"] == "system" for r in d["audit"])'

# ============================================================================================
# 9. The audit chain's checkpoints: the meta checkpoint and the anchor file both track the head.
# anchored VERIFY_JSON: the anchor file holds that verify's "last_id count head_hash".
anchored() { [ "$(jget "$1" last_id) $(jget "$1" count) $(jget "$1" head_hash)" = "$(cat "$TMP/anchor/audit.anchor")" ]; }
VERIFY2="$(door audit --verify)"
echo "$VERIFY2" | grep '"ok":true' >/dev/null
[ "$(jget "$VERIFY2" checkpoint)" = "meta+file" ]
anchored "$VERIFY2"

# Truncating the newest audit rows is detected, and stays detected after new writes.
stop_server
python3 - "$TMP/door.db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("DELETE FROM audit_log WHERE id = (SELECT MAX(id) FROM audit_log)")
db.commit()
PY
start_nondev
door token create --subject carol --roles dba --ttl 60 >/dev/null
VERIFY3="$(api_s GET /v1/audit/verify)"
echo "$VERIFY3" | grep '"ok":false' >/dev/null
echo "$VERIFY3" | grep 'checkpoint' >/dev/null

# After investigating, an admin re-anchors by confirming the reported head; a wrong hash is
# refused, and the re-anchor itself is audited.
if door audit reanchor --confirm 0000 >/dev/null 2>&1; then fail "re-anchor accepted a wrong head hash"; fi
door audit reanchor --confirm "$(jget "$VERIFY3" head_hash)" | grep '"reanchored":true' >/dev/null
VERIFY4="$(door audit --verify)"
echo "$VERIFY4" | grep '"ok":true' >/dev/null
anchored "$VERIFY4"
api GET /v1/audit | grep '"action":"audit_reanchor"' >/dev/null

# A failed anchor update is warned about, verify then reports the anchor stale, and reanchor
# repairs it. (root ignores directory permissions, so this needs a normal user.)
if [ "$(id -u)" != "0" ]; then
  chmod 500 "$TMP/anchor"
  door token create --subject dave --roles dba --ttl 60 >/dev/null
  chmod 700 "$TMP/anchor"
  grep 'warning: failed to update audit anchor file' "$TMP/server2.log" >/dev/null
  STALE="$(api_s GET /v1/audit/verify)"
  echo "$STALE" | grep '"ok":false' >/dev/null
  echo "$STALE" | grep 'audit anchor file is stale' >/dev/null
  door audit reanchor --confirm "$(jget "$STALE" head_hash)" | grep '"reanchored":true' >/dev/null
  VERIFY5="$(door audit --verify)"
  echo "$VERIFY5" | grep '"ok":true' >/dev/null
  anchored "$VERIFY5"
fi

# A revoked --admin-token stays revoked across restarts; only a new value rotates it. A
# pre-created empty anchor file is initialised on start instead of failing verify.
stop_server
start_admin() {
  DOOR_ADMIN_TOKEN="$1" "$BIN" server --bind 127.0.0.1 --port "$PORT2" --tunnel-port "$TUNNEL_PORT2" --connector-port "$CONN_PORT2" \
    --state "$TMP/door.db" --audit-anchor "$TMP/anchor/fresh.anchor" >>"$TMP/server3.log" 2>&1 &
  SERVER_PID=$!
}
: >"$TMP/anchor/fresh.anchor"
start_admin smoke-admin-1
wait_health "$DOOR_ADDR"
[ -s "$TMP/anchor/fresh.anchor" ]
expect_code 200 GET /v1/whoami smoke-admin-1
DOOR_TOKEN=smoke-admin-1 door audit --verify | grep '"ok":true' >/dev/null
expect_code 200 POST /v1/tokens/admin/revoke "$DOOR_TOKEN" '{}'
expect_code 401 GET /v1/whoami smoke-admin-1
stop_server
start_admin smoke-admin-1
wait_exit "$SERVER_PID"
SERVER_PID=""
[ "$EXIT_RC" = "2" ] || fail "a revoked admin token was re-enabled by a restart (exit $EXIT_RC)"
grep 'the configured admin token was revoked; set a new --admin-token / DOOR_ADMIN_TOKEN' "$TMP/server3.log" >/dev/null
start_admin smoke-admin-2
wait_health "$DOOR_ADDR"
expect_code 200 GET /v1/whoami smoke-admin-2
expect_code 401 GET /v1/whoami smoke-admin-1
stop_server

# ============================================================================================
# 10. Outbound connectors and TLS: a gateway serving TLS on every port (Linux; macOS builds of
#     door cannot serve TLS, so there the gateway is plain and connectors use --insecure-dev),
#     connectors that dial out and listen on no port, `via` targets reached only through a
#     connector, the kill switch, connector allowlists, failover, revocation, certificate pins,
#     connectors refusing a plain-TCP gateway, and UDP targets (direct and through a connector).
free_ports CPORT CTUNNEL CCONN CFAKE
CONN_TLS=(--insecure-dev)
SCHEME="http"
TLS_FLAGS=""
if [ "$(uname)" != "Darwin" ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=localhost" \
    -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" -keyout "$TMP/gw.key" -out "$TMP/gw.crt" >/dev/null 2>&1
  GW_CA="$TMP/gw.crt"
  CONN_TLS=(--ca "$GW_CA")
  SCHEME="https"
  TLS_FLAGS="--tls-cert $TMP/gw.crt --tls-key $TMP/gw.key"
fi
CADMIN="smoke-conn-admin"
export DOOR_TOKEN="$CADMIN"
# start_tls_gateway LOG API TUNNEL CONNECTOR ARGS...: a gateway with TLS where the host has it.
start_tls_gateway() {
  local log="$1" port="$2" tport="$3" cport="$4"
  shift 4
  # shellcheck disable=SC2086
  DOOR_ADMIN_TOKEN="$CADMIN" "$BIN" server --bind 127.0.0.1 --port "$port" --tunnel-port "$tport" \
    --connector-port "$cport" --connector-heartbeat 1 $TLS_FLAGS "$@" >"$log" 2>&1 &
  SERVER_PID=$!
  export DOOR_ADDR="${SCHEME}://127.0.0.1:${port}"
  wait_health "$DOOR_ADDR"
  if [ -n "$GW_CA" ]; then export DOOR_CA="$GW_CA"; fi
}
# connector_bg TOKEN LOG ARGS...: `door connector run` with its token in the environment
# (CONN_PID).
connector_bg() {
  local tok="$1" log="$2"
  shift 2
  # shellcheck disable=SC2086
  DOOR_CONNECTOR_TOKEN="$tok" "$BIN" connector run "$@" >"$log" 2>&1 &
  CONN_PID=$!
  BG_PIDS="$BG_PIDS $CONN_PID"
}
# shellcheck disable=SC2153 # free_ports set CPORT
start_tls_gateway "$TMP/conn-server.log" "$CPORT" "$CTUNNEL" "$CCONN" --state "$TMP/conn.db"
api GET /v1/health | grep "\"connector_port\":${CCONN}" >/dev/null
# Every URL in the startup output uses the scheme the gateway actually serves.
grep "door admin token ready (ui=${SCHEME}://127.0.0.1:${CPORT}/ui)" "$TMP/conn-server.log" >/dev/null
grep "door gateway listening on ${SCHEME}://127.0.0.1:${CPORT} " "$TMP/conn-server.log" >/dev/null
if [ "$SCHEME" = "https" ] && grep 'http://' "$TMP/conn-server.log" >/dev/null; then fail "TLS gateway printed an http:// URL"; fi
if [ -n "$GW_CA" ]; then
  # Without --ca / DOOR_CA the self-signed gateway is not trusted.
  if DOOR_CA='' door connector list >"$TMP/untrusted.log" 2>&1; then fail "untrusted gateway certificate accepted"; fi
  grep 'not trusted' "$TMP/untrusted.log" >/dev/null
  # A pin alone is enough when it matches, and a wrong pin is refused even with a trusted CA.
  GW_PIN="$(sed -n 's/.*DOOR_PIN): *\(sha256:[0-9a-f]*\).*/\1/p' "$TMP/conn-server.log" | head -n1)"
  OSSL_PIN="sha256:$(openssl x509 -pubkey -noout -in "$GW_CA" | openssl pkey -pubin -outform der | openssl dgst -sha256 -hex | sed 's/^.*= *//')"
  [ "$GW_PIN" = "$OSSL_PIN" ]
  DOOR_CA='' DOOR_PIN="$GW_PIN" door connector list | grep '"connectors"' >/dev/null
  BAD_PIN="sha256:0000000000000000000000000000000000000000000000000000000000000001"
  if door connector list --pin "$BAD_PIN" >"$TMP/badpin.log" 2>&1; then fail "wrong --pin accepted"; fi
  grep 'pin mismatch' "$TMP/badpin.log" >/dev/null
fi

# Connectors: one-time tokens, never shown again, refused while active.
TOK_A="$(jget "$(door connector create c-a)" token)"
TOK_B="$(jget "$(door connector create c-b)" token)"
case "$TOK_A" in dcn_*) ;; *) fail "bad connector token" ;; esac
if door connector create c-a >/dev/null 2>&1; then fail "second create replaced an active token"; fi
if door connector list | grep "$TOK_A" >/dev/null; then fail "connector list shows a token"; fi
door targets add c-echo "127.0.0.1:${ECHO_PORT}" --via c-a,c-b >/dev/null
door targets add c-hold "127.0.0.1:${HOLD_PORT}" --via c-a,c-b >/dev/null
door targets add c-out "127.0.0.1:${CFAKE}" --via c-a >/dev/null
if door targets add c-bad "127.0.0.1:${ECHO_PORT}" --via nope >/dev/null 2>&1; then fail "via an unknown connector accepted"; fi
door targets add c-echo6 "[::1]:${ECHO6_PORT}" --via c-a >/dev/null
door targets add c-out6 "[::1]:${CFAKE}" --via c-a >/dev/null
door targets add u-direct "127.0.0.1:${UDP_PORT}" --protocol udp >/dev/null
door targets add u-via "127.0.0.1:${UDP_PORT}" --protocol udp --via c-a >/dev/null
door targets add u-tcprule "127.0.0.1:${ECHO_PORT}" --protocol udp --via c-a >/dev/null
door targets add u-both "127.0.0.1:${UDP_PORT}" --protocol tcp+udp >/dev/null
if door targets add c-bad6 "::1:${ECHO6_PORT}" --via c-a >/dev/null 2>&1; then fail "unbracketed IPv6 via address accepted"; fi

# conn_echo TARGET LISTEN_PORT: `door connect --once` through the gateway; prints the reply.
conn_echo() {
  connect_bg "$TMP/cc-$2.log" "$1" --listen-port "$2" --once --no-wait --reason smoke
  wait_until grep 'door tunnel ready' "$TMP/cc-$2.log" || true
  lib send "$2" via-connector
  wait "$CONNECT_PID" 2>/dev/null || true
  CONNECT_PID=""
}
# udp_echo TARGET LISTEN_PORT [--udp]: `door connect --once` to a UDP target; prints what
# `lib udp-check` saw. door connect must exit once its session idles out.
udp_echo() {
  # shellcheck disable=SC2086
  connect_bg "$TMP/cu-$2.log" "$1" --listen-port "$2" --once --no-wait --udp-idle 1 --reason smoke ${3:-}
  wait_until grep 'door tunnel ready' "$TMP/cu-$2.log" || true
  lib udp-check "$2"
  wait_exit "$CONNECT_PID"
  CONNECT_PID=""
  if [ "$EXIT_RC" = "running" ]; then echo "door connect --once (udp) did not exit" >&2; fi
}

# Local listen ports for `door connect` in this section.
free_ports LP_NOCONN LP_UDP_DIRECT LP_UDP_BOTH LP_UDP_REFUSED LP_ECHO LP_OUT LP_ECHO6 LP_OUT6 LP_UDP_VIA \
  LP_UDP_TCPRULE LP_UDP_KILL LP_HOLD_KILL LP_FAILOVER1 LP_FAILOVER2 LP_REVOKED

# A via target is never dialed by the gateway itself: with no connector linked it is
# unreachable, although the gateway could reach the address directly.
[ -z "$(conn_echo c-echo "$LP_NOCONN")" ]
grep 'no connector for this target is connected' "$TMP/cc-${LP_NOCONN}.log" >/dev/null

# UDP, direct: datagrams reach the target and replies come back over the TLS tunnel; the
# oversized datagram is dropped at door connect, and the session is closed and audited.
[ "$(udp_echo u-direct "$LP_UDP_DIRECT")" = "UDP-ECHO:via-udp" ]
grep "tunnel ready on 127.0.0.1:${LP_UDP_DIRECT}/udp" "$TMP/cu-${LP_UDP_DIRECT}.log" >/dev/null
grep 'dropped an oversized datagram' "$TMP/cu-${LP_UDP_DIRECT}.log" >/dev/null
# tcp+udp targets carry UDP when asked; --udp on a TCP-only target is refused.
[ "$(udp_echo u-both "$LP_UDP_BOTH" --udp)" = "UDP-ECHO:via-udp" ]
if door connect c-echo --listen-port "$LP_UDP_REFUSED" --once --udp >"$TMP/cu-${LP_UDP_REFUSED}.log" 2>&1; then fail "--udp accepted for a TCP target"; fi
grep 'does not carry UDP' "$TMP/cu-${LP_UDP_REFUSED}.log" >/dev/null
api GET /v1/audit | jassert '
[a["detail"] for a in d["audit"] if a["action"] == "session_close" and a["target"] == "u-direct"][0]
  .find("transport=udp datagrams_in=2 datagrams_out=2") >= 0'

# The connector dials out (token from the environment, never argv) and listens on no port.
connector_bg "$TOK_A" "$TMP/conn-a.log" --gateway "127.0.0.1:${CCONN}" \
  --allow "127.0.0.1:${ECHO_PORT},127.0.0.0/8:${HOLD_PORT},[::1/128]:${ECHO6_PORT},udp:127.0.0.1:${UDP_PORT}" "${CONN_TLS[@]}"
CONN_A=$CONN_PID
connector_is() {
  door connector list | jassert '[c for c in d["connectors"] if c["name"] == A[0]][0]["status"] == A[1]' "$1" "$2"
}
wait_connector() { wait_until connector_is "$1" "$2" || fail "connector $1 never became $2"; }
wait_connector c-a connected
if ps -o args= -p "$CONN_A" | grep "$TOK_A" >/dev/null; then fail "connector token visible in argv"; fi
HAVE_SOCKTOOL=0
if command -v ss >/dev/null 2>&1 || command -v lsof >/dev/null 2>&1; then HAVE_SOCKTOOL=1; fi
listening_of() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltnp 2>/dev/null | grep "pid=$1," || true
  else
    lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN 2>/dev/null | sed 1d || true
  fi
}
if [ "$HAVE_SOCKTOOL" = "1" ]; then
  [ -n "$(listening_of "$SERVER_PID")" ]
  [ -z "$(listening_of "$CONN_A")" ]
else
  echo "note: neither ss nor lsof found; skipped the no-listening-port checks" >&2
fi

[ "$(conn_echo c-echo "$LP_ECHO")" = "PRIVATE-ECHO:via-connector" ]
grep "open sid=" "$TMP/conn-a.log" >/dev/null
api GET /v1/sessions | jassert '
[s for s in d["sessions"] if s["target_name"] == "c-echo" and s["status"] == "closed"][0]["connector"] == "c-a"'

# The connector's allowlist refuses what it does not list, whatever the gateway asks for.
[ -z "$(conn_echo c-out "$LP_OUT")" ]
grep "refused sid=.*not in connector allowlist" "$TMP/conn-a.log" >/dev/null
grep "not in connector allowlist" "$TMP/cc-${LP_OUT}.log" >/dev/null

# IPv6: a [::1] target is reached through the connector's IPv6 rule; another port is refused.
if [ "$HAVE_V6" = "1" ]; then
  [ "$(conn_echo c-echo6 "$LP_ECHO6")" = "V6-ECHO:via-connector" ]
  grep "open sid=.*target=\[::1\]:${ECHO6_PORT} (0:0:0:0:0:0:0:1)" "$TMP/conn-a.log" >/dev/null
  [ -z "$(conn_echo c-out6 "$LP_OUT6")" ]
  grep "not in connector allowlist" "$TMP/cc-${LP_OUT6}.log" >/dev/null
else
  echo "note: no IPv6 loopback; skipped the IPv6 connector check" >&2
fi

# UDP through a connector: the connector holds the UDP socket. Its TCP rule for ECHO_PORT
# does not let a UDP session through.
[ "$(udp_echo u-via "$LP_UDP_VIA")" = "UDP-ECHO:via-udp" ]
grep "open sid=.*target=udp:127.0.0.1:${UDP_PORT} (127.0.0.1 udp)" "$TMP/conn-a.log" >/dev/null
[ -z "$(udp_echo u-tcprule "$LP_UDP_TCPRULE")" ]
grep "refused sid=.*target=udp:127.0.0.1:${ECHO_PORT}: not in connector allowlist (udp)" "$TMP/conn-a.log" >/dev/null
grep "not in connector allowlist (udp)" "$TMP/cu-${LP_UDP_TCPRULE}.log" >/dev/null

# The kill switch cuts a UDP session: door connect --once sees its session end and exits.
connect_bg "$TMP/cu-${LP_UDP_KILL}.log" u-via --listen-port "$LP_UDP_KILL" --once --no-wait --udp-idle 600 --reason kill
wait_log "$TMP/cu-${LP_UDP_KILL}.log" 'door tunnel ready'
lib kill-udp "$LP_UDP_KILL" "$BIN" "$TMP/cu-${LP_UDP_KILL}.log"
wait_exit "$CONNECT_PID"
CONNECT_PID=""
[ "$EXIT_RC" != "running" ] || fail "door connect kept a killed UDP session"
api GET /v1/sessions | jassert '
any(s["status"] == "terminated" and s["connector"] == "c-a" for s in d["sessions"] if s["target_name"] == "u-via")
and any(s["status"] == "closed" for s in d["sessions"] if s["target_name"] == "u-via")'

# The kill switch on a session carried by a connector.
connect_bg "$TMP/cc-${LP_HOLD_KILL}.log" c-hold --listen-port "$LP_HOLD_KILL" --once --no-wait --reason kill
wait_log "$TMP/cc-${LP_HOLD_KILL}.log" 'door tunnel ready'
KSID="$(sed -n 's/.*session=\([^)]*\)).*/\1/p' "$TMP/cc-${LP_HOLD_KILL}.log" | head -n1)"
[ -n "$KSID" ]
lib kill-held "$LP_HOLD_KILL" "$BIN" "$KSID"
wait "$CONNECT_PID" 2>/dev/null || true
CONNECT_PID=""

# Failover: a second connector serves the same targets; kill the first and sessions move.
# Its allowlist is a port range that takes in both backends (the ports are random, so order them).
B_LO=$((ECHO_PORT < HOLD_PORT ? ECHO_PORT : HOLD_PORT))
B_HI=$((ECHO_PORT < HOLD_PORT ? HOLD_PORT : ECHO_PORT))
connector_bg "$TOK_B" "$TMP/conn-b.log" --gateway "127.0.0.1:${CCONN}" --allow "127.0.0.0/8:${B_LO}-${B_HI}" "${CONN_TLS[@]}"
CONN_B=$CONN_PID
wait_connector c-b connected
kill -9 "$CONN_A"
wait "$CONN_A" 2>/dev/null || true
wait_connector c-a disconnected
[ "$(conn_echo c-echo "$LP_FAILOVER1")" = "PRIVATE-ECHO:via-connector" ]
[ "$(conn_echo c-echo "$LP_FAILOVER2")" = "PRIVATE-ECHO:via-connector" ]
api GET /v1/sessions | jassert '
len([s for s in d["sessions"] if s["target_name"] == "c-echo" and s["status"] == "closed"]) >= 3
and sum(1 for s in d["sessions"] if s["target_name"] == "c-echo" and s["status"] == "closed" and s["connector"] == "c-b") >= 2'

# Revoking a connector drops its link; it stops (exit 3) instead of retrying forever.
door connector revoke c-b | grep '"revoked":true' >/dev/null
wait_exit "$CONN_B"
[ "$EXIT_RC" = "3" ] || fail "revoked connector exited $EXIT_RC"
grep 'rejected the connector token' "$TMP/conn-b.log" >/dev/null
wait_connector c-b revoked
[ -z "$(conn_echo c-echo "$LP_REVOKED")" ]

# A connector never sends its token to a gateway that does not speak TLS.
if [ -n "$GW_CA" ]; then
  bg_lib fake-gateway "$CFAKE" "$TMP/fake-gw.bin"
  TOK_C="$(jget "$(door connector create c-c)" token)"
  connector_bg "$TOK_C" "$TMP/conn-plain.log" --gateway "127.0.0.1:${CFAKE}" --allow "127.0.0.1:1"
  wait_log "$TMP/conn-plain.log" 'is the gateway serving TLS'
  kill "$CONN_PID" 2>/dev/null || true
  wait "$CONN_PID" 2>/dev/null || true
  if grep "$TOK_C" "$TMP/fake-gw.bin" >/dev/null; then fail "connector sent its token to a plain gateway"; fi
  if grep 'DOOR-CONN' "$TMP/fake-gw.bin" >/dev/null; then fail "connector spoke its protocol in clear text"; fi
  if grep 'connected to gateway' "$TMP/conn-plain.log" >/dev/null; then fail "connector linked to a plain gateway"; fi
fi
api GET /v1/audit | jassert '
all(w in {a["action"] for a in d["audit"]}
    for w in ("connector_create", "connector_connect", "connector_disconnect", "connector_open", "connector_revoke"))'
door audit --verify | grep '"ok":true' >/dev/null
stop_server
unset DOOR_CA

# Without TLS, a gateway on a non-loopback address warns loudly.
DOOR_ADMIN_TOKEN="$CADMIN" "$BIN" server --bind 0.0.0.0 --port "$CPORT" --tunnel-port "$CTUNNEL" --connector-port 0 \
  --state "$TMP/conn-plain.db" >"$TMP/plain-warn.log" 2>&1 &
SERVER_PID=$!
wait_health "http://127.0.0.1:${CPORT}"
stop_server
grep 'WARNING: door is serving the API, tunnel and connector ports WITHOUT TLS' "$TMP/plain-warn.log" >/dev/null

# ============================================================================================
# 11. Connector client tunnels: a process on a connector host reaches a gateway-side target, a
#     target behind ANOTHER connector, and a UDP target through the connector's own link, with
#     that connector talking to nothing but the gateway's connector port; RBAC is by the
#     connector's roles (none: nothing), and removing its role or revoking it cuts sessions.
free_ports GPORT GTUN GCONN L_SIEM L_REMOTE L_SECRET L_UDP L_HOLD LP_REMOTE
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
  siem { address = "127.0.0.1:${ECHO_PORT}"
    allowed_roles = ["siem-shipper", "admin"]
    record_session = true }
  "siem-hold" { address = "127.0.0.1:${HOLD_PORT}"
    allowed_roles = ["siem-shipper"] }
  remote { address = "127.0.0.1:${ECHO_PORT}"
    via = "c-srv"
    allowed_roles = ["siem-shipper"] }
  secret { address = "127.0.0.1:${ECHO_PORT}"
    allowed_roles = ["dba"] }
  syslog { protocol = "udp"
    address = "127.0.0.1:${UDP_PORT}"
    allowed_roles = ["siem-shipper"] }
}
EOF
door validate "$TMP/ct.dcf" | grep '2 connector(s)' >/dev/null
printf 'connectors { bad { roles = "admin" } }\n' >"$TMP/ct-bad.dcf"
if door validate "$TMP/ct-bad.dcf" >"$TMP/ct-bad.log" 2>&1; then fail "admin role accepted for a connector"; fi
grep 'cannot be given to a connector' "$TMP/ct-bad.log" >/dev/null
start_tls_gateway "$TMP/ct-server.log" "$GPORT" "$GTUN" "$GCONN" --config "$TMP/ct.dcf" --state "$TMP/ct.db"
TOK_SRV="$(jget "$(door connector create c-srv)" token)"
TOK_SHIP="$(jget "$(door connector create c-ship)" token)"
door connector list | jassert '
{c["name"]: c for c in d["connectors"]}["c-ship"]["roles"] == "siem-shipper"
and {c["name"]: c for c in d["connectors"]}["c-ship"]["max_client_sessions"] == 4
and {c["name"]: c for c in d["connectors"]}["c-srv"]["roles"] == ""'
connector_bg "$TOK_SRV" "$TMP/ct-srv.log" --gateway "127.0.0.1:${GCONN}" --allow "127.0.0.1:${ECHO_PORT}" "${CONN_TLS[@]}"
# The shipper's connector has no client credentials and no gateway address but its connector
# port: no DOOR_ADDR, no DOOR_TOKEN, an empty allowlist (it serves nothing).
env -u DOOR_ADDR -u DOOR_TOKEN DOOR_CONNECTOR_TOKEN="$TOK_SHIP" "$BIN" connector run --gateway "127.0.0.1:${GCONN}" \
  --client-tunnels "siem=127.0.0.1:${L_SIEM},remote=127.0.0.1:${L_REMOTE},secret=127.0.0.1:${L_SECRET},udp:syslog=127.0.0.1:${L_UDP},siem-hold=127.0.0.1:${L_HOLD}" \
  "${CONN_TLS[@]}" >"$TMP/ct-ship.log" 2>&1 &
CT_SHIP=$!
BG_PIDS="$BG_PIDS $CT_SHIP"
wait_connector c-srv connected
wait_connector c-ship connected
grep "client tunnel siem -> tcp:127.0.0.1:${L_SIEM} (sessions ride the gateway link)" "$TMP/ct-ship.log" >/dev/null
grep "client tunnel syslog -> udp:127.0.0.1:${L_UDP}" "$TMP/ct-ship.log" >/dev/null
wait_log "$TMP/ct-ship.log" 'connected to gateway'

# TCP to a gateway-side target and to a target behind the other connector; UDP to a UDP target.
[ "$(lib send "$L_SIEM" from-ship)" = "PRIVATE-ECHO:from-ship" ]
[ "$(lib send "$L_REMOTE" relayed)" = "PRIVATE-ECHO:relayed" ]
grep "client tunnel siem: open (tcp)" "$TMP/ct-ship.log" >/dev/null
grep "open sid=.*target=127.0.0.1:${ECHO_PORT}" "$TMP/ct-srv.log" >/dev/null
[ "$(lib udp-send "$L_UDP" log-line)" = "UDP-ECHO:log-line" ]
api GET /v1/sessions | jassert '
(lambda by: by["siem"]["status"] == "closed" and by["siem"]["connector"] == ""
    and by["siem"]["bytes_in"] == len("from-ship")
    and by["remote"]["connector"] == "c-srv" and "syslog" in by)(
  {s["target_name"]: s for s in d["sessions"] if s["subject"] == "connector:c-ship"})'

# RBAC: the connector's role is not in the target's allowed_roles; the refusal is audited.
[ -z "$(lib send "$L_SECRET" nope)" ]
grep "client tunnel secret: refused: access denied to target 'secret'" "$TMP/ct-ship.log" >/dev/null
api GET /v1/audit | jassert '
any(x["subject"] == "connector:c-ship" and x["action"] == "session_authorize" and x["target"] == "secret"
    and x["outcome"] == "denied" for x in d["audit"])
and any(x["subject"] == "connector:c-ship" and x["action"] == "session_connect"
    and "origin=connector-link" in x["detail"] for x in d["audit"])'

# wait_line FILE LINE: wait for a whole line in a hold-client output file.
wait_line() { wait_until grep -x "$2" "$1" || fail "expected '$2' in $1: $(cat "$1" 2>/dev/null)"; }

# Only the connector port: while a client session is open, every connection the shipper's
# connector dialed goes to the gateway's connector port, none to its API or tunnel port.
: >"$TMP/hold1.out"
python3 "$LIB" hold-client "$L_HOLD" "$TMP/hold1.out" &
HOLD1=$!
wait_line "$TMP/hold1.out" READY
dialed_ports() {
  if command -v ss >/dev/null 2>&1; then
    ss -Htnp state established 2>/dev/null | grep "pid=$1," | awk '{print $3, $4}'
  else
    lsof -nP -a -p "$1" -iTCP -sTCP:ESTABLISHED 2>/dev/null | sed 1d | awk '{print $9}' | sed 's/->/ /'
  fi
}
if [ "$HAVE_SOCKTOOL" = "1" ]; then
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
fi
# The live client session counts against the connector's limit.
door connector list | jassert '[c for c in d["connectors"] if c["name"] == "c-ship"][0]["client_sessions"] >= 1'

# Removing the connector's role cuts its live session at once and refuses new ones.
door connector roles c-ship | jassert 'd["roles"] == "" and d["client_sessions_cut"] >= 1'
wait_line "$TMP/hold1.out" CUT
wait "$HOLD1" 2>/dev/null || true
[ -z "$(lib send "$L_SIEM" no-role)" ]
grep "holds no roles" "$TMP/ct-ship.log" >/dev/null
api GET /v1/sessions | jassert '
[s for s in d["sessions"] if s["subject"] == "connector:c-ship" and s["target_name"] == "siem-hold"][0]["status"] == "terminated"'

# Revoking the connector cuts its client sessions too; it exits with 3.
door connector roles c-ship siem-shipper | grep '"roles":"siem-shipper"' >/dev/null
: >"$TMP/hold2.out"
python3 "$LIB" hold-client "$L_HOLD" "$TMP/hold2.out" &
HOLD2=$!
wait_line "$TMP/hold2.out" READY
door connector revoke c-ship | grep '"revoked":true' >/dev/null
wait_line "$TMP/hold2.out" CUT
wait "$HOLD2" 2>/dev/null || true
wait_exit "$CT_SHIP"
[ "$EXIT_RC" = "3" ] || fail "revoked client connector exited $EXIT_RC"
# Its listeners are gone with it; the serving connector never noticed.
[ -z "$(lib send "$L_SIEM" after-revoke)" ]
wait_connector c-srv connected
[ "$(conn_echo remote "$LP_REMOTE")" = "PRIVATE-ECHO:via-connector" ]
api GET /v1/audit | jassert '
all(w in {a["action"] for a in d["audit"]} for w in ("connector_roles", "session_terminate", "connector_revoke"))'
door audit --verify | grep '"ok":true' >/dev/null
stop_server
unset DOOR_CA

# ============================================================================================
# 12. --bind: the API, tunnel and connector ports listen on exactly the address given (and not
#     on another one), and the startup lines print that address.
# bind_check BIND URL_HOST OTHER_HOST NAME: a dev gateway started with --bind BIND.
bind_check() {
  local bind="$1" urlhost="$2" other="$3" log="$TMP/bind-$4.log" p
  free_ports B_PORT B_TUN B_CONN
  "$BIN" server --dev --bind "$bind" --port "$B_PORT" --tunnel-port "$B_TUN" --connector-port "$B_CONN" \
    --state "$TMP/bind-$4.db" >"$log" 2>&1 &
  SERVER_PID=$!
  wait_until curl -fsS -g "http://${urlhost}:${B_PORT}/v1/health" || fail "--bind $bind: no gateway: $(cat "$log")"
  grep -F "door gateway listening on http://${urlhost}:${B_PORT} " "$log" >/dev/null || fail "--bind $bind: $(cat "$log")"
  grep -F "(ui=http://${urlhost}:${B_PORT}/ui)" "$log" >/dev/null || fail "--bind $bind: $(cat "$log")"
  if grep 'WITHOUT TLS' "$log" >/dev/null; then fail "--bind $bind: a loopback address drew the no-TLS warning"; fi
  for p in "$B_PORT" "$B_TUN" "$B_CONN"; do
    [ "$(lib can-connect "$bind" "$p")" = "yes" ] || fail "--bind $bind: nothing listens on port $p"
    [ "$(lib can-connect "$other" "$p")" = "no" ] || fail "--bind $bind: port $p also answers on $other"
  done
  stop_server
}
# 127.0.0.2 is not 127.0.0.1 but Linux routes all of 127/8 on lo; macOS has only 127.0.0.1 on
# lo0 unless it is aliased.
if python3 -c 'import socket; socket.socket().bind(("127.0.0.2", 0))' 2>/dev/null; then
  bind_check 127.0.0.2 127.0.0.2 127.0.0.1 v4
else
  echo "note: 127.0.0.2 cannot be bound here (macOS without an lo0 alias); skipped the --bind 127.0.0.2 check" >&2
fi
if [ "$HAVE_V6" = "1" ]; then
  bind_check ::1 '[::1]' 127.0.0.1 v6
else
  echo "note: no IPv6 loopback; skipped the --bind ::1 check" >&2
fi

echo "ALL SMOKE CHECKS PASSED ($("$BIN" version))"
