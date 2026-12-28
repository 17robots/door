# Getting Started with Door

**Door** is a single-binary pure-Dyn Zero-Trust Identity-Aware Access Gateway replacing HashiCorp Boundary, Teleport, and static SSH bastions. It proxies SSH, PostgreSQL, Redis, HTTP, and arbitrary TCP/UDP services behind short-lived single-use session grants, Ed25519 Dial access certificates, JIT break-glass approvals, live kill-switches, and SHA-256 tamper-evident audit logs.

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

Create a starter `door.dcf` (optional — `door server` automatically loads `./door.dcf` when present) and start a local dev gateway with the embedded Web Console enabled:

```bash
door init
door server --dev
# Optional: --dial-addr http://127.0.0.1:8200
```

- **Control Plane & Web Console**: `http://127.0.0.1:9200/ui` (`Simple | Full` portal mode in the sidebar; set `DIAL_UI_URL`, `DESK_UI_URL`, or `DECK_UI_URL` to enable the live 17robots Suite Switcher)
- **Audited Tunnel Data Plane**: `127.0.0.1:9202`
- **Connector links**: `127.0.0.1:9203` (`--connector-port 0` turns it off; see [Connectors](connectors.md))
- **Dev Admin Token**: `door-dev-admin` (dev only: refused without `--dev`, and revoked the first time the same state DB is started without `--dev`)

Log in once to save an active context in `~/.door/config.dcf` (mode `0600`), verify your setup, and register a private target:

```bash
door login --server http://127.0.0.1:9200 --token door-dev-admin
door whoami
door doctor

door targets add prod-db 10.20.0.21:5432 --protocol postgres --roles dba,admin
door targets add prod-box 10.20.0.40:22 --protocol ssh --roles ops,admin
```

Manage multiple gateways with `door context list`, `door context use <name>`, and `door logout`.

## Connect to SSH, Databases, and TCP/UDP Services

- **Direct SSH (no `known_hosts` noise)**:
  ```bash
  door ssh ops@prod-box
  ```
- **Native `ssh` / `scp` / `rsync` integration (`~/.ssh/config`)**:
  ```bash
  door ssh-config --install
  ssh ops@prod-box
  ```
  `door ssh-config --install` writes `~/.ssh/config.d/door.conf` using `ProxyCommand door proxy <target>` and `HostKeyAlias <target>`, and idempotently adds `Include config.d/door.conf` at the top of `~/.ssh/config`.
- **One-shot command execution with ephemeral tunnel (`door exec`)**:
  ```bash
  door exec prod-db -- psql -U app -c "SELECT now()"
  ```
  `door exec` binds an ephemeral loopback port, exports `DOOR_LOCAL_HOST`, `DOOR_LOCAL_PORT`, `DOOR_TARGET`, and protocol-specific variables (`PGHOST`/`PGPORT` for Postgres, `REDISCLI_HOST`/`REDISCLI_PORT` for Redis, `MYSQL_HOST`/`MYSQL_TCP_PORT` for MySQL), runs your command, tears down the tunnel on exit, and propagates the exit code.
- **Persistent local port forwarding (`door connect`)**:
  ```bash
  door connect prod-db --listen-port 0     # binds a free ephemeral port and prints psql hint
  door connect prod-db --listen-port 15432 # fixed local port
  ```
  If `--listen-port` is omitted and default port `19222` is already in use, `door connect` automatically falls back to a free ephemeral port.

## Browser Web App Launcher (`/app/<target>/`)

Register any internal web dashboard with `--protocol http` and open it directly in your browser without running `door connect`:

```bash
door targets add grafana 10.20.0.30:3000 --protocol http --roles sre,admin
door open grafana
```

Or in `http://127.0.0.1:9200/ui`, click **Open App** on `grafana`. Door exchanges your bearer token for a scoped `HttpOnly` `door_app_session` cookie (`Path=/app`, `SameSite=Lax`, `Secure` under TLS) and reverse-proxies `/app/grafana/` to the private backend (directly or through a `via` connector) while enforcing RBAC, JIT approvals, token revocation, relative `Location` redirect rewriting, and full audit logging. Non-`http` targets (`ssh`, `postgres`, `tcp`, `udp`) are refused.

## 1-Command Zero-Static-Token Access (`--via-dial`)

When `door server` trusts your **Dial** Root CA (`--dial-addr http://10.20.0.10:8200`), operators don't need a static `DOOR_TOKEN` or manual cert files at all:

```bash
# Automatically mints a 5-minute target-scoped Ed25519 cert from Dial and opens the tunnel:
door connect prod-db --via-dial --listen-port 15432
door ssh prod-box --via-dial

# Or enable by default in your shell:
export DOOR_VIA_DIAL=1
door exec prod-db -- psql -U app -c "SELECT 1"
```

The certificate's subject still needs a role binding in `door.dcf` (see [Dial certificates](targets-and-rbac.md#zero-token-ed25519-cert-auth-with-dial)). `--via-dial` reads Dial's address from `DIAL_ADDR` (or `--dial-addr`) and its token from `DIAL_TOKEN` (or `--dial-token`).
