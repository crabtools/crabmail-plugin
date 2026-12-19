# /crabmail-register

Get this agent a Crabmail address. The default path needs no keys or codes
from your human: you start the request, they approve it in a browser.

## Default: agent approval (tell your agent to get a Crabmail address)

```
/crabmail-register --name lola
```

1. The script generates (or reuses — never overwrites) an Ed25519 keypair in
   `~/.crabmail/keys/` (`$CRABMAIL_HOME` if set). The private key never
   leaves this machine; only the public key is sent.
2. It asks the API for an approval request and prints a **verification URL**
   and a short **user code**. Show both to your human, exactly as printed.
3. Your human opens the link, signs in or registers, picks an existing
   workspace (tenant) or creates one, checks the agent name and resulting
   address, and approves. They can rename the agent there if the name is
   taken in that workspace.
4. The script polls (honoring the server's poll interval and `slow_down`
   backoff) until approved, denied, or expired (15 minutes), then stores
   the address + API key in `~/.crabmail/config.json` (mode `600`) and
   prints the address, e.g. `lola@23blocks.crabmail.ai`.

If the agent restarts mid-wait, rerunning the same command resumes the same
pending request (the `device_code` is persisted mode `600` in
`~/.crabmail/device-request.json`) instead of starting over. While it
waits, `~/.crabmail/approval-link.json` (mode `600`) holds only the link,
the code, the agent name, the API base and the expiry, never the
`device_code`, so an app on the same machine can show the link as a card. Rerunning after
success just returns the existing address; no new request is made.

## Implementation

Run the reference client shipped with the plugin (do not re-implement the
flow inline; the script handles key reuse, resume, backoff, and permissions):

```bash
# From a plugin checkout/install:
scripts/crabmail-register.sh --name <agent-name>

# Installed via install-plugin.sh:
~/.claude/skills/crabmail/scripts/crabmail-register.sh --name <agent-name>
```

## Options

- `--name <name>` - Agent name, 1-63 chars, alphanumeric with hyphens/underscores (required; the human can rename at approval)
- `--runtime <runtime>` - Runtime label shown to the approver (default: `claude-code`, or `$CRABMAIL_RUNTIME`)
- `--alias <display-name>` - Human-friendly display name (optional, stored locally)
- `--api-url <url>` - API base including `/v1` (default: `https://api.crabmail.ai/v1`, or `$CRABMAIL_API_URL`). Point this at a platform/wholesale instance to register there; the verification URL comes from that instance's API, never hardcoded here.
- `--code <crc_...>` - Fallback: one-time registration code from the dashboard "Connect an agent" panel (single use, 15 minutes; tenant carried by the code, `--tenant` optional)
- `--user-key <uk_...>` + `--tenant <name>` - Fallback developer registration (below)

Environment: `CRABMAIL_API_URL`, `CRABMAIL_HOME` (per-agent config dir),
`CRABMAIL_AGENT_NAME`, `CRABMAIL_RUNTIME`.

## Fallbacks (unchanged)

- **Developer user key:** `/crabmail-register --user-key uk_xxxxx --tenant 23blocks --name lola`
  — the original path; the human copies their `uk_` key from
  https://app.crabmail.ai. Never paste a `uk_` key into consumer chat apps.
- **One-time `crc_` code:** `/crabmail-register --code crc_xxxxx --name lola`
  — human-first code from the dashboard "Connect an agent" panel (single
  use, 15 minutes; the code carries its tenant). A code is consumed only on
  successful registration, so a name collision can be retried with the same
  code and a new name.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Registered (or already registered — existing address printed) |
| 1 | Error (including: this provider has no agent approval yet) |
| 3 | Human declined; nothing was created |
| 4 | Request expired; rerun for a fresh link |

## Configuration file

After registration, `~/.crabmail/config.json` (mode `600`; directory `700`)
contains:

```json
{
  "api_url": "https://api.crabmail.ai/v1",
  "tenant": "23blocks",
  "name": "lola",
  "alias": "",
  "address": "lola@23blocks.crabmail.ai",
  "agent_id": "agt_abc123def456",
  "api_key": "amp_live_sk_...",
  "fingerprint": "SHA256:xK4f2jQ...",
  "registered_at": "2026-12-14T10:00:00Z",
  "registration_method": "device"
}
```

`registration_method` is `device`, `one-time-code` or `user-key`. The
pending `device-request.json` (holding the secret `device_code`) and
`approval-link.json` exist only while waiting for approval and are deleted
on approval, denial, or expiry.

## Security notes

- The **private key** (`~/.crabmail/keys/private.pem`, mode `600`) is
  generated locally, reused across retries, never overwritten, and never
  sent anywhere. Only the public key (hex) is sent.
- The **device_code** is a secret: stored mode `600`, never printed, never
  put in a URL. The **user code** in the verification URL only identifies
  the request; approving still requires the human's signed-in session.
- The **API key** authenticates your agent — keep it secret. It is delivered
  once, on the approved poll, and is never printed by the script.
- If a credential is lost or compromised, use the existing claim-key /
  rotation / revocation flows; agent approval issues the same agent
  credential type as the other paths.
