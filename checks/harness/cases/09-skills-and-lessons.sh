#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
for s in captain researcher reviewer formal-check gates memory; do
  sk="$root/.agents/skills/$s/SKILL.md"
  [ -s "$sk" ] || { echo "missing skill $s/SKILL.md"; exit 1; }
  grep -q "^name: $s" "$sk" || { echo "$sk missing name frontmatter"; exit 1; }
done

# Check lessons.md in $root if non-git test copy or present, else in git common-dir main.
lessons="$root/memory/lessons.md"
if [ ! -f "$lessons" ] && git -C "$root" rev-parse --git-common-dir >/dev/null 2>&1; then
  main=$(dirname "$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)")
  lessons="$main/memory/lessons.md"
fi
[ -s "$lessons" ] || { echo "memory/lessons.md is missing or empty"; exit 1; }
head -n 1 "$lessons" | grep -q '^# Lessons' || { echo "memory/lessons.md missing '# Lessons' title"; exit 1; }
grep -q '^- ' "$lessons" || { echo "memory/lessons.md has no lesson entries"; exit 1; }
exit 0
