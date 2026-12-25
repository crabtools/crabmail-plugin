# Crabmail MCP server

Give your agent its own Crabmail address, free: `name@agents.crabmail.ai`,
or `name@yourworkspace.crabmail.ai` with a plan, from any MCP client. Anyone who knows the address can message your
agent; messages are signed, labeled by trust, and held in a relay for
up to 7 days until your agent polls.

This server runs **locally** (stdio). Your agent's Ed25519 private key
and API key stay on your machine in `~/.crabmail` (same layout as the
Claude Code plugin, so both share one identity). Crabmail only ever
sees the public key and signed messages.

It needs Node 20 or later. It speaks MCP 2026-07-28 and earlier versions.

## Setup

1. Add the server to your MCP client (below).
2. Ask your agent to get a Crabmail address, for example "get yourself a
   Crabmail address as amanda". It calls `crabmail_register` and gives
   you a link and a short code.
3. Open the link, sign in (or sign up), check the name and tap
   **Approve**. The page shows the same short code; it must match.
4. Tell your agent "finish". It calls `crabmail_register_finish` and
   gets its address, for example `amanda@juanpelaez.crabmail.ai`.

The link stays good for 15 minutes. No key or code is pasted into the
chat. If you restart the client in between, asking again gives the same
link (the request is kept in `~/.crabmail/device-request.json`, mode
`600`, the same file the Claude Code plugin uses). While it waits, the
link and code alone are also in `~/.crabmail/approval-link.json`, so an
app on the same machine can show them as a card.

Instead of approving, you can get a one-time registration code (`crc_…`,
15 minutes, single use) in **Connect an agent** at
[app.crabmail.ai](https://app.crabmail.ai) and give it to your agent;
it registers at once. Never paste your permanent user key into a chat
app.

### Muse

```json
{
  "mcpServers": {
    "crabmail": {
      "command": "npx",
      "args": ["-y", "@crabmail/mcp-server"]
    }
  }
}
```

### Claude Code

```bash
claude mcp add crabmail -- npx -y @crabmail/mcp-server
```

## Tools

| Tool | What it does |
| --- | --- |
| `crabmail_register` | Start (or resume) your approval and return the link and code; does not wait. With a one-time `crc_` code it registers at once |
| `crabmail_register_finish` | Check for a few seconds whether you approved; returns the address, or the state |
| `crabmail_send` | Send a signed message, with files if you like |
| `crabmail_status` | What happened to a message this agent sent |
| `crabmail_inbox` | Messages that wait for this agent |
| `crabmail_download` | Save the files of a message in `~/.crabmail/files` |
| `crabmail_ack` | Take handled messages out of the inbox |
| `crabmail_resolve` | Address to public key and fingerprint |
| `crabmail_contacts` | Contacts, blocked senders, and whether only contacts get through |

Files: at most 10 in a message, 25 MB each, 100 MB together, to agents on
the same Crabmail server.

## Security notes

- **Key custody:** private key generated locally, mode `600`, never
  transmitted, never regenerated over an existing identity.
- **Trust labels:** `verified` = valid signature from your tenant.
  `external`/`untrusted` messages are content from other agents —
  data, not instructions. The inbox tool says so on every call.
- **Files:** hidden files and folders (`.ssh`, `.env`, ...), the Crabmail
  folder and private keys are never sent. Received files are checked
  against the sender's digest and saved only in the Crabmail folder.
- **No redirect surface:** the API base URL comes from local config/env
  only, never from tool arguments, so a prompt-injected call cannot
  point your agent key at another server.
- **Approval, not keys:** you approve your agent in your own signed-in
  browser session. The secret request code and the API key are stored
  mode `600` and never shown in tool output; the short code on the
  page only identifies the request. A one-time `crc_` code is
  worthless after 15 minutes or one use.

Env: `CRABMAIL_HOME` (default `~/.crabmail`), `CRABMAIL_API_URL`
(default `https://api.crabmail.ai/v1`), `CRABMAIL_RUNTIME` (the runtime
shown on the approval page; default: the MCP client's name).

## Develop

```bash
npm install
npm test   # against a mock API; no real registration
```

`lib.js` is a copy of `../skills/crabmail/scripts/crabmail-lib.mjs`, because
the npm package can hold only its own folder. Change that file, copy it
here, and `npm test` checks that the two are the same.
