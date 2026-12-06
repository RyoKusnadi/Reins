#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
for s in captain researcher reviewer formal-check gates memory; do
  sk="$root/.agents/skills/$s/SKILL.md"
  [ -s "$sk" ] || { echo "missing skill $s/SKILL.md"; exit 1; }
  grep -q "^name: $s" "$sk" || { echo "$sk missing name frontmatter"; exit 1; }
done

grep -q 'lock-job' "$root/.agents/skills/captain/SKILL.md" || { echo "captain/SKILL.md missing lock-job step"; exit 1; }
grep -q 'Stop signs' "$root/.agents/skills/captain/SKILL.md" || { echo "captain/SKILL.md missing Stop signs"; exit 1; }
grep -q 'stop-check' "$root/.agents/skills/gates/SKILL.md" || { echo "gates/SKILL.md missing stop-check"; exit 1; }
grep -q 'comment-sweep' "$root/.agents/skills/gates/SKILL.md" || { echo "gates/SKILL.md missing comment-sweep"; exit 1; }
grep -q 'record-lesson' "$root/.agents/skills/memory/SKILL.md" || { echo "memory/SKILL.md missing record-lesson"; exit 1; }

lessons="$root/memory/lessons.md"
if [ ! -f "$lessons" ] && git -C "$root" rev-parse --git-common-dir >/dev/null 2>&1; then
  main=$(dirname "$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)")
  lessons="$main/memory/lessons.md"
fi
[ -s "$lessons" ] || { echo "memory/lessons.md is missing or empty"; exit 1; }
head -n 1 "$lessons" | grep -q '^# Lessons' || { echo "memory/lessons.md missing '# Lessons' title"; exit 1; }
grep -q '^- ' "$lessons" || { echo "memory/lessons.md has no lesson entries"; exit 1; }
exit 0
