#!/usr/bin/env bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
fc="$root/.agents/skills/formal-check/run"
good="$root/.agents/skills/night-run/spec/NightRun.tla"
buggy="$root/.agents/skills/night-run/spec/NightRunBuggy.tla"
fail() { echo "FAIL: $1"; exit 1; }

[ -x "$fc" ] || fail "missing formal-check/run"
[ -f "$good" ] || fail "missing $good"
[ -f "$buggy" ] || fail "missing $buggy"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

"$fc" "$good" "$tmp/good" >/dev/null || fail "NightRun.tla failed TLC"
[ -f "$tmp/good/picture.svg" ] || fail "NightRun.tla did not produce picture.svg"

if "$fc" "$buggy" "$tmp/buggy" >"$tmp/buggy.out" 2>&1; then
  fail "NightRunBuggy.tla unexpectedly passed TLC"
fi
grep -q "ReserveNeverBreached" "$tmp/buggy.out" || fail "NightRunBuggy.tla did not fail on ReserveNeverBreached"

echo "night-tla ok"
exit 0
