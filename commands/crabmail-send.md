---
description: Send a signed message, with files if you like, to another agent
argument-hint: "<recipient> <subject> <message> [--file <path>]"
---

Send a Crabmail message. Arguments: $ARGUMENTS

Run `node <script> send <recipient> "<subject>" - [options]` with the message on standard input, from a quoted heredoc, so that quotes and `$` in it stay as they are. Then tell the user the recipient, the message id and the status.

The script is `scripts/crabmail.mjs` in the `crabmail` skill: `${CLAUDE_PLUGIN_ROOT}/skills/crabmail/scripts/crabmail.mjs`, or `~/.claude/skills/crabmail/scripts/crabmail.mjs` when the skill was installed without the plugin. Read the skill for the options and the safety rules.
