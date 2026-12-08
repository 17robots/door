# door

**DCF-native Zero-Trust Identity-Aware Access Gateway** — a single-binary pure-Dyn replacement for HashiCorp Boundary & Teleport.

Part of the [`17robots`](https://github.com/17robots) pure-Dyn infrastructure platform:
- [`dcf`](https://github.com/17robots/dcf) — Configuration language (HCL replacement)
- [`draw`](https://github.com/17robots/draw) — Infrastructure as Code (Terraform replacement)
- [`dam`](https://github.com/17robots/dam) — Machine & container image builder (Packer replacement)
- [`desk`](https://github.com/17robots/desk) — Container & service orchestrator (Nomad / Kubernetes replacement)
- [`dial`](https://github.com/17robots/dial) — Secrets Manager, Transit KMS, Internal PKI CA & Personal Password/2FA Vault (Vault + Doppler + SOPS + Vaultwarden replacement)
- **`door`** — Zero-Trust Access Gateway for SSH, PostgreSQL, Redis, HTTP & raw TCP (Boundary / Teleport replacement)

## Features

- **Declarative `door.dcf` Targets & RBAC**: Define private targets (`ssh`, `postgres`, `http`, `tcp`), max session TTLs, allowed roles, session recording, and JIT break-glass requirements in `.dcf`.
- **Native `dial` Ed25519 Certificate Auth**: Pass `--dial-addr http://127.0.0.1:8200` and `door` automatically fetches `dial`'s Ed25519 Root CA public key and verifies short-lived `dial-access-cert-v1` access certificates (`X-Door-Cert`) with strict target scope and expiry enforcement. Certificate subjects get their roles from the `roles { ... subjects }` block in `door.dcf`.
- **Revocable Tokens & RBAC**: Issue role-scoped, time-limited `drt1` tokens (`admin`, `dba`, `sre`, `viewer`, etc.) stored as SHA-256 hashes in SQLite, and revoke them with `door token revoke <id>`.
- **Just-in-Time (JIT) Break-Glass Workflow**: Targets marked `require_approval = true` enforce peer review: `door connect` files a request and waits, a reviewer runs `door requests approve <id>`, and the requester's `door connect` collects the single-use grant and opens the tunnel.
- **Audited Full-Duplex TCP Tunnel Proxy**: Single-use session grants (`DOOR-V1 <sid> <grant>`), byte metering, bounded transcript recording, replay rejection, `max_session_secs` deadlines enforced on live tunnels, and instant live kill-switch (`door sessions kill <id>`).
- **Tamper-Evident SHA-256 Audit Chain**: Every access decision and tunnel lifecycle event is hash-chained and verified via `door audit --verify`, which also checks the chain against a stored head checkpoint (optionally mirrored to a file with `--audit-anchor`) so deleting the newest rows is detected.
- **Embedded Web Console**: Zero-dependency dark-mode UI at `http://127.0.0.1:9200/` for targets, live sessions + kill-switch, transcripts, JIT approval queue, tokens, and audit chain verification.

## Quickstart

```bash
# Install via mise
mise use -g github:17robots/door@latest

# Upgrade later to the newest release (SHA-256 verified; mise installs use `mise upgrade`)
door self-update            # or: door self-update --check, door self-update 1.2.3

# Start a local dev gateway (auto-trusts dial PKI CA if --dial-addr is provided).
# The dev admin token `door-dev-admin` only works with --dev and is revoked when the
# same state DB is later started without --dev.
door server --dev --dial-addr http://127.0.0.1:8200
# API + Web Console: http://127.0.0.1:9200/ui
# Tunnel Data Plane: 127.0.0.1:9202

# Register a private target
export DOOR_ADDR=http://127.0.0.1:9200
export DOOR_TOKEN=door-dev-admin
door targets add prod-db 10.0.1.20:5432 --protocol postgres --roles dba,sre --require-approval

# Or declare targets in door.dcf
door server --config door.dcf --state door.db --dial-addr http://127.0.0.1:8200

# Connect through an audited zero-trust local tunnel (token OR dial Ed25519 access cert)
door connect prod-db --listen-port 15432 --cert alice-access.cert
# Now connect your psql / ssh / redis-cli client to 127.0.0.1:15432!

# Approve a JIT break-glass request, kill an active session, or verify audit chain
door requests approve <request_id>
door sessions kill <session_id>
door audit --verify
```

## Example `door.dcf`

```dcf
name = "homelab-gateway"

targets {
  "prod-db" {
    protocol = "postgres"
    address = "10.0.1.20:5432"
    description = "Primary Homelab PostgreSQL"
    max_session_secs = 1800
    require_approval = true
    record_session = true
    allowed_roles = ["dba", "sre"]
  }
  "bastion-ssh" {
    protocol = "ssh"
    address = "192.168.1.50:22"
    description = "Proxmox Host SSH"
    max_session_secs = 3600
    record_session = true
    allowed_roles = ["admin", "sre"]
  }
}

roles {
  dba { subjects = ["alice", "bob"] }
}
```

## Upgrading to this release

These changes close security gaps and may affect existing setups:

- **Targets without `allowed_roles` in `door.dcf` are now admin-only** (previously open to every role), and `allowed_roles = []` denies everyone.
- **Targets removed from `door.dcf` are deleted on the next start.** Existing targets are treated as API-created after the upgrade until a `door.dcf` declares them again, so nothing is deleted on the first start.
- **Dial certificate callers need a role binding.** Their subject must appear under `roles { <role> { subjects = [...] } }` with a role the target allows; target scope in the certificate is no longer enough.
- **The `--dev` admin token is revoked** on the first non-dev start, and `--admin-token door-dev-admin` is refused without `--dev`.
- **`POST /v1/requests/:id/approve` no longer returns a `grant_token`.** The requester collects it once from `GET /v1/requests/:id` (`door connect` does this). Approving a non-pending request is `409`, unknown ids are `404` for approve and deny, and denying an approved request revokes its session.
- **Non-admins only see their own sessions, requests, audit rows and recordings.**
- **Stricter API input:** wrong JSON field types are a `400`. Token `ttl_secs` must be 1 to 31536000 (send `"no_expiry": true` for a non-expiring token), and `max_session_secs` must be 1 to 86400 in both the API and `door.dcf`. `door.dcf` fields with the wrong type fail validation instead of falling back to defaults.
- **Live tunnels are cut at their session deadline**, and recorded with status `expired`.
- **Audit log:** new rows use hash scheme v2. Existing rows keep verifying, and `door audit --verify` now also reports `last_id`, `count`, `head_hash` and `checkpoint`.
- **Dial certificate callers now appear as `dial:<subject>`** in sessions, requests, audit rows, recordings and `/v1/whoami`, so a certificate subject can no longer match a token subject (such as the bootstrap admin's `root`) and see its rows. The `roles { ... subjects }` block still lists the bare certificate subject. Requests made with a certificate are renamed on upgrade; older sessions and audit rows keep the bare subject and stay visible to admins. Token subjects may not start with `dial:`.
- **A JIT grant can only be collected by the credential that made the request**: the same token (still unrevoked and unexpired) or a Dial certificate for the same subject, and only while it is still allowed on the target. Anything else is `403`.
- **JIT requests left pending by a door older than 0.3.0 must be made again.** They carry no requester credential, so approving them is `409` ("this request predates door 0.3.0 and must be made again").
- **A revoked admin token stays revoked across restarts.** Restarting with the same `--admin-token` / `DOOR_ADMIN_TOKEN` value exits with an error; set a new value to rotate it.
- **`door audit --verify` fails when a checkpoint is stale**: when the `meta` checkpoint or the `--audit-anchor` file is behind the log head (for example after a failed anchor write, which is now logged as a warning). Run `door audit reanchor` after investigating. The anchor file is replaced atomically (temporary file, fsync, rename), so door needs write access to its directory; an empty pre-created anchor file is initialised on start.

## Build & Verify

```bash
just verify
```
