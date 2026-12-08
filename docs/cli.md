# CLI & HTTP API Reference

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `DOOR_ADDR` | `http://127.0.0.1:9200` | Door control plane URL |
| `DOOR_TOKEN` | *(none)* | Bearer / `X-Door-Token` authentication token |
| `DOOR_CERT` | *(none)* | Path (or inline JSON) to a Dial Ed25519 `dial-access-cert-v1` |
| `DOOR_ADMIN_TOKEN` | *(none)* | `door server` admin token when `--admin-token` is not given; keeps it out of the process arguments |
| `DOOR_VIA_DIAL` | *(none)* | Set to `1` to automatically mint short-lived Ed25519 certs from `DIAL_ADDR` on `door connect` |

## Commands

```text
door server   [--config door.dcf] [--admin-token TOK] [--port 9200] [--tunnel-port 9202] [--dial-addr URL] [--audit-anchor FILE] [--dev] [--ui]
door targets  list|add|rm ...
door connect  <target> [--via-dial] [--cert-ttl 300] [--listen-port 19222] [--reason TEXT] [--cert FILE] [--wait 300|--no-wait] [--request ID]
door sessions list|kill|recording <id>
door requests list|show|approve|deny <id>
door token    create [--subject S] [--roles R] [--ttl SECS|--no-expiry] | list | revoke <id>
door audit    [--verify] | reanchor --confirm <head_hash>
door validate <door.dcf>
door schemas  [install]
```

`door tokens ...` is accepted as an alias for `door token ...`.

- `door server --audit-anchor FILE` mirrors the audit checkpoint into `FILE` (see [JIT & auditing](jit-and-auditing.md#tamper-evident-sha-256-audit-chain)).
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
| `POST /v1/targets` `allowed_roles` | comma-separated string or array of strings (default `"admin"`) |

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
