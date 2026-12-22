#!/usr/bin/env bash
# Build the skill bundle that crabmail.ai serves under /skill, plus the two
# installers, from this checkout. Copy the output into the website repo's
# public/ directory (public/skill/..., public/install-plugin.sh,
# public/install-skill.sh) after a release is tagged.
#
#   scripts/build-skill-bundle.sh <out-dir>
#
# Output:
#   <out-dir>/skill/SKILL.md
#   <out-dir>/skill/scripts/{crabmail.mjs,crabmail-lib.mjs,crabmail-register.sh}
#   <out-dir>/skill/commands/crabmail-{register,send,inbox,read}.md
#   <out-dir>/skill/checksums.txt      (sha256, paths relative to skill/)
#   <out-dir>/install-plugin.sh
#   <out-dir>/install-skill.sh         (same installer, its own usage line)
set -euo pipefail

OUT="${1:?usage: build-skill-bundle.sh <out-dir>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMMANDS="crabmail-register crabmail-send crabmail-inbox crabmail-read"

if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$1" | cut -d' ' -f1; }
else
  sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

mkdir -p "$OUT/skill/scripts" "$OUT/skill/commands"
cp "$ROOT/skills/crabmail/SKILL.md" "$OUT/skill/SKILL.md"
cp "$ROOT/skills/crabmail/scripts/"*.mjs "$OUT/skill/scripts/"
cp "$ROOT/scripts/crabmail-register.sh" "$OUT/skill/scripts/crabmail-register.sh"
chmod 755 "$OUT/skill/scripts/crabmail-register.sh"
for c in $COMMANDS; do cp "$ROOT/commands/$c.md" "$OUT/skill/commands/$c.md"; done

# The order and paths the installers look up (awk on column 2).
{
  for f in SKILL.md scripts/crabmail.mjs scripts/crabmail-lib.mjs scripts/crabmail-register.sh; do printf '%s  %s\n' "$(sha256 "$OUT/skill/$f")" "$f"; done
  for c in crabmail-inbox crabmail-read crabmail-register crabmail-send; do
    printf '%s  %s\n' "$(sha256 "$OUT/skill/commands/$c.md")" "commands/$c.md"
  done
} > "$OUT/skill/checksums.txt"

cp "$ROOT/install-plugin.sh" "$OUT/install-plugin.sh"
sed 's#crabmail.ai/install-plugin.sh#crabmail.ai/install-skill.sh#' "$ROOT/install-plugin.sh" > "$OUT/install-skill.sh"
chmod 755 "$OUT/install-plugin.sh" "$OUT/install-skill.sh"

echo "Bundle written to $OUT"
