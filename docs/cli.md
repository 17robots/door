# CLI & HTTP API Reference

## Environment Variables

Flags override environment variables, which override the active context in `~/.door/config.dcf`.

| Variable | Default | Description |
| :--- | :--- | :--- |
| `DOOR_ADDR` | `http://127.0.0.1:9200` | Door control plane URL (overrides active context) |
| `DOOR_TOKEN` | *(none)* | Bearer / `X-Door-Token` authentication token (overrides active context) |
| `DOOR_CONFIG` | `~/.door/config.dcf` | Override path to saved CLI contexts file (mode `0600`) |
| `DOOR_CONTEXT` | *(active context)* | Select a named saved context from `~/.door/config.dcf` (same as `--context`) |
| `DOOR_CERT` | *(none)* | Path (or inline JSON) to a Dial Ed25519 `dial-access-cert-v1` |
| `DOOR_ADMIN_TOKEN` | *(none)* | `door server` admin token when `--admin-token` is not given; keeps it out of the process arguments |
| `DOOR_VIA_DIAL` | *(none)* | Set to `1` to automatically mint short-lived Ed25519 certs from `DIAL_ADDR` on `door connect`, `ssh`, `proxy`, and `exec` |
| `DIAL_ADDR`, `DIAL_TOKEN` | `http://127.0.0.1:8200`, *(none)* | Dial address and token for `--via-dial` (or `--dial-addr`, `--dial-token`) |
| `DOOR_CA` | *(system roots)* | PEM file of CA certificates to trust for an `https://` gateway, its TLS tunnel port, and (for `door connector run`) its connector port. Same as `--ca` |
| `DOOR_PIN` | *(none)* | `sha256:<64 hex>` pin of the gateway certificate's public key (SPKI). Same as `--pin`; with `DOOR_CA` too, both must match. Linux builds only |
| `DOOR_TLS_CERT`, `DOOR_TLS_KEY` | *(none)* | `door server` certificate chain and private key (PEM), as `--tls-cert` / `--tls-key` |
| `DOOR_CONNECTOR_TOKEN` | *(none)* | The connector's token for `door connector run` (or `--token-file`) |
| `DOOR_CONNECTOR_GATEWAY` | *(none)* | `door connector run --gateway` default (`host:port` of the connector port) |
| `DOOR_CONNECTOR_ALLOW` | *(empty: refuse all)* | `door connector run --allow` default |
| `DOOR_CONNECTOR_CLIENT_TUNNELS` | *(none)* | `door connector run --client-tunnels` default |
| `DIAL_UI_URL`, `DOOR_UI_URL`, `DESK_UI_URL`, `DECK_UI_URL` | *(none)* | Optional `http(s)://` portal URLs exposed in `/v1/health` (`suite`) and `/ui/suite` for the live 17robots Suite Switcher in `/ui` |

## Commands

```text
door init       [door.dcf]
door server     [--config door.dcf] [--admin-token TOK] [--bind ADDR] [--port 9200] [--tunnel-port 9202]
                [--connector-port 9203] [--connector-heartbeat 10] [--tls-cert C --tls-key K]
                [--dial-addr URL] [--audit-anchor FILE] [--dev] [--ui|--no-ui]
door login      [--server URL] [--token TOKEN] [--ca PATH] [--pin sha256:HEX] [--context NAME] [--no-verify]
door logout     [context]
door whoami     [--table|--json]
door doctor     [--json]
door context    list [--table|--json] | use <name> | rm <name> | current
door targets    list [--table|--json] | add <name> <host:port> [--protocol P] [--roles R] [--require-approval] [--via c1,c2] | rm <name>
door connect    <target> [--listen-port 19222|0] [--once] [--udp] [--udp-idle 60] [--via-dial] [--cert-ttl 300] [--reason TEXT] [--cert FILE] [--wait 300|--no-wait] [--request ID]
door ssh        [user@]<target> [--user USER] [--reason TEXT] [--wait 300|--no-wait] [--request ID] [-- <ssh-args...>]
door ssh-config [--install]
door proxy      <target> [--reason TEXT] [--wait 300|--no-wait] [--request ID]
door exec       <target> [--reason TEXT] [--wait 300|--no-wait] [--request ID] -- <cmd...>
door open       <http-target> [--print]
door sessions   list [--table|--json] | kill <id> | recording <id> [--raw|--json]
door requests   list [--table|--json] | show <id> [--peek] | approve <id> | deny <id>
door token      create [--subject S] [--roles R] [--ttl SECS|--no-expiry] | list [--table|--json] | revoke <id>
door audit      [--verify] [--table|--json] | reanchor --confirm <head_hash>
door connector  create <name> [--roles R1,R2] | list [--table|--json] | revoke <name> | roles <name> [R1,R2]
door connector  run --gateway HOST:PORT --allow [udp:]CIDR|IP|[IPv6]|HOST:PORTS,... [--token-file F]
                [--client-tunnels [udp:]TARGET=127.0.0.1:PORT,...] [--ca F | --pin sha256:HEX] [--insecure-dev] [--max-backoff 30]
door validate   <door.dcf>
door schemas    [DIR]
door completions <bash|zsh|fish>
door self-update [VERSION] [--check] [--force]
door version    (-V, --version)
```

`door <command> --help` (or `-h`) prints that command's usage and exits `0` without doing anything else: no state database, no listener, no call to the gateway. `door help <command>` does the same.

Every client command takes `--server URL`, `--token TOKEN`, `--context NAME`, `--ca FILE`, and `--pin sha256:HEX` (or their `DOOR_*` env vars / saved `~/.door/config.dcf` context). Output automatically switches between human-readable tables/summaries on a TTY and raw JSON when piped or given `--json` (use `--table` to force human formatting).

- `door login` verifies credentials against `GET /v1/whoami` (unless `--no-verify` is passed) and saves a named context to `~/.door/config.dcf` (`0600`), disabling terminal echo when prompting interactively for a bearer token. `door logout [context]` removes the active or named context; `door context` lists, switches (`use`), or deletes (`rm`) saved contexts; `door whoami` displays the caller's identity and roles; `door doctor` diagnoses config permissions, TLS/pin settings, gateway `/v1/health`, `/v1/whoami`, and connector status.
- `door server` automatically discovers and loads `./door.dcf` in the current directory when `--config` is omitted.
- `door server --tls-cert C --tls-key K` serves the API, the tunnel port and the connector port over TLS (1.2 minimum; Linux builds only) and prints the certificate's public-key pin. Every URL it prints at startup (`ui=`, `listening on`) is `https://` then. Without TLS, binding to a non-loopback address prints a warning.
- `door server --bind` is the one address the API, tunnel and connector ports listen on: `127.0.0.1` (the default), `localhost`, any IPv4 address, `0.0.0.0` for all of them, or an IPv6 address, bare or in brackets (`::1`, `[2001:db8::5]`, `::` for all). A host name, a zone id (`fe80::1%eth0`) or an address no interface on the host has exits `2` before anything starts, and the startup lines print the address as bound (`localhost` as `127.0.0.1`, IPv6 in brackets). `--port` and `--tunnel-port` take port numbers (1 to 65535); `door connect --listen-port` takes 0 to 65535 (`0` binds a free ephemeral port).
- `door server --connector-port` (default 9203, `0` disables) is where connectors link in; `--connector-heartbeat` (1 to 300 s, default 10) sets the heartbeat, and a connector silent for three heartbeats is marked disconnected.
- `door server --audit-anchor FILE` mirrors the audit checkpoint into `FILE` (see [JIT & auditing](jit-and-auditing.md#tamper-evident-sha-256-audit-chain)).
- `door connector ...`: tokens, `run`, allowlists, client tunnels, roles and exit codes are described in [Connectors](connectors.md).
- `door connect` listens on `127.0.0.1:<--listen-port>` until Ctrl-C and carries **every** local connection, one after another or several at once, over **its own new session**: a session grant is single-use, so each connection authorizes a fresh session (the one authorized at start-up serves the first connection if it arrives within 60 s). Pass `--listen-port 0` to pick an ephemeral free port; if `--listen-port` is omitted and default port `19222` is busy, `door connect` automatically falls back to a free ephemeral port and prints the bound port plus a protocol-aware client hint (`psql`, `redis-cli`, `ssh`, etc.). Each session is audited, recorded, bounded by the target's `max_session_secs`, and cut by `door sessions kill <id>` on its own; the listener keeps running. It stops when the gateway refuses a new authorization (for example a revoked token or an expired `--via-dial` certificate). Up to 64 tunnels run at once. `--once` serves one connection and exits. The gateway's host name in `DOOR_ADDR` is resolved for the tunnel port too.
- On a UDP target (`protocol = "udp"`, or `"tcp+udp"` with `--udp`), `door connect` listens on **UDP** `127.0.0.1:<--listen-port>` and gives each local peer its own session, closed after `--udp-idle` seconds (1 to 3600, default 60) without a datagram. `--once` serves the first peer and exits when its session ends. `--udp` on a TCP-only target is an error. See [UDP targets](targets-and-rbac.md#udp-targets).
- On a `require_approval` target, `door connect`, `door ssh`, `door proxy`, and `door exec` file a JIT request and wait for it (see [JIT](jit-and-auditing.md#just-in-time-jit-break-glass-workflow)). Such a session carries exactly one connection, since an approval covers one session.
- `door ssh [user@]<target> [-- <ssh-args...>]` opens an ephemeral tunnel (`127.0.0.1:0`) and launches `ssh -o HostKeyAlias=<target> -p <port> [user@]127.0.0.1 ...` so ephemeral ports never trigger `known_hosts` warnings.
- `door ssh-config [--install]` fetches SSH targets from the active gateway and outputs OpenSSH `Host <name>` blocks with `ProxyCommand door proxy <name>` and `HostKeyAlias <name>`. With `--install`, it writes `~/.ssh/config.d/door.conf` (mode `0600`) and idempotently adds `Include config.d/door.conf` at the top of `~/.ssh/config`.
- `door proxy <target>` relays raw stdin/stdout over a single audited tunnel (status/errors on stderr), designed for OpenSSH `ProxyCommand door proxy %h`.
- `door exec <target> -- <cmd...>` opens an ephemeral loopback tunnel, exports `DOOR_LOCAL_HOST`, `DOOR_LOCAL_PORT`, `DOOR_TARGET`, and protocol-specific variables (`PGHOST`/`PGPORT`, `REDISCLI_HOST`/`REDISCLI_PORT`, `MYSQL_HOST`/`MYSQL_TCP_PORT`, `DOOR_LOCAL_URL`), runs `<cmd...>`, tears down the tunnel on exit, and propagates the child exit code.
- `door open <http-target> [--print]` prints the `/app/<target>/` URL and opens it in your default browser when attached to a TTY (`--print` or piped stdout prints the URL without opening a browser).
- `door completions <bash|zsh|fish>` emits nested subcommand, per-command flag, and dynamic target/context tab-completions.

## Key HTTP Endpoints

| Method | Path | Purpose |
| :--- | :--- | :--- |
| `GET` | `/ui`, `/ui/suite` | Embedded Zero-Trust Web Console (`Simple \| Full` mode) & configured 17robots Suite Switcher links |
| `POST` | `/v1/ui/session`, `/v1/ui/logout` | Mint or clear the `HttpOnly` `door_app_session` cookie (`Path=/app`) bound to the caller's bearer token for browser app access |
| `*` | `/app/:target`, `/app/:target/*` | Browser Web App Launcher HTTP/1.1 reverse proxy for `protocol == "http"` targets (enforces cookie/bearer auth, RBAC, JIT approval, redirect rewriting & audit logging) |
| `GET` | `/v1/health`, `/metrics` | Gateway health (including `connector_port`, `tls`, and `suite`) & Prometheus metrics |
| `GET/POST` | `/v1/targets`, `/v1/targets/delete` | Manage zero-trust targets |
| `POST` | `/v1/sessions/authorize` | Authorize single-use tunnel grant (or HTTP 202 JIT request) |
| `GET/POST` | `/v1/sessions`, `/v1/sessions/:id/terminate`, `/v1/sessions/:id/recording` | Inspect sessions, live kill-switch, & transcripts |
| `GET/POST` | `/v1/requests`, `/v1/requests/:id`, `/v1/requests/:id/approve`, `/v1/requests/:id/deny` | JIT break-glass approval queue; the requester collects an approved grant from `GET /v1/requests/:id` |
| `GET/POST` | `/v1/tokens`, `/v1/tokens/:id/revoke` | Manage and revoke RBAC tokens (admin) |
| `GET/POST` | `/v1/connectors`, `/v1/connectors/:name/revoke` | List connectors with live status, create one (body `{"name": "...", "roles": [...]}`; the response carries the token once; `409` while a token is active), revoke one (admin) |
| `POST` | `/v1/connectors/:name/roles` | Replace a connector's client-tunnel roles (body `{"roles": [...]}`, `[]` removes them); the response reports `client_sessions_cut` (admin) |
| `GET` | `/v1/audit`, `/v1/audit/verify` | Tamper-evident SHA-256 audit log & chain verification |
| `POST` | `/v1/audit/reanchor` | Accept the current log as trusted after a checkpoint mismatch (admin; body `{"confirm_head_hash": "..."}`) |
| `GET` | `/v1/whoami` | The caller's subject, roles and whether it is an admin |

Who sees which sessions, requests, audit rows and recordings is described under [Visibility](jit-and-auditing.md#bounded-session-transcript-recording); JIT status codes under [Status codes](jit-and-auditing.md#status-codes).

### Request validation

JSON bodies must be objects, and every field must have the documented type: `"ttl_secs":"10"` or `"require_approval":"true"` is a `400`, not a silent default. Integers must be whole numbers that fit in 64 bits.

| Field | Accepted values |
| :--- | :--- |
| `POST /v1/tokens` `ttl_secs` | 1 to 31536000 (default 86400). `0` or negative is a `400` unless `"no_expiry": true` is sent instead |
| `POST /v1/targets` `max_session_secs` | 1 to 86400 (default 3600) |
| `POST /v1/targets` `protocol` | a string (default `"tcp"`): `"udp"` carries UDP only, `"tcp+udp"` both, anything else TCP only |
| `POST /v1/targets` `allowed_roles` | comma-separated string or array of strings (default `"admin"`) |
| `POST /v1/targets` `via` | comma-separated string or array of connector names that must exist; the `address` must then be `host:port` |
| `POST /v1/connectors` `name` | 1 to 64 letters, digits, `.`, `_` and `-` |
| `POST /v1/connectors` / `/v1/connectors/:name/roles` `roles` | comma-separated string or array of role names (no spaces or commas, at most 64 characters); never `admin` or `*`. Required on `/roles` |
| `POST /v1/tokens` `subject` | not starting with `dial:` or `connector:` (reserved identities) |
