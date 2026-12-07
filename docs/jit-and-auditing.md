# JIT Break-Glass Approvals, Session Recordings & Live Kill-Switch

Sensitive targets (production databases, storage NAS hosts, root shells) can require explicit peer approval and full session visibility.

## Just-in-Time (JIT) Break-Glass Workflow

When a target sets `require_approval = true`, non-admin authorization requests return `HTTP 202` with a pending `request_id` instead of opening a tunnel:

1. Requester asks for access with a reason:
   ```bash
   door connect trackr-db --reason "INC-42 schema hotfix"
   # JIT approval required: {"pending_approval":true,"request_id":"req_..."}
   ```
2. Reviewer inspects pending requests in the Web Console (`/ui`) or CLI and approves/denies:
   ```bash
   door requests list
   door requests approve <request_id>
   ```
3. Approving mints a **single-use, time-bounded session grant** (`DOOR-V1 <session_id> <grant_token>`). Attempting to replay a grant after it has been consumed is rejected immediately by the tunnel server.

## Bounded Session Transcript Recording

Targets with `record_session = true` capture printable client-to-target and target-to-client session streams alongside byte counters (`bytes_in`, `bytes_out`):

```bash
door sessions list
door sessions recording <session_id>
```

## Instant Live Kill-Switch

Administrators can sever an active tunnel immediately from the **Sessions** tab in `/ui` or via CLI — shutting down both the client and backend TCP sockets in real time:

```bash
door sessions kill <session_id>
```

## Tamper-Evident SHA-256 Audit Chain

Every target mutation, access deny, JIT decision, session connect/close, and kill-switch action is linked in a SHA-256 hash chain:

```bash
door audit
door audit --verify
```
