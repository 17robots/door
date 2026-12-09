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

## Client tunnels: clients on a connector host

A process on a connector host (a log shipper, say) can reach a door target **through the
connector's own link**, so the host needs nothing but the connector port. The connector listens
on loopback ports declared with `--client-tunnels`, and carries every local connection (for UDP,
every local peer) to its target as a door session that it opens over its link:

```text
  log shipper ──▶ 127.0.0.1:1514 ─ connector ──TLS (connector port only)──▶ gateway ──▶ wazuh
  (cloud VM)      (client tunnel)   (dials out)                              (relays to the target,
                                                                              direct or via any connector)
```

```bash
door connector run --gateway gw.example.com:9203 --token-file /etc/door/connector.token \
  --allow 10.40.0.0/24:22 \
  --client-tunnels 'wazuh=127.0.0.1:1514,udp:wazuh=127.0.0.1:1514'
```

```text
door connector: client tunnel wazuh -> tcp:127.0.0.1:1514 (sessions ride the gateway link)
door connector: client tunnel wazuh -> udp:127.0.0.1:1514 (sessions ride the gateway link)
door connector[cloud-1]: connected to gateway gw.example.com:9203 (heartbeat 10s)
door connector[cloud-1]: client tunnel wazuh: open (tcp)
```

Each entry is `[udp:]<target>=<address>:<port>` (`--client-tunnels`, or
`DOOR_CONNECTOR_CLIENT_TUNNELS`; up to 16). The listen address must be loopback (`127.0.0.0/8` or
`localhost`), so a connector never offers door sessions to its network. Point the local process
at that port as if it were the target; nothing on the host needs a door token, `DOOR_ADDR` or the
gateway's API and tunnel ports.

### Granting a connector access

A connector reaches **nothing** until it is given a role, and then only the targets whose
`allowed_roles` name that role. Its sessions are authorized, audited and listed under the
identity `connector:<name>`:

```dcf
connectors {
  "cloud-1" {
    description = "cloudlab VM"
    roles = ["siem-shipper"]
    max_client_sessions = 8          // default 16, at most 128
  }
}

targets {
  wazuh {
    protocol = "tcp+udp"
    address = "10.0.0.5:1514"        // gateway-side, or behind another connector with `via`
    allowed_roles = ["siem-shipper", "admin"]
  }
}
```

or over the API: `door connector create cloud-1 --roles siem-shipper`, and later
`door connector roles cloud-1 siem-shipper,metrics` (no roles: remove them all). A connector's
roles never include `admin` or `*`, and the connector token still cannot call the API. For a
connector declared in `door.dcf`, the file sets its roles and limit again at every start.

- The target can be anywhere the gateway can reach it: dialed directly by the gateway, or
  through any connector in its `via` list (including another connector, or this one).
- Sessions are ordinary door sessions: single-use grants, `max_session_secs` deadlines, byte
  metering, recordings, the kill switch (`door sessions kill`) and the audit chain
  (`session_authorize`, `session_connect` with `origin=connector-link`, `session_close`).
  A refusal is audited as `session_authorize` / `denied` with the reason.
- Targets with `require_approval` are refused: a connector cannot wait for JIT approval.
- **Revoking** the connector (`door connector revoke`) cuts its client sessions with its link.
  **Changing its roles** (`door connector roles`), or a target's `allowed_roles`, cuts at once
  every client session the new policy no longer allows (status `terminated`, audited).
- A refused local connection is closed; the reason is in the connector's log
  (`client tunnel wazuh: refused: access denied to target 'wazuh': connector 'cloud-1' holds no
  roles`). While the link is down, new local connections are refused at once; sessions already
  open keep running on their own connections.
- UDP client tunnels give each local peer (source address and port) its own session, closed
  after 60 seconds without a datagram either way, like `door connect`.

**How it works.** The connector sends `CLIENT <id> <target> <tcp|udp>` on its control link; the
gateway checks the connector's roles and limit, issues a session, and answers with its id and a
single-use grant (valid for 10 seconds). The connector then opens a new outbound TLS connection
to the same connector port, `DOOR-CONN-CLIENT <session> <grant> <transport>`, and the gateway
serves it exactly like a tunnel-port connection. Grants issued this way are refused on the
tunnel port, and only attach while the connector's link is up. Because every session has its
own connection, a slow or busy client session never holds up the control link, the heartbeats
or the sessions the connector serves for others.

Firewall for a connector host with client tunnels: still **only** outbound `tcp` to the
gateway's connector port.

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

```bash
door connector roles vpc-a siem-shipper   # roles for its client tunnels; cuts sessions they no longer allow
```

`door connector list` also shows each connector's `roles`, `max_client_sessions` and live
`client_sessions`.

The audit log records `connector_create`, `connector_revoke`, `connector_roles`,
`connector_connect`, `connector_disconnect` (with the reason), `connector_auth` failures and
every `connector_open` (which connector carried which session, or why none could). Client
tunnels appear as sessions of `connector:<name>`.

## Limits

- The gateway accepts up to 64 connector links and 256 opens in flight at once.
- Client tunnels: per connector at most `max_client_sessions` (default 16, at most 128) open or
  opening; gateway-wide at most 128 across all connectors, so they can never take more than half
  of the opens in flight or an eighth of the gateway's 1024 tunnel slots from served traffic.
  A connector refuses local connections over its limit itself, without asking the gateway.
- Client tunnels need this release on both the connector and the gateway; against an older
  gateway the connector refuses them (`the gateway does not serve client tunnels`).
- An open waits up to 10 seconds for a connector before trying the next one.
- UDP sessions carry datagrams of at most 16384 bytes; the connector drops larger ones in either
  direction. Connectors older than UDP support refuse UDP opens (`malformed target address`).
- `--bind` takes `127.0.0.1` (default) or `0.0.0.0`; all three ports use the same address.
- macOS builds of door cannot serve TLS, and on macOS `--pin` / `DOOR_PIN` is not supported
  (use `--ca`). Run gateways on Linux.
