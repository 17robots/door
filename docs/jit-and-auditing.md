# JIT Break-Glass Approvals, Session Recordings & Live Kill-Switch

Sensitive targets (production databases, storage NAS hosts, root shells) can require explicit peer approval and full session visibility.

## Just-in-Time (JIT) Break-Glass Workflow

When a target sets `require_approval = true`, non-admin authorization requests return `HTTP 202` with a pending `request_id` instead of opening a tunnel:

1. Requester asks for access with a reason. `door connect` files the request and waits (up to `--wait 300` seconds) for a decision:
   ```bash
   door connect trackr-db --reason "INC-42 schema hotfix"
   # JIT approval required: {"pending_approval":true,"request_id":"req_..."}
   # door: waiting up to 300s for approval of req_... ...
   ```
   With `--no-wait` it prints the request id and exits; run `door connect trackr-db --request <request_id>` after approval.
2. Reviewer inspects pending requests in the Web Console (`/ui`) or CLI and approves/denies:
   ```bash
   door requests list
   door requests show <request_id>
   door requests approve <request_id>
   ```
   Approval re-checks the request: it must still be `pending`, the target must still exist, and the requester's current token and roles must still be allowed on the target (status codes below). Concurrent approvals of the same request create at most one session.
3. Approving creates the session, but the reviewer never sees its grant. The **requester** collects the **single-use, time-bounded session grant** (`DOOR-V1 <session_id> <grant_token>`) from `GET /v1/requests/<request_id>`, which hands it out exactly once; `door connect` does this for you. Only the credential that made the request can collect it: the same token, still unrevoked and unexpired (another token with the same subject is not enough), or a Dial certificate for the same subject. The access check runs again at pickup with the caller's current roles, and a caller who is no longer allowed on the target gets `403` and no grant. Attempting to replay a grant after it has been consumed is rejected immediately by the tunnel server.
4. `door requests deny` on a pending request marks it `denied`. On an already-approved request it marks it `revoked`, terminates the session and cuts any live tunnel.

### Status codes

| Call | Result |
| :--- | :--- |
| `approve` on a `pending` request | `200` with `session_id`. No grant: only the requester can collect it |
| `approve` on anything else | `409`. Unknown request or deleted target: `404`. Requester no longer allowed (role, token revoked or expired): `403`. |
| `GET /v1/requests/:id` by the requester on an `approved` request | `200` with `grant_token`, once; afterwards `"grant_picked_up":true` |
| `GET /v1/requests/:id` with another credential of the same subject, or by a requester no longer allowed on the target | `403`, no grant |
| `deny` on a `pending` request | `200`, status `denied` |
| `deny` on an `approved` request | `200`, status `revoked`; the session is terminated and any live tunnel is cut |
| `deny` on anything else | `409`. Unknown request: `404` |

## Bounded Session Transcript Recording

Targets with `record_session = true` capture printable client-to-target and target-to-client session streams alongside byte counters (`bytes_in`, `bytes_out`):

```bash
door sessions list
door sessions recording <session_id>
```

Admins can read every session, request and recording. Everyone else sees only their own: `door sessions list`, `door requests list`, `door audit` (`/v1/sessions`, `/v1/requests`, `/v1/requests/:id`, `/v1/audit`) are filtered to the caller's subject, and reading someone else's recording is `403`. Callers authenticated by a Dial certificate are identified as `dial:<subject>`, so a certificate subject never matches a token subject.

## Session Deadlines

A session lasts at most its target's `max_session_secs` (1 to 86400). The deadline applies to live tunnels too, not just to the handshake: when it passes, the gateway shuts both sockets and records the session as `expired`.

A client must send its tunnel handshake line within 30 seconds of connecting to the tunnel port. A tunnel to a target deleted after its session was authorized is refused (`ERR target no longer exists`) rather than dialing the old address.

The gateway runs at most 1024 concurrent tunnels. A tunnel beyond that is refused with `ERR gateway at capacity` (its grant is not consumed), so every live tunnel stays reachable by the kill switch and the deadline.

## Instant Live Kill-Switch

Administrators can sever an active tunnel immediately from the **Sessions** tab in `/ui` or via CLI — shutting down both the client and backend TCP sockets in real time:

```bash
door sessions kill <session_id>
```

## Tamper-Evident SHA-256 Audit Chain

Every target mutation (including targets added or removed by `door.dcf`), access deny, JIT decision, token create/revoke, session connect/close, and kill-switch action is linked in a SHA-256 hash chain:

```bash
door audit
door audit --verify
# {"ok":true,"checked":42,"count":42,"last_id":42,"head_hash":"9f2c...","checkpoint":"meta"}
```

Each row's hash covers the previous row's hash and the row's own id and fields. New rows use hash scheme v2, which length-prefixes every field, so moving text across a field boundary (for example a `|` from `subject` into `action`) changes the hash. Rows written by older door releases keep the original v1 scheme and still verify; the `hash_version` column records which scheme each row uses, and a v1 row after a v2 row is rejected.

A hash chain alone cannot show that its newest rows were deleted. Door therefore keeps a checkpoint of the head (`last_id`, row count, `head_hash`) in the state DB's `meta` table, updated with every audit write, and `--verify` fails if the log no longer reaches it. A database that predates checkpoints is anchored at its current head on first start. A checkpoint that no longer matches is never silently moved forward, so the failure persists until an operator investigates.

Someone with write access to the state DB can rewrite the `meta` checkpoint too. To catch that, mirror the checkpoint outside the database:

```bash
door server --config door.dcf --audit-anchor /var/lib/door/audit.anchor
```

The file holds `<last_id> <count> <head_hash>` and is compared on every verify (`"checkpoint":"meta+file"`). It is created from the trusted checkpoint on start when it is missing or empty (for example pre-created by a deployment tool), and replaced atomically on every audit write (a temporary file in the same directory is synced and renamed over it, keeping the file's mode), so door needs write access to its directory. For stronger guarantees, ship `last_id` and `head_hash` from `door audit --verify` to an external log system regularly.

Both checkpoints must describe the current head exactly. If either is behind it, verify fails with, for example, ``audit anchor file is stale: at id 41, log head at id 42 (run `door audit reanchor` after investigating)``. In normal operation the `meta` checkpoint is written in the same transaction as each row and never lags; the anchor file lags when its update fails, which door reports on stderr as a warning. A missing or unreadable anchor file fails verify too, and the hash chain is still checked and reported alongside it.

A read error part-way through verification reports `"ok":false`.

### Re-anchoring after an investigation

When verify reports a truncated or rewritten checkpoint and you've established why (for example, you restored the state DB from a backup), an admin can accept the current log as the new trusted state:

```bash
door audit --verify                      # note head_hash in the failing output
door audit reanchor --confirm <head_hash>
```

Re-anchoring moves the `meta` checkpoint and the `--audit-anchor` file to the current head (which also repairs a stale anchor file), then records an `audit_reanchor` row naming the previous checkpoint. It is refused when the hash chain itself doesn't verify (rows were edited, not just removed), because it only resets checkpoints and can't vouch for rewritten rows. It's also refused when `--confirm` doesn't match the current head, so you always accept exactly what you inspected. The API is `POST /v1/audit/reanchor` with `{"confirm_head_hash": "..."}` (admin only).
