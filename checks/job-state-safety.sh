#!/usr/bin/env bash
# job-state touches-safety fails closed: anything but a clean readable plan with a plain areas section says "safety" (or exits non-zero).
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
js="$root/.agents/skills/gates/job-state"
tmp=$(mktemp -d) || exit 1
trap 'chmod -R u+rwX "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

plan() { # name areas-text (empty text = empty section; "NOHEAD" = no heading)
  mkdir -p "$tmp/plans/$1"
  if [ "$2" = "NOHEAD" ]; then
    printf '# Plan\n\n## Areas\n\ntripwires/x\n' >"$tmp/plans/$1/plan.md"
  else
    printf '# Plan\n\n## Areas it touches\n\n%s\n\n## Steps\n\nbuild\n' "$2" >"$tmp/plans/$1/plan.md"
  fi
}
answer() { REINS_MAIN="$tmp" python3 "$js" touches-safety "$1" 2>/dev/null; }
expect_safe() { # job why
  local out code
  out=$(answer "$1"); code=$?
  if [ $code -eq 0 ] && [ "$out" != "safety" ]; then fail "$2: got '$out' (exit $code), wanted safety or a non-zero exit"; fi
}
expect_plain() {
  local out
  out=$(answer "$1")
  [ "$out" = "plain" ] || fail "$2: wanted plain, got '$out'"
}

plan plain "the app screens and the board routes"
expect_plain plain "a plain plan"

# Fail-closed cases.
expect_safe nosuch "missing plan"
plan nohead NOHEAD;                  expect_safe nohead "missing areas heading"
plan unread "the screens";           chmod 000 "$tmp/plans/unread/plan.md"; expect_safe unread "unreadable plan"
mkdir -p "$tmp/plans/link"; plan realone "the screens"
ln -s "$tmp/plans/realone/plan.md" "$tmp/plans/link/plan.md";  expect_safe link "symlinked plan"
mkdir -p "$tmp/plans/dangling"; ln -s "$tmp/none" "$tmp/plans/dangling/plan.md"; expect_safe dangling "dangling plan symlink"

# Word markers, with and without a slash.
i=0
for words in "the tripwires folder" "the tripwire scripts" "the hooks" "a hook script" "tripwires/x" "hooks/y" ".claude" "the .claude folder" "settings.json" "hooks.json" "Tripwires"; do
  i=$((i + 1)); plan "w$i" "$words"; expect_safe "w$i" "marker '$words'"
done

# The whole plan is scanned, not just one areas section.
rawplan() { mkdir -p "$tmp/plans/$1"; printf '%b' "$2" >"$tmp/plans/$1/plan.md"; }
rawplan second '# Plan\n\n## Areas it touches\n\napp\n\n## Steps\n\nbuild\n\n## Areas it touches\n\ntripwires/x\n'
expect_safe second "a second areas section"
rawplan quoted '# Plan\n\nThe heading "## Areas it touches" lists the files.\n\n## Areas it touches\n\ntripwires/x\n'
expect_safe quoted "the heading phrase quoted in prose before the real heading"
rawplan bodyonly '# Plan\n\n## Areas it touches\n\napp\n\n## Steps\n\nEdit the hooks first.\n'
expect_safe bodyonly "a marker only in the body"
rawplan agentsenv '# Plan\n\n## Areas it touches\n\napp\n\n## Steps\n\nSet REINS_HANDS_ON before the run.\n'
expect_safe agentsenv "REINS_HANDS_ON in the body"
rawplan emptyfile ''
expect_safe emptyfile "an empty plan"

echo "job-state-safety ok"
