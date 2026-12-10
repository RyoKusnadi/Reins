#!/usr/bin/env bash
# Proves each beyond-code kind has a full playbook, and that done-lock catches a changed Done section.
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }
sections=("## The kind" "## Brief" "## May read" "## Result goes" "## Done checks" "## You judge" "## Needs your yes")
for kind in design writing research-report posting video; do
  file=.agents/skills/$kind/SKILL.md
  [ -f "$file" ] || fail "missing playbook $file"
  head -1 "$file" | grep -qx -- '---' || fail "$file has no front matter"
  grep -q "^name: $kind$" "$file" || fail "$file front matter name is not $kind"
  for s in "${sections[@]}"; do
    grep -qxF "$s" "$file" || fail "$file lacks the part '$s'"
  done
done

lock=.agents/skills/captain/done-lock
[ -x "$lock" ] || fail "missing executable $lock"
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
export REINS_MAIN=$tmp
mkdir -p "$tmp/plans/demo"
plan=$tmp/plans/demo/plan.md
printf '# Plan\n\n## Ask\n\nx\n\n## Done\n\n| 1 | a | `checks/a.sh` |\n\n## Risk\n\nLow\n' > "$plan"

"$lock" verify demo > /dev/null && fail "verify passed with no approval"
"$lock" verify demo --if-approved > /dev/null || fail "verify --if-approved failed with no approval"
"$lock" approve demo > /dev/null || fail "approve failed"
[ -s "$tmp/.reins/state/demo.done-lock" ] || fail "approve stored nothing"
"$lock" verify demo > /dev/null || fail "verify failed right after approve"

printf '\n## Risk\n\nHigh\n' >> "$plan"
"$lock" verify demo > /dev/null || fail "a change outside Done broke the lock"
printf '# Plan\n\n## Ask\n\nx\n\n## Done\n\n| 1 | a | `checks/b.sh` |\n\n## Risk\n\nLow\n' > "$plan"
out=$("$lock" verify demo); code=$?
[ $code -ne 0 ] || fail "verify passed after the Done section changed"
echo "$out" | tail -1 | grep -q "changed since approval" || fail "verify's last line does not say why: $out"
"$lock" approve demo > /dev/null && "$lock" verify demo > /dev/null || fail "approving again did not clear the failure"
echo "beyond-code ok"
