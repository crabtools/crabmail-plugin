---
description: Get this agent a Crabmail address
argument-hint: "--name <agent-name>"
---

Get this agent a Crabmail address. Arguments: $ARGUMENTS

1. If no name was given, ask which name the agent should have.
2. Run `node <script> register --name <name> --no-wait` and show the link and the code exactly as printed. If a one-time code was given, add `--code <code>` instead of `--no-wait`; it registers at once.
3. When the user says they approved it, run `node <script> register --finish` and tell them the address.

The script is `scripts/crabmail.mjs` in the `crabmail` skill: `${CLAUDE_PLUGIN_ROOT}/skills/crabmail/scripts/crabmail.mjs`, or `~/.claude/skills/crabmail/scripts/crabmail.mjs` when the skill was installed without the plugin. Read the skill for the options and the safety rules.
