# Security Policy (`door`)

## Cryptographic & Zero-Trust Architecture

1. **No Standing Network Access**: Private backend services (SSH, PostgreSQL, Redis, HTTP, RDP, internal TCP) never need public ports or static bastions. Every session requires an authenticated identity (Ed25519 `dial-access-cert-v1` or revocable `drt1` token), RBAC target authorization, and a **single-use, time-bounded session grant** (`SHA-256` hashed at rest in SQLite).
2. **Cryptographic Integration with `dial`**: `door` natively verifies short-lived Ed25519 `dial-access-cert-v1` certificates signed by `dial`'s Internal PKI Root CA (`--dial-addr` auto-fetches `/v1/pki/ca`), validating Ed25519 signature, expiration (`exp`), and target scope without ever sharing private keys.
3. **Just-in-Time (JIT) Break-Glass Approvals**: Sensitive targets (`require_approval = true`) block immediate session creation, creating a pending approval request that an authorized reviewer must approve (with time-bounded grant TTL) before the session can be authorized.
4. **Live Kill-Switch & Bounded Transcript Recording**: Active TCP tunnels are tracked in real time so administrators can immediately sever both client and backend sockets (`door sessions kill <id>` or Web UI). Session recording (`record_session = true`) stores printable transcripts for forensic audit.
5. **Tamper-Evident Audit Chain**: Every target change, authorization, deny, JIT approval, session connect/close, and kill-switch event is written to a SHA-256 hash-chained `audit_log` verifiable via `door audit --verify`.
6. **Zero Inbound Ports with Outbound Connectors, TLS on Every Port**: Connectors inside private networks dial out to the gateway over TLS (verified against system roots, a CA file, or an SPKI pin; plain TCP refused) and authenticate with a revocable token stored as a SHA-256 hash. Each session gets its own outbound data connection bound to a one-time nonce, and every connector enforces its own refuse-by-default allowlist. `--tls-cert` / `--tls-key` put the API, tunnel and connector ports behind TLS 1.2+.
7. **Zero-`curl` Pure-Dyn Native Binary**: Compiled directly with Dyn (`--check-memory`, overflow checks, `--race`, `dyn fuzz`), using native `std/net/http` with zero external shell dependencies (`PATH=/nonexistent` safe).

## Reporting a Vulnerability

Please report security issues privately via GitHub Security Advisories on `https://github.com/17robots/door/security/advisories/new`.

## Release Integrity

- Releases from v0.8.1 on carry `SHA256SUMS.txt.minisig`, a minisign (Ed25519)
  signature of `SHA256SUMS.txt` made in CI with the 17robots release key `13081604649E754A`
  (public key `RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix`). `door self-update` refuse such a
  release when its signature is missing, does not verify, names another release, or comes
  from a key they do not trust.
- Each archive and `SHA256SUMS.txt` has a GitHub build provenance attestation (Sigstore),
  made by kit's reusable release workflow:
  `gh attestation verify FILE -R 17robots/door --signer-workflow 17robots/kit/.github/workflows/release.yml`.
- `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` disables the signature check; use it only in an
  emergency and only for a release you have verified another way.
- Report a suspected compromise of the release key like any vulnerability; the key is then
  rotated as kit's README ("Release signing") describes.
