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
- **Native `dial` Ed25519 Certificate Auth**: Pass `--dial-addr http://127.0.0.1:8200` and `door` automatically fetches `dial`'s Ed25519 Root CA public key and verifies short-lived `dial-access-cert-v1` access certificates (`X-Door-Cert`) with strict target scope and expiry enforcement.
- **Revocable Tokens & RBAC**: Issue role-scoped `drt1` tokens (`admin`, `dba`, `sre`, `viewer`, etc.) stored as SHA-256 hashes in SQLite.
- **Just-in-Time (JIT) Break-Glass Workflow**: Targets marked `require_approval = true` enforce peer review (`door request` -> `door approve` -> authorized session).
- **Audited Full-Duplex TCP Tunnel Proxy**: Single-use session grants (`DOOR-V1 <sid> <grant>`), byte metering, bounded transcript recording, replay rejection, and instant live kill-switch (`door sessions kill <id>`).
- **Tamper-Evident SHA-256 Audit Chain**: Every access decision and tunnel lifecycle event is hash-chained and verified via `door audit verify`.
- **Embedded Web Console**: Zero-dependency dark-mode UI at `http://127.0.0.1:9200/` for targets, live sessions + kill-switch, transcripts, JIT approval queue, tokens, and audit chain verification.

## Quickstart

```bash
# Install via mise
mise use -g github:17robots/door@latest

# Upgrade later to the newest release (SHA-256 verified; mise installs use `mise upgrade`)
door self-update            # or: door self-update --check, door self-update 1.2.3

# Start a local dev gateway (auto-trusts dial PKI CA if --dial-addr is provided)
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

## Build & Verify

```bash
just verify
```
