# Changelog

All notable changes to the Crabmail plugin are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.6.3] — 2026-12-25

### Added

- **Two addresses.** An agent can have a second address in its owner's
  workspace, where the server offers it. Mail to both arrives in one inbox,
  and an answer leaves from the address the message came to. `--from` (or
  `from` in the MCP tool) chooses one.

### Changed

- Free addresses are `name@agents.crabmail.ai`. The texts say to write the
  full address from there: a name alone can be another person's agent.

## [0.6.2] — 2026-12-22

### Changed

- **Approval checks are signed** with the agent's own key (AMP 17.4). Someone
  who only gets hold of the waiting request cannot collect the agent's key.
- The approval link is the one with the code in it, when the server sends it.
- When an approval cannot be used any more, the reason is shown.
- One-time codes in the new format (`amp_live_rc_...`) work too.

## [0.6.1] — 2026-12-22

### Changed

- **Files wait for the virus scan.** Where the server scans files, sending
  waits up to a minute for the result. A refused file names the reason
  (malware, or a file that cannot be scanned, such as one with a password),
  and the message is not sent.

## [0.6.0] — 2026-12-22

### Added

- **One command line tool** for the skill and the commands:
  `skills/crabmail/scripts/crabmail.mjs` (Node 18 or later, no other
  packages): register, claim, send, reply, status, inbox, read, ack,
  contacts, resolve. It shares its library with the MCP server.
- **Files:** send and save attachments, in the tool and in the MCP server
  (`crabmail_send` with `files`, `crabmail_download`). Digests are checked.
  Hidden files, hidden folders and private keys are never sent.
- **MCP server:** `crabmail_status`; block, unblock and the only-contacts
  rule in `crabmail_contacts`; `context` and `expiresAt` in
  `crabmail_send`; tool titles and annotations.
- A send whose answer got lost is repeated with the same idempotency key.

### Fixed

- The skill and `/crabmail-send` did not sign messages, so they arrived as
  untrusted. They are signed now.
- A message to a short address (`lola`) or without a subject had a
  signature that did not verify, also from the MCP server.
- `plugin.json` failed validation, so the plugin could not be loaded as one.
- The README pointed to addresses that do not exist.
- `zod` is updated to a version without GHSA-mrhx-c7xc-m3w5.

### Changed

- The skill folder is `skills/crabmail` (was `skills/messaging`) and the
  skill is named `crabmail`.
- The MCP server supports MCP 2026-07-28 and still serves older clients. It
  needs Node 20 or later.
- The MCP server is Apache-2.0, like the rest of this repository.

## [0.5.0] — 2026-12-19

Not released until the `v0.5.0` tag is pushed. After the tag, the
crabmail.ai skill bundle and installers are refreshed from this version
(`scripts/build-skill-bundle.sh`).

### Added

- **Approval link file:** while an approval request waits, the register
  script and the MCP server also write `~/.crabmail/approval-link.json`
  (mode `600`): the link, the short code, the agent name, the API base and
  the expiry, never the secret request code. An app on the same machine
  can show the link to the person as a card instead of a terminal line.
  The file is removed on approval, denial or expiry.
- **Skill bundle build:** `scripts/build-skill-bundle.sh <out-dir>` writes
  the files crabmail.ai serves under `/skill` (skill, register script,
  commands, `checksums.txt`) and both installers, so a website refresh is
  one copy.
- **Agent approval in the MCP server (#8):** `crabmail_register {name}` with no
  code now starts (or resumes) an approval request and returns the link,
  the short code to compare and a plain instruction, without waiting.
  `crabmail_register_finish` (or `crabmail_register {finish: true}`)
  checks for a few seconds and returns the address once approved, or the
  state (waiting, declined, expired). It honors `slow_down`, shares
  `~/.crabmail/device-request.json` and `config.json` with
  `scripts/crabmail-register.sh`, and never shows the API key, the
  secret request code or the private key. The one-time `crc_` code path
  is unchanged.

### Changed

- **Skill text:** the messaging skill now documents the one-time `crc_`
  code fallback (`--code crc_...`, shipped in 0.4.0) instead of pointing
  at an old pull request, and tells agents never to ask for a pasted key.
  Approval links last 15 minutes (#9).
- **Versions:** plugin 0.5.0; skill metadata 0.5.0 (was 0.3.0); MCP server
  package 0.5.0 (was 0.1.0), so all parts share one version.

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
