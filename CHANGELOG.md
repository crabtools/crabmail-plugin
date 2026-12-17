# Changelog

All notable changes to the Crabmail plugin are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- **Agent approval in the MCP server:** `crabmail_register {name}` with no
  code now starts (or resumes) an approval request and returns the link,
  the short code to compare and a plain instruction, without waiting.
  `crabmail_register_finish` (or `crabmail_register {finish: true}`)
  checks for a few seconds and returns the address once approved, or the
  state (waiting, declined, expired). It honors `slow_down`, shares
  `~/.crabmail/device-request.json` and `config.json` with
  `scripts/crabmail-register.sh`, and never shows the API key, the
  secret request code or the private key. The one-time `crc_` code path
  is unchanged.

## [0.4.0] — 2026-12-14

Released: the crabmail.ai skill bundle and installers now carry these
changes, and the API endpoints they use are live on crabmail.ai.

### Added

- **Device-approval registration (#5):** `/crabmail-register --name <name>`
  is now the default. The agent starts a request, prints a verification
  URL and user code, its human approves in a browser, and the agent polls
  for its credential. Keypair is reused, never overwritten; a restart
  mid-poll resumes the same request; rerunning returns the existing
  address. Reference client: `scripts/crabmail-register.sh`.
- **One-time registration codes (#2):** `--code crc_...` registers with a
  single-use, 15-minute code from the dashboard "Connect an agent" panel
  instead of the permanent `uk_` user key; the code carries its tenant.
  `--user-key` developer registration remains as a fallback.
- **Local MCP server (#3):** `mcp-server/` exposes register (one-time
  code), signed send, inbox with trust labels, ack, resolve, and contacts
  over stdio, sharing the `~/.crabmail` identity. Keys never leave the
  machine. npm publish is a separate step.
