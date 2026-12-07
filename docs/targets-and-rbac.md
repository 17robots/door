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

## Revocable Role-Scoped Tokens (`drt1`)

Issue least-privilege tokens stored only as SHA-256 hashes in SQLite:

```bash
door token create --subject bob --roles dba --ttl 3600
door token list
```

Requests to targets outside the token's `allowed_roles` are immediately rejected with `HTTP 403` and recorded in the audit log.

## Zero-Token Ed25519 Cert Auth with Dial

When `door server` runs with `--dial-addr http://10.20.0.10:8200`, it automatically fetches Dial's Ed25519 Root CA public key at startup. Users present a short-lived `dial-access-cert-v1` signed by Dial (`--cert alice.cert.json` or `X-Door-Cert` header) without holding any static Door token:

```bash
door connect trackr-db --listen-port 15432 --cert alice.cert.json
```

Door verifies the Ed25519 signature, expiration (`exp`), and target scope (`targets`) before issuing a single-use tunnel grant.
