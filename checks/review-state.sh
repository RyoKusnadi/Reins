#!/usr/bin/env bash
# Proves review refuses when the job's state file is unreadable, and only warns when it is missing.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
. "$root/checks/helpers/limit-fixture.sh"

d="$tmp/repo"; setup_repo "$d" demo
mkdir -p "$d/.reins/state" "$d/.reins/jobs/demo"
cd "$d/.reins/jobs/demo" 2>/dev/null || cd "$d" || exit 1
state="$d/.reins/state/demo.json"
review() { "$root/.agents/skills/reviewer/review" demo > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }

printf 'not json' > "$state"
review
[ "$(cat "$tmp/code")" = 2 ] && grep -q "state file can't be read" "$tmp/out" || fail "review went ahead with an unreadable state file: $(cat "$tmp/out")"
printf '{"builders": "claude"}' > "$state"
review
[ "$(cat "$tmp/code")" = 2 ] && grep -q "state file can't be read" "$tmp/out" || fail "review went ahead with a builders list that isn't a list: $(cat "$tmp/out")"
rm "$state"
review
grep -q "no state file" "$tmp/out" && ! grep -q "can't be read" "$tmp/out" || fail "a hand-built branch wasn't let through with a warning: $(cat "$tmp/out")"
echo "review-state ok"
