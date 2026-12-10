# door

**DCF-native Zero-Trust Identity-Aware Access Gateway** — a single-binary pure-Dyn replacement for HashiCorp Boundary & Teleport.

Part of the [`17robots`](https://github.com/17robots) pure-Dyn infrastructure platform:
- [`dcf`](https://github.com/17robots/dcf) — Configuration language (HCL replacement)
- [`dam`](https://github.com/17robots/dam) — Infrastructure as Code (Terraform / OpenTofu replacement)
- [`draw`](https://github.com/17robots/draw) — Machine & container image builder (Packer / Dockerfile replacement)
- [`desk`](https://github.com/17robots/desk) — Container & service orchestrator (Nomad / Kubernetes replacement)
- [`dial`](https://github.com/17robots/dial) — Secrets Manager, Transit KMS, Internal PKI CA & Personal Password/2FA Vault (Vault + Doppler + SOPS + Vaultwarden replacement)
- **`door`** — Zero-Trust Access Gateway for SSH, PostgreSQL, Redis, HTTP & raw TCP (Boundary / Teleport replacement)

## Features

- **Declarative targets & RBAC**: SSH, PostgreSQL, Redis, HTTP, TCP and UDP targets in `door.dcf`, with role scoping, session TTLs, recording and JIT requirements. See [Targets, RBAC & Dial certs](docs/targets-and-rbac.md).
- **Two kinds of identity**: revocable role-scoped `drt1` tokens, and short-lived Ed25519 access certificates from [`dial`](https://github.com/17robots/dial) (`door connect --via-dial` mints one per connection).
- **Just-in-time break-glass**: `require_approval` targets need a reviewer's `door requests approve`; only the requester can collect the single-use grant. See [JIT, recordings & kill-switch](docs/jit-and-auditing.md).
- **Audited tunnels**: single-use session grants, byte metering, transcript recording, deadlines enforced on live tunnels, and a live kill switch (`door sessions kill`).
- **Tamper-evident audit chain**: SHA-256 hash-chained rows, verified by `door audit --verify` against a stored head checkpoint (optionally mirrored to a file).
- **Outbound connectors, zero inbound ports**: `door connector run` dials *out* from a private network; `via` targets are reached only through it, with per-connector allowlists, failover and revocation. A connector can also carry its own host's client sessions over that link. See [Connectors](docs/connectors.md).
- **TLS everywhere**: `--tls-cert` / `--tls-key` serve the API, tunnel and connector ports over TLS; clients verify against system roots, `--ca` or a `--pin`.
- **Embedded Web Console** at `/ui`: targets, live sessions and kill switch, transcripts, the JIT approval queue, connectors, tokens and audit verification.

## Install

```bash
mise use -g github:17robots/door@latest
door self-update            # later: the newest release, SHA-256 verified
```

Then follow [Getting started](docs/getting-started.md). Every command, environment variable and HTTP endpoint is in the [CLI & API reference](docs/cli.md); the security model is in [SECURITY.md](SECURITY.md).

## Build & Verify

```bash
just verify    # vet, unit tests, release build, scripts/smoke.sh
```
