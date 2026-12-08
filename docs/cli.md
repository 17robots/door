# CLI & HTTP API Reference

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `DOOR_ADDR` | `http://127.0.0.1:9200` | Door control plane URL |
| `DOOR_TOKEN` | *(none)* | Bearer / `X-Door-Token` authentication token |
| `DOOR_CERT` | *(none)* | Path (or inline JSON) to a Dial Ed25519 `dial-access-cert-v1` |
| `DOOR_VIA_DIAL` | *(none)* | Set to `1` to automatically mint short-lived Ed25519 certs from `DIAL_ADDR` on `door connect` |

## Commands

```text
door server   [--config door.dcf] [--port 9200] [--tunnel-port 9202] [--dial-addr URL] [--dev] [--ui]
door targets  list|add|rm ...
door connect  <target> [--via-dial] [--cert-ttl 300] [--listen-port 19222] [--reason TEXT] [--cert FILE]
door sessions list|kill|recording <id>
door requests list|approve|deny <id>
door token    create|list
door audit    [--verify]
door validate <door.dcf>
door schemas  [install]
```

## Key HTTP Endpoints

| Method | Path | Purpose |
| :--- | :--- | :--- |
| `GET` | `/ui` | Embedded Zero-Trust Web Console |
| `GET` | `/v1/health`, `/metrics` | Gateway health & Prometheus metrics |
| `GET/POST` | `/v1/targets`, `/v1/targets/delete` | Manage zero-trust targets |
| `POST` | `/v1/sessions/authorize` | Authorize single-use tunnel grant (or HTTP 202 JIT request) |
| `GET/POST` | `/v1/sessions`, `/v1/sessions/:id/terminate`, `/v1/sessions/:id/recording` | Inspect sessions, live kill-switch, & transcripts |
| `GET/POST` | `/v1/requests`, `/v1/requests/:id/approve`, `/v1/requests/:id/deny` | JIT break-glass approval queue |
| `GET/POST` | `/v1/tokens` | Manage revocable RBAC tokens |
| `GET` | `/v1/audit`, `/v1/audit/verify` | Tamper-evident SHA-256 audit log & chain verification |
