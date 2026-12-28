# door

**DCF-native Zero-Trust Identity-Aware Access Gateway** — a single-binary pure-Dyn replacement for HashiCorp Boundary & Teleport.

Part of the [`17robots`](https://github.com/17robots) pure-Dyn infrastructure platform:
- [`dcf`](https://github.com/17robots/dcf) — Configuration language (HCL replacement)
- [`dam`](https://github.com/17robots/dam) — Infrastructure as Code (Terraform / OpenTofu replacement)
- [`draw`](https://github.com/17robots/draw) — Machine & container image builder (Packer / Dockerfile replacement)
- [`desk`](https://github.com/17robots/desk) — Container & service orchestrator (Nomad / Kubernetes replacement)
- [`dial`](https://github.com/17robots/dial) — Secrets Manager, Transit KMS, Internal PKI CA & Personal Password/2FA Vault (Vault + Doppler + SOPS + Vaultwarden replacement)
- **`door`** — Zero-Trust Access Gateway for SSH, PostgreSQL, Redis, HTTP & raw TCP (Boundary / Teleport replacement)
- [`deck`](https://github.com/17robots/deck) — Recipe runner & approval-gated pipeline server (Just / Spacelift replacement)

See [`starter-stack`](https://github.com/17robots/starter-stack) for a 7-stage progressive walkthrough.

![Door Web Console](https://17robots.github.io/screenshots/door.png)

## Bare-Minimum Quickstart

```bash
door server --dev
```

Open `http://127.0.0.1:9200/ui` and sign in with `door-dev-admin`, or log in from the CLI:

```bash
door login --server http://127.0.0.1:9200 --token door-dev-admin
door whoami
door doctor
```

If `./door.dcf` exists in the current directory, `door server` loads it automatically. Toggle **Simple | Full** in the sidebar to switch between the everyday Targets & Live Sessions view and the full control plane (JIT approvals, outbound connectors, tokens, and audit chain).

## Features

- **Declarative targets & RBAC**: SSH, PostgreSQL, Redis, HTTP, TCP and UDP targets in `door.dcf`, with role scoping, session TTLs, recording and JIT requirements. See [Targets, RBAC & Dial certs](docs/targets-and-rbac.md).
- **Zero-friction CLI ergonomics**: saved contexts (`door login`, `door logout`, `door context`, `door whoami`, `door doctor`), direct `door ssh` with `HostKeyAlias` pinning, `door ssh-config --install` + `door proxy` for native OpenSSH, `door exec <target> -- <cmd...>` with automatic `PGHOST`/`PGPORT`/`REDISCLI_*` injection, ephemeral port forwarding (`door connect --listen-port 0`), `door open <http-target>`, and nested/dynamic shell completions (`door completions`).
- **Browser Web App Launcher (`/app/<target>/`)**: run `door open <target>` or click **Open App** on any `http` target in `/ui` to browse private web apps directly through the gateway — backed by an `HttpOnly` `door_app_session` cookie bound to token revocation, enforcing RBAC, JIT approvals, redirect rewriting, audit logging, and strict `protocol == "http"` isolation.
- **Two kinds of identity**: revocable role-scoped `drt1` tokens, and short-lived Ed25519 access certificates from [`dial`](https://github.com/17robots/dial) (`door connect --via-dial` mints one per connection).
- **Just-in-time break-glass**: `require_approval` targets need a reviewer's `door requests approve`; only the requester can collect the single-use grant. See [JIT, recordings & kill-switch](docs/jit-and-auditing.md).
- **Audited tunnels**: single-use session grants, byte metering, transcript recording, deadlines enforced on live tunnels, and a live kill switch (`door sessions kill`).
- **Tamper-evident audit chain**: SHA-256 hash-chained rows, verified by `door audit --verify` against a stored head checkpoint (optionally mirrored to a file).
- **Outbound connectors, zero inbound ports**: `door connector run` dials *out* from a private network; `via` targets are reached only through it, with per-connector allowlists, failover and revocation. A connector can also carry its own host's client sessions over that link. See [Connectors](docs/connectors.md).
- **TLS everywhere**: `--tls-cert` / `--tls-key` serve the API, tunnel and connector ports over TLS; clients verify against system roots, `--ca` or a `--pin`.
- **Embedded Web Console** at `/ui`: `Simple | Full` portal mode, live **17robots Suite Switcher** (`DIAL_UI_URL` / `DESK_UI_URL` / `DECK_UI_URL`), targets, Browser Web App Launcher, live sessions and kill switch, transcripts, the JIT approval queue, connectors, tokens and audit verification.

## Install

```bash
# Homebrew (macOS Apple Silicon & Linux)
brew tap 17robots/tap && brew install door

# Or mise (pinned & SLSA-attested)
mise use -g github:17robots/door@latest

# Or verified one-shot installer (no brew or mise required)
curl -fsSL https://17robots.github.io/install.sh | sh -s -- door

door self-update            # later: the newest release, signature and SHA-256 verified
```

Then follow [Getting started](docs/getting-started.md). Every command, environment variable and HTTP endpoint is in the [CLI & API reference](docs/cli.md); the security model is in [SECURITY.md](SECURITY.md).

## Build & Verify

```bash
deck run verify    # vet, unit tests, release build, scripts/smoke.sh
```

## Verifying a release

Releases from v0.8.1 on publish, beside the archives, `SHA256SUMS.txt`, its Ed25519
signature `SHA256SUMS.txt.minisig`, and GitHub build provenance attestations for every
archive and `SHA256SUMS.txt`.

- `door self-update` checks the signature against the 17robots release keys built into the
  binary before it trusts `SHA256SUMS.txt`, and refuses a release from v0.8.1 on whose
  signature is missing, does not verify, names another release or comes from an unknown key.
  mise (`github:17robots/door`) checks the attestations on install.
- By hand, next to the downloaded archive, `SHA256SUMS.txt` and `SHA256SUMS.txt.minisig`:

  ```sh
  minisign -Vm SHA256SUMS.txt -P RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix
  sha256sum -c --ignore-missing SHA256SUMS.txt
  gh attestation verify door-VERSION-linux-x86_64.tar.gz -R 17robots/door \
    --signer-workflow 17robots/kit/.github/workflows/release.yml
  ```

The release key is `13081604649E754A`; [kit](https://github.com/17robots/kit#release-signing) holds
the trusted keys and describes the format and key rotation. In an emergency (say, a release
signed by a key this binary does not know yet) `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` skips the
signature check; the archive is still checked against `SHA256SUMS.txt`.
