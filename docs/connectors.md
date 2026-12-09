# Connectors: Zero Inbound Ports

A **connector** is a `door` process that runs inside a private network and dials *out* to the
gateway. Targets that name it with `via` are reached through it, so nothing in the private
network needs an inbound port, a VPN or a bastion: the only traffic that crosses the network
edge is the connector's outbound TLS to the gateway.

```text
  laptop ── door connect ──TLS──▶  gateway (public host)  ◀──TLS── connector ──▶ 10.20.0.21:5432
                                   :9200 API                (dials out,         (private target,
                                   :9202 tunnel             listens on          no inbound port
                                   :9203 connectors          nothing)           from outside)
```

- A target **without** `via` is dialed directly by the gateway, as before.
- A target **with** `via` is only ever reached through a connected connector. If none is
  connected, the session fails; the gateway never falls back to dialing it itself.
- Everything else is unchanged: RBAC, JIT approvals, single-use grants, deadlines, byte
  metering, recordings, the kill switch and the audit chain work the same for `via` targets.

## How it works

1. `door connector run` opens a TLS connection to the gateway's connector port (default
   `9203`) and authenticates with its token. This **control link** stays open; both sides send
   heartbeats, and the connector reconnects with capped, jittered backoff when it drops.
2. When a user opens a tunnel to a `via` target, the gateway picks a connected connector from
   the `via` list (round-robin) and sends it an `OPEN` request with a one-time nonce.
3. The connector checks the target against **its own allowlist**, dials it, and opens a second
   outbound TLS connection to the gateway for the session's data (`DOOR-CONN-DATA <session>
   <nonce>`). The gateway splices it to the user's tunnel. For a UDP target the `OPEN` asks for
   `udp:<host:port>`: the connector checks it against its `udp:` rules, opens a UDP socket
   connected to the target, and carries the datagrams over the data connection as
   length-prefixed frames (2-byte big-endian length, then the payload).
4. If that connector refuses, cannot reach the target, or does not answer within 10 seconds,
   the gateway tries the next connector in the `via` list.

The gateway marks a connector disconnected after three missed heartbeats (default heartbeat:
10 s, `--connector-heartbeat`). Revoking a connector drops its link at once and cuts every live
tunnel it carries.

## Walkthrough

This sets up a gateway on a public host, a connector in a private network, and a firewall where
the private network allows **no inbound connections** and **outbound only to the gateway**.

### 1. The gateway, with TLS

Get a certificate for the gateway's public name (from your CA, an ACME client, or a private CA
such as `dial`'s PKI). Then start the gateway on all interfaces with TLS:

```bash
export DOOR_ADMIN_TOKEN="$(openssl rand -hex 32)"   # keep this secret; it is the bootstrap admin
door server --bind 0.0.0.0 \
  --config /etc/door/door.dcf --state /var/lib/door/door.db \
  --tls-cert /etc/door/tls/fullchain.pem --tls-key /etc/door/tls/privkey.pem
```

```text
door: TLS certificate public-key pin (for --pin / DOOR_PIN): sha256:3f1c…
door gateway listening on https://0.0.0.0:9200 (tunnel=:9202, connectors=:9203, tls=true, ui=true)
```

`--tls-cert` / `--tls-key` (or `DOOR_TLS_CERT` / `DOOR_TLS_KEY`) turn on TLS for **all three**
ports: the API and Web Console, the tunnel port and the connector port. TLS 1.2 is the minimum.
Without them, door serves plain TCP and prints a loud warning whenever it is bound to anything
other than loopback. Serving TLS needs a Linux build of door.

Gateway firewall, inbound:

| Port | From | Purpose |
| :--- | :--- | :--- |
| `9200/tcp` | users, CI | API and Web Console (`https://`) |
| `9202/tcp` | users | Tunnel data plane (`door connect`) |
| `9203/tcp` | the private network's egress addresses | Connector links (`--connector-port`; `0` turns it off) |

### 2. Declare the connector and its targets

```dcf
//@schema $door/config
name = "edge-gateway"

connectors {
  "vpc-a"   { description = "Primary VPC, us-east" }
  "vpc-a-2" { description = "Second connector in the same VPC (failover)" }
}

targets {
  "trackr-db" {
    protocol = "postgres"
    address = "10.20.0.21:5432"      // as seen from inside the private network
    via = ["vpc-a", "vpc-a-2"]
    allowed_roles = ["dba"]
    record_session = true
  }
  "nas-1" {
    protocol = "ssh"
    address = "nas-1.internal:22"    // resolved by the connector, not the gateway
    via = "vpc-a"
    allowed_roles = ["admin"]
  }
}
```

`via` takes one connector name or a list; every name must be declared under `connectors`, and a
`via` target's `address` must be `host:port`. Connectors can also be created over the API
(`door connector create`) and used from `door targets add ... --via vpc-a`.

### 3. Mint a token

```bash
export DOOR_ADDR=https://gw.example.com:9200 DOOR_TOKEN=<admin token>
door connector create vpc-a
```

```json
{"name":"vpc-a","token":"dcn_9b0f…","note":"shown once; give it to the connector via DOOR_CONNECTOR_TOKEN or a 0600 --token-file"}
```

The token is shown **once** and stored only as a SHA-256 hash. A second `create` while the
token is active is refused (`409`); to rotate, `door connector revoke vpc-a` and create again.

### 4. Run the connector inside the private network

On any host in the private network that can reach the targets:

```bash
install -m 0600 /dev/null /etc/door/connector.token
printf '%s' 'dcn_9b0f…' > /etc/door/connector.token

door connector run --gateway gw.example.com:9203 \
  --token-file /etc/door/connector.token \
  --allow 10.20.0.0/24:5432,nas-1.internal:22
```

```text
door connector: allowlist: 10.20.0.0/24:5432,nas-1.internal:22
door connector vpc-a: dialing gateway gw.example.com:9203 (outbound only; this process listens on no port)
door connector[vpc-a]: connected to gateway gw.example.com:9203 (heartbeat 10s)
```

- **Token**: from `DOOR_CONNECTOR_TOKEN` (default), another variable with `--token-env VAR`, or
  `--token-file F`. The file must not be readable or writable by group or others (`0600`).
  There is no `--token` flag, so the token never appears in the process list.
- **Gateway trust**: the gateway certificate is verified against the system roots and the host
  name in `--gateway`. For a private CA pass `--ca ca.pem` (or `DOOR_CA`); to pin the key
  instead, pass `--pin sha256:<hex>` (or `DOOR_PIN`) with the value the gateway printed. Given
  both, both must hold.
- **Plain TCP is refused**: a connector will not talk to a gateway that does not complete a TLS
  handshake, and never sends its token before one does. `--insecure-dev` allows plain TCP for
  local development only.
- **Exit codes**: `0` after a clean stop, `3` when the gateway rejects the token (revoked or
  unknown). Every other failure is retried with backoff (1 s doubling to `--max-backoff`,
  default 30 s, with jitter), so a supervisor should restart on failure but not on `3`.

A systemd unit:

```ini
[Unit]
Description=door connector (vpc-a)
After=network-online.target
Wants=network-online.target

[Service]
User=door-connector
ExecStart=/usr/local/bin/door connector run --gateway gw.example.com:9203 \
  --token-file /etc/door/connector.token --allow 10.20.0.0/24:5432,nas-1.internal:22
Restart=on-failure
RestartPreventExitStatus=3
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
```

The token file must be owned by `door-connector` with mode `0600`.

### 5. The private network's firewall

| Direction | Rule |
| :--- | :--- |
| Inbound from the internet | **deny all** (no port is needed for door) |
| Outbound from the connector host | allow `tcp` to the gateway's connector port (`9203`, or `443` if the gateway runs `--connector-port 443`) and DNS |
| Connector host → targets | allow only the ports in its `--allow` list (`udp` for its `udp:` rules) |

If your egress policy only allows `443`, run the gateway with `--connector-port 443` (binding a
port below 1024 needs root or `CAP_NET_BIND_SERVICE`) and the connector with
`--gateway gw.example.com:443`.

### 6. Connect

Nothing changes for users, apart from trusting the gateway's certificate:

```bash
export DOOR_ADDR=https://gw.example.com:9200 DOOR_TOKEN=<token>
export DOOR_CA=/etc/door/gateway-ca.pem      # or DOOR_PIN=sha256:…; omit for a public CA
door connect trackr-db --listen-port 15432
psql -h 127.0.0.1 -p 15432 -U app trackr
```

The tunnel to the gateway's port `9202` uses the same TLS checks as the API.

## Connector allowlists

`--allow` (or `DOOR_CONNECTOR_ALLOW`) is a comma-separated list of `<address>:<ports>`:

| Entry | Allows |
| :--- | :--- |
| `10.0.0.0/8:22` | port 22 on any address in `10.0.0.0/8` |
| `10.20.0.5:5432` | one address, one port |
| `10.20.0.5:5432-5433` | a port range |
| `192.168.1.0/24:*` | every port in a network |
| `db.internal:5432` | that host name (case-insensitive), at whatever it resolves to |
| `[2001:db8::/32]:22` | port 22 on any IPv6 address in `2001:db8::/32` |
| `[fd00::5]:5432` | one IPv6 address (a `/128`), one port |
| `udp:10.20.0.0/24:514` | **UDP** to port 514 in that network (any entry form above, prefixed `udp:`) |
| `tcp:10.20.0.5:53` | TCP, written explicitly (the same as no prefix) |

- **An empty list refuses everything**, and the connector says so when it starts.
- **Rules are per protocol.** An entry without a prefix (or with `tcp:`) allows TCP only; an
  entry with `udp:` allows UDP only. A TCP rule never lets a UDP session through, nor the
  reverse: a UDP target needs its own `udp:` rule (refusal reason: `not in connector allowlist
  (udp)`).
- Addresses are resolved once on the connector, checked, and the checked address is dialed, so a
  name cannot resolve to an allowed address for the check and another for the connection.
- A host-name rule matches the name the gateway asked for. A CIDR or IP rule matches the
  addresses that name resolves to.
- IPv6 addresses and prefixes go in brackets (`[2001:db8::/32]:22`); an unbracketed IPv6 entry
  is an error, and zone ids (`%eth0`) are not supported. An IPv4 rule never matches an IPv6
  address, nor an IPv6 rule an IPv4 one (`::ffff:10.0.0.1` is matched as IPv6).
- A `via` target can have an IPv6 address: `address = "[2001:db8::5]:22"`. The connector looks
  names up over IPv6 (AAAA) when its allowlist has an IPv6 rule or the name has no IPv4 address;
  a host-name rule dials the name's first IPv4 address, else its first IPv6 one. The gateway
  itself still dials direct (non-`via`) targets over IPv4 only, and connectors reach the gateway
  over IPv4.
- Every open and every refusal is logged on the connector (`open sid=…`, `refused sid=…: …`),
  and the refusal reason is returned to the user (`ERR backend target unreachable: connector
  'vpc-a' not in connector allowlist`).

The allowlist is the connector owner's control: even an admin of the gateway cannot use a
connector to reach anything outside it.

## Clients on a connector host

A process on a connector host (a log shipper, say) that needs a door target runs `door connect`
as an ordinary client, like any other user. Its sessions do **not** ride the connector's own link:
the connector link carries only the gateway's `OPEN` requests and the target data for sessions
the gateway asked that connector to open. A client needs the API (to authorize a session) and the
tunnel port, so the connector host also needs outbound access to the gateway's API port (`9200`)
and tunnel port (`9202`), on top of the connector port.

```bash
# On the connector host: a client token scoped to the target (not the connector token).
export DOOR_ADDR=https://gw.example.com:9200 DOOR_TOKEN=<client token> DOOR_CA=/etc/door/gateway-ca.pem
door connect siem --listen-port 15514    # keeps listening; one session per connection
```

A `via` target reached this way still goes through a connector (it may be this host's own
connector, which then dials the target locally), so the connector's allowlist applies as usual.
Carrying client sessions over the connector link itself would need the API and the tunnel
handshake multiplexed onto the connector port, with the client's own credentials. door does not
do that, so that connector tokens stay limited to serving `OPEN`s and never authorize sessions.

## High availability

List several connectors in `via`. The gateway spreads new sessions across the connected ones and
fails over when one is disconnected, refuses, or does not answer. Live sessions on a connector
that dies are cut; users reconnect and land on another one. `door sessions list` and the Web
Console show which connector carried each session.

## Operating connectors

```bash
door connector list            # status: connected | disconnected | revoked | no token
door connector revoke vpc-a    # drops the link, cuts its tunnels; the process exits with 3
```

`door connector list` (and `GET /v1/connectors`, admin only) reports each connector's
`status`, `last_seen`, `version` and `remote_addr`; the Web Console has a **Connectors** tab with
the same view.

The audit log records `connector_create`, `connector_revoke`, `connector_connect`,
`connector_disconnect` (with the reason), `connector_auth` failures and every `connector_open`
(which connector carried which session, or why none could).

## Limits

- The gateway accepts up to 64 connector links and 256 opens in flight at once.
- An open waits up to 10 seconds for a connector before trying the next one.
- UDP sessions carry datagrams of at most 16384 bytes; the connector drops larger ones in either
  direction. Connectors older than UDP support refuse UDP opens (`malformed target address`).
- `--bind` takes `127.0.0.1` (default) or `0.0.0.0`; all three ports use the same address.
- macOS builds of door cannot serve TLS, and on macOS `--pin` / `DOOR_PIN` is not supported
  (use `--ca`). Run gateways on Linux.
