# Getting Started with Door

**Door** is a single-binary pure-Dyn Zero-Trust Identity-Aware Access Gateway replacing HashiCorp Boundary, Teleport, and static SSH bastions. It proxies SSH, PostgreSQL, Redis, HTTP, and arbitrary TCP services behind short-lived single-use session grants, Ed25519 Dial access certificates, JIT break-glass approvals, live kill-switches, and SHA-256 tamper-evident audit logs.

## Install

Install the prebuilt native binary via `mise`:

```bash
mise use -g github:17robots/door@latest
door version
```

Prebuilt releases cover Linux x86_64, Linux arm64 and macOS on Apple Silicon. On Linux it needs glibc 2.34+ (Debian 12, Ubuntu 22.04, Raspberry Pi OS bookworm or newer), `libsqlite3`, and the OpenSSL 3 runtime (`libssl`, `libcrypto`; for example `libssl3t64` on Ubuntu 24.04). macOS builds verify TLS with door's built-in TLS 1.3 client and cannot serve TLS (see [Connectors: limits](connectors.md#limits)). Upgrade later with `door self-update`.

Or build from source with `dyn`:

```bash
git clone https://github.com/17robots/door
cd door
deck run release
```

## Quick Start

Start a local dev gateway with the embedded Web Console enabled (optionally pointing at **Dial** to auto-trust its Ed25519 Root CA):

```bash
door server --dev --ui
# Optional: --dial-addr http://127.0.0.1:8200
```

- **Control Plane & Web Console**: `http://127.0.0.1:9200/ui` (`Simple | Full` portal mode in the sidebar; set `DIAL_UI_URL`, `DESK_UI_URL`, or `DECK_UI_URL` to enable the live 17robots Suite Switcher)
- **Audited Tunnel Data Plane**: `127.0.0.1:9202`
- **Connector links**: `127.0.0.1:9203` (`--connector-port 0` turns it off; see [Connectors](connectors.md))
- **Dev Admin Token**: `door-dev-admin` (dev only: refused without `--dev`, and revoked the first time the same state DB is started without `--dev`)

Register a private target and connect through an audited zero-trust local tunnel:

```bash
export DOOR_ADDR=http://127.0.0.1:9200
export DOOR_TOKEN=door-dev-admin

door targets add prod-db 10.20.0.21:5432 --protocol postgres --roles dba,admin
door connect prod-db --listen-port 15432
```

## Browser Web App Launcher (`/app/<target>/`)

Register any internal web dashboard with `--protocol http` and open it directly in your browser without running `door connect`:

```bash
door targets add grafana 10.20.0.30:3000 --protocol http --roles sre,admin
```

In `http://127.0.0.1:9200/ui`, click **Open App** on `grafana`. Door exchanges your bearer token for a scoped `HttpOnly` `door_app_session` cookie (`Path=/app`, `SameSite=Lax`, `Secure` under TLS) and reverse-proxies `/app/grafana/` to the private backend (directly or through a `via` connector) while enforcing RBAC, JIT approvals, token revocation, relative `Location` redirect rewriting, and full audit logging. Non-`http` targets (`ssh`, `postgres`, `tcp`, `udp`) are refused.

## 1-Command Zero-Static-Token Access (`--via-dial`)

When `door server` trusts your **Dial** Root CA (`--dial-addr http://10.20.0.10:8200`), operators don't need a static `DOOR_TOKEN` or manual cert files at all:

```bash
# Automatically mints a 5-minute target-scoped Ed25519 cert from Dial and opens the tunnel:
door connect prod-db --via-dial --listen-port 15432

# Or enable by default in your shell:
export DOOR_VIA_DIAL=1
door connect prod-db
```

The certificate's subject still needs a role binding in `door.dcf` (see [Dial certificates](targets-and-rbac.md#zero-token-ed25519-cert-auth-with-dial)). `--via-dial` reads Dial's address from `DIAL_ADDR` (or `--dial-addr`) and its token from `DIAL_TOKEN` (or `--dial-token`).

Then connect your regular client (`psql -h 127.0.0.1 -p 15432`, `ssh -p 2222 user@127.0.0.1`, `redis-cli`, etc.) — the backend service never needs to be exposed on your house or public network.
