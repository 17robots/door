# CLI & HTTP API Reference

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `DOOR_ADDR` | `http://127.0.0.1:9200` | Door control plane URL |
| `DOOR_TOKEN` | *(none)* | Bearer / `X-Door-Token` authentication token |
| `DOOR_CERT` | *(none)* | Path (or inline JSON) to a Dial Ed25519 `dial-access-cert-v1` |
| `DOOR_ADMIN_TOKEN` | *(none)* | `door server` admin token when `--admin-token` is not given; keeps it out of the process arguments |
| `DOOR_VIA_DIAL` | *(none)* | Set to `1` to automatically mint short-lived Ed25519 certs from `DIAL_ADDR` on `door connect` |
| `DOOR_CA` | *(system roots)* | PEM file of CA certificates to trust for an `https://` gateway, its TLS tunnel port, and (for `door connector run`) its connector port. Same as `--ca` |
| `DOOR_PIN` | *(none)* | `sha256:<64 hex>` pin of the gateway certificate's public key (SPKI). Same as `--pin`; with `DOOR_CA` too, both must match. Linux builds only |
| `DOOR_TLS_CERT`, `DOOR_TLS_KEY` | *(none)* | `door server` certificate chain and private key (PEM), as `--tls-cert` / `--tls-key` |
| `DOOR_CONNECTOR_TOKEN` | *(none)* | The connector's token for `door connector run` (or name another variable with `--token-env`) |
| `DOOR_CONNECTOR_GATEWAY` | *(none)* | `door connector run --gateway` default (`host:port` of the connector port) |
| `DOOR_CONNECTOR_ALLOW` | *(empty: refuse all)* | `door connector run --allow` default |
| `DOOR_CONNECTOR_CLIENT_TUNNELS` | *(none)* | `door connector run --client-tunnels` default |

## Commands

```text
door server   [--config door.dcf] [--admin-token TOK] [--bind 127.0.0.1|0.0.0.0] [--port 9200] [--tunnel-port 9202]
              [--connector-port 9203] [--connector-heartbeat 10] [--tls-cert C --tls-key K]
              [--dial-addr URL] [--audit-anchor FILE] [--dev] [--ui]
door targets  list | add <name> <host:port> [--protocol P] [--roles R] [--require-approval] [--via c1,c2] | rm <name>
door connect  <target> [--listen-port 19222] [--once] [--udp] [--udp-idle 60] [--via-dial] [--cert-ttl 300] [--reason TEXT] [--cert FILE] [--wait 300|--no-wait] [--request ID]
door sessions list|kill|recording <id>
door requests list|show|approve|deny <id>
door token    create [--subject S] [--roles R] [--ttl SECS|--no-expiry] | list | revoke <id>
door audit    [--verify] | reanchor --confirm <head_hash>
door connector create <name> [--roles R1,R2] | list | revoke <name> | roles <name> [R1,R2]
door connector run --gateway HOST:PORT --allow [udp:]CIDR|IP|[IPv6]|HOST:PORTS,... [--token-env VAR | --token-file F]
              [--client-tunnels [udp:]TARGET=127.0.0.1:PORT,...] [--ca F | --pin sha256:HEX] [--insecure-dev] [--max-backoff 30]
door validate <door.dcf>
door schemas  [install]
```

`door <command> --help` (or `-h`) prints that command's usage and exits `0` without doing anything else: no state database, no listener, no call to the gateway. `door help <command>` does the same.

`door tokens ...` is accepted as an alias for `door token ...`, and `door connectors ...` for `door connector ...`.

Every client command takes `--ca FILE` and `--pin sha256:HEX` (or `DOOR_CA` / `DOOR_PIN`) to verify an `https://` gateway; without them the system roots are used.

- `door server --tls-cert C --tls-key K` serves the API, the tunnel port and the connector port over TLS (1.2 minimum; Linux builds only) and prints the certificate's public-key pin. Every URL it prints at startup (`ui=`, `listening on`) is `https://` then. Without TLS, binding to a non-loopback address prints a warning.
- `door server --connector-port` (default 9203, `0` disables) is where connectors link in; `--connector-heartbeat` (1 to 300 s, default 10) sets the heartbeat, and a connector silent for three heartbeats is marked disconnected.
- `door connector create <name>` prints a one-time `dcn_` token (stored hashed). It is refused while the connector has an active token: revoke first to rotate.
- `door connector create <name> --roles R1,R2` also grants the roles the connector holds for its own client tunnels (none by default; `admin` and `*` are refused).
- `door connector roles <name> [R1,R2]` replaces those roles (none given: removes them all) and cuts every live client session of that connector the new roles no longer allow.
- `door connector revoke <name>` drops the connector's link and cuts its live tunnels, including its client tunnels.
- `door connector list` prints each connector's `status` (`connected`, `disconnected`, `revoked`, `no token`), `last_seen`, `version`, `remote_addr`, `roles`, `max_client_sessions` and live `client_sessions`.
- `door connector run` takes its token from the environment (`DOOR_CONNECTOR_TOKEN`, or `--token-env`) or a `--token-file` that only its owner can read; there is no flag that takes the token itself. It refuses a gateway that does not speak TLS unless `--insecure-dev`, refuses every target when `--allow` is empty, and exits `3` when the gateway rejects its token. See [Connectors](connectors.md).
- `door connector run --client-tunnels 'wazuh=127.0.0.1:1514,udp:syslog=127.0.0.1:514'` listens on those loopback addresses and carries every local connection (UDP: every local peer, idle-closed after 60 s) to the named target as a session the connector opens **over its own link**, authorized as `connector:<name>` with the connector's roles. Only the connector port is needed. The listen address must be in `127.0.0.0/8` (or `localhost`); up to 16 entries. See [Client tunnels](connectors.md#client-tunnels-clients-on-a-connector-host).

- `door server --audit-anchor FILE` mirrors the audit checkpoint into `FILE` (see [JIT & auditing](jit-and-auditing.md#tamper-evident-sha-256-audit-chain)).
- `door connect` listens on `127.0.0.1:<--listen-port>` until Ctrl-C and carries **every** local connection, one after another or several at once, over **its own new session**: a session grant is single-use, so each connection authorizes a fresh session (the one authorized at start-up serves the first connection if it arrives within 60 s). Each session is audited, recorded, bounded by the target's `max_session_secs`, and cut by `door sessions kill <id>` on its own; the listener keeps running. It stops when the gateway refuses a new authorization (for example a revoked token or an expired `--via-dial` certificate). Up to 64 tunnels run at once. `--once` serves one connection and exits (the behaviour before this release).
- On a UDP target (`protocol = "udp"`, or `"tcp+udp"` with `--udp`), `door connect` listens on **UDP** `127.0.0.1:<--listen-port>` and gives each local peer (source address and port) its own session, opened by the peer's first datagram and closed after `--udp-idle` seconds (1 to 3600, default 60) without a datagram either way. Up to 64 peers at once; datagrams over 16384 bytes, and empty ones, are dropped. `--once` serves the first peer and exits when its session ends (idle, deadline or kill). `--udp` on a TCP-only target is an error. See [UDP targets](targets-and-rbac.md#udp-targets).
- Sessions on a `require_approval` target carry exactly one connection, since an approval covers one session: `door connect` serves that connection and exits, with or without `--once`.
- `door connect` on a `require_approval` target files a JIT request and, by default, waits up to 300 s (`--wait`) for approval, then picks up the session grant and opens the tunnel. `--no-wait` prints the request id and exits; run `door connect <target> --request <id>` once it is approved.
- `door token create --ttl` must be between 1 and 31536000 seconds. Use `--no-expiry` for a token that never expires.

## Key HTTP Endpoints

| Method | Path | Purpose |
| :--- | :--- | :--- |
| `GET` | `/ui` | Embedded Zero-Trust Web Console |
| `GET` | `/v1/health`, `/metrics` | Gateway health & Prometheus metrics |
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

### Visibility

`/v1/sessions`, `/v1/requests`, `/v1/requests/:id`, `/v1/audit` and `/v1/sessions/:id/recording` return everything to admins. Other callers see only their own sessions, requests and audit rows; reading another subject's recording is `403`. A caller authenticated by a Dial certificate is `dial:<subject>`.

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

### JIT status codes

| Call | Result |
| :--- | :--- |
| `approve` on a `pending` request | `200` with `session_id`. No grant: only the requester can collect it |
| `approve` on anything else | `409`. Unknown request or deleted target: `404`. Requester no longer allowed (role, token revoked or expired): `403`. Request left pending by a door older than 0.3.0: `409`, make it again |
| `GET /v1/requests/:id` by the requester on an `approved` request | `200` with `grant_token`, once; afterwards `"grant_picked_up":true` |
| `GET /v1/requests/:id` with another credential of the same subject, or by a requester no longer allowed on the target | `403`, no grant |
| `deny` on a `pending` request | `200`, status `denied` |
| `deny` on an `approved` request | `200`, status `revoked`; the session is terminated and any live tunnel is cut |
| `deny` on anything else | `409`. Unknown request: `404` |
