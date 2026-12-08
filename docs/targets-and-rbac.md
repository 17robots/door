# Targets, RBAC & Dial Ed25519 Certificates

Door enforces strict least-privilege access using declarative `.dcf` target manifests and two authentication mechanisms: revocable RBAC tokens and short-lived Ed25519 certificates signed by **Dial**.

## Declarative `door.dcf` Configuration

Install the typed DCF schema once for `dcf lsp` autocomplete & hover docs (`door schemas install`), then pass `--config door.dcf` to `door server`:

```dcf
//@schema $door/config
name = "homelab-gateway"

targets {
  "trackr-db" {
    protocol = "postgres"
    address = "10.20.0.21:5432"
    description = "Trackr PostgreSQL"
    max_session_secs = 1800
    require_approval = true
    record_session = true
    allowed_roles = ["dba", "admin"]
  }
  "nas-1" {
    protocol = "ssh"
    address = "10.20.0.40:22"
    description = "Dedicated Storage NAS"
    max_session_secs = 1800
    require_approval = true
    record_session = true
    allowed_roles = ["admin"]
  }
}

roles {
  admin { subjects = ["root", "matt"] }
  dba   { subjects = ["matt"] }
}
```

- `allowed_roles` defaults to `["admin"]` when omitted, the same as the HTTP API. An explicit empty list (`allowed_roles = []`) denies everyone, including admins.
- Fields must have the documented type and range: `require_approval = "true"` or `max_session_secs = 0` is a config error, not a silent default. `max_session_secs` must be between 1 and 86400.
- Targets declared in `door.dcf` are owned by the config file. On each start, door upserts every declared target and deletes config-owned targets that are no longer declared; both are recorded in the audit log under the subject `config`. Targets created through the API or `door targets add` are never touched by this sync. `GET /v1/targets` reports each target's `source` (`config` or `api`).
- `roles { ... subjects }` binds subjects to roles. It applies to callers that authenticate with a Dial certificate (see below); tokens carry their own roles.

## Revocable Role-Scoped Tokens (`drt1`)

Issue least-privilege tokens stored only as SHA-256 hashes in SQLite:

```bash
door token create --subject bob --roles dba --ttl 3600
door token list
door token revoke <token_id>
```

`--ttl` must be between 1 second and 1 year (31536000). A token that never expires has to be asked for explicitly with `--no-expiry` (`"no_expiry": true` in the API). Revoked tokens stop authenticating immediately, and pending JIT requests filed with them can no longer be approved.

The admin token given with `--admin-token` (or `DOOR_ADMIN_TOKEN`) is stored as token id `admin`. Revoking it survives restarts: starting `door server` again with the same value fails with `the configured admin token was revoked; set a new --admin-token / DOOR_ADMIN_TOKEN`. A different value rotates it and replaces the old one.

The `--dev` admin token `door-dev-admin` exists only for local development. Without `--dev`, `door server` refuses `--admin-token door-dev-admin` and revokes that token if an earlier `--dev` run left it in the state DB.

Requests to targets outside the token's `allowed_roles` are immediately rejected with `HTTP 403` and recorded in the audit log.

## Zero-Token Ed25519 Cert Auth with Dial

When `door server` runs with `--dial-addr http://10.20.0.10:8200`, it automatically fetches Dial's Ed25519 Root CA public key at startup. Users present a short-lived `dial-access-cert-v1` signed by Dial (`--cert alice.cert.json` or `X-Door-Cert` header) without holding any static Door token:

```bash
door connect trackr-db --listen-port 15432 --cert alice.cert.json
```

Door verifies the Ed25519 signature, expiration (`exp`), and target scope (`targets`) before issuing a single-use tunnel grant. The certificate's subject must **also** be bound, through `roles { <role> { subjects = [...] } }` in `door.dcf`, to a role in the target's `allowed_roles`. Certificate-authenticated callers are never treated as admins for the admin-only API routes. They are identified as `dial:<subject>` in sessions, requests, audit rows and recordings, so a certificate for `root` cannot see the rows of a token whose subject is `root`; the `roles` block still lists the bare certificate subject. Token subjects may not start with `dial:`.
