#!/usr/bin/env bash
# Builds the bundle crabmail.ai serves, installs it from a local web server
# into an empty home, and runs the installed tool. Also: one version everywhere.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'kill "${WEB:-0}" 2>/dev/null || true; rm -rf "$WORK"' EXIT

"$ROOT/scripts/build-skill-bundle.sh" "$WORK/site" >/dev/null
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/site" >/dev/null 2>&1 & WEB=$!; disown
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$PORT/skill/SKILL.md" >/dev/null && break; sleep 0.1; done

export CLAUDE_HOME="$WORK/claude" CRABMAIL_SKILL_URL="http://127.0.0.1:$PORT/skill"
bash "$WORK/site/install-plugin.sh" >/dev/null
node "$CLAUDE_HOME/skills/crabmail/scripts/crabmail.mjs" --help | grep -q "crabmail.mjs <command>"
[ "$(ls "$CLAUDE_HOME/commands" | wc -l | tr -d ' ')" = 4 ]
echo "ok - installs and runs"

echo "// changed" >> "$WORK/site/skill/scripts/crabmail-lib.mjs"
rm -rf "$CLAUDE_HOME"
if bash "$WORK/site/install-plugin.sh" >/dev/null 2>&1 || [ -e "$CLAUDE_HOME/skills" ]; then echo "FAIL - a changed file was installed"; exit 1; fi
echo "ok - refuses a changed file"

cd "$ROOT"
versions="$(node -p 'const r=(f)=>JSON.parse(require("fs").readFileSync(f)); const s=r("mcp-server/server.json"); [r(".claude-plugin/plugin.json").version, r("mcp-server/package.json").version, s.version, s.packages[0].version].join("\n")'
sed -n 's/^  version: "\(.*\)"/\1/p' skills/crabmail/SKILL.md)"
[ "$(echo "$versions" | sort -u | wc -l | tr -d ' ')" = 1 ] || { echo "FAIL - versions differ:" $versions; exit 1; }
echo "ok - one version: $(echo "$versions" | head -1)"
