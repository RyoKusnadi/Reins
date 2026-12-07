#!/usr/bin/env bash
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
fc="$root/.agents/skills/formal-check/run"
spec_ok="$root/core/spec/JobBoard.tla"
spec_bad="$root/core/spec/JobBoardBuggy.tla"

fail() { echo "FAIL: $1"; exit 1; }

[ -x "$fc" ] || fail "missing $fc"
[ -f "$spec_ok" ] || fail "missing $spec_ok"
[ -f "$spec_bad" ] || fail "missing $spec_bad"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

"$fc" "$spec_ok" "$tmp/ok" >"$tmp/ok.log" 2>&1 || fail "JobBoard.tla failed TLC: $(cat "$tmp/ok.log")"
[ -f "$tmp/ok/picture.svg" ] || fail "JobBoard.tla produced no picture.svg"

if "$fc" "$spec_bad" "$tmp/bad" >"$tmp/bad.log" 2>&1; then
  fail "JobBoardBuggy.tla unexpectedly passed TLC"
fi
grep -qi "NoTwoOwners" "$tmp/bad.log" || fail "JobBoardBuggy.tla did not report NoTwoOwners violation: $(cat "$tmp/bad.log")"

echo "board-tla ok"
exit 0
