#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
cd "$root"
lines=$(wc -l < AGENTS.md)
[ "$lines" -le 100 ] || { echo "AGENTS.md has $lines lines (max 100)"; exit 1; }
for heading in "Run the checks" "Stop and ask a human" "Tripwires" "Where things go"; do
  grep -q "^## $heading" AGENTS.md || { echo "AGENTS.md missing ## $heading"; exit 1; }
done
[ -f CLAUDE.md ] && grep -q "AGENTS.md" CLAUDE.md || { echo "CLAUDE.md broken"; exit 1; }
grep -rq "AGENTS.md" .cursor/rules/ || { echo ".cursor/rules/ broken"; exit 1; }
exit 0
