#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
skill="$root/.agents/skills/reviewer"
[ -x "$skill/check-review" ] || { echo "missing check-review"; exit 1; }
grep -q "never changes the project" "$skill/SKILL.md" || { echo "reviewer/SKILL.md missing read-only rule"; exit 1; }
grep -q "memory/" "$skill/SKILL.md" || { echo "reviewer/SKILL.md missing fresh-eyes memory/ exclusion"; exit 1; }
exit 0
