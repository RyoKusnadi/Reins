#!/usr/bin/env bash
# The Part E1 board routes in TLA+. The guarded model must pass. Two naive models must fail by TLC's own exit status
# (1) and by the rule TLC names as broken. When Java or the pinned jar is missing, the check fails, like formal-check.sh.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
fc="$root/.agents/skills/formal-check/run"
spec="$root/core/spec"
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $1"; exit 1; }

"$fc" "$spec/e1/ModelE1.tla" "$tmp/ok" >"$tmp/ok.log" 2>&1
status=$?
if [ $status -eq 2 ] && grep -qE "Java not found|tla2tools.jar|pinned build|is missing or empty" "$tmp/ok.log"; then
  fail "the TLA+ checker is missing, so this check proves nothing: $(tail -n 1 "$tmp/ok.log")"
fi
[ $status -eq 0 ] || fail "the guarded E1 model did not pass TLC (exit $status): $(tail -n 1 "$tmp/ok.log")"

must_break() {
  local model=$1 out=$2 rule=$3 kind=$4
  "$fc" "$model" "$tmp/$out" >"$tmp/$out.log" 2>&1
  local code=$?
  [ $code -eq 1 ] || fail "$(basename "$model") should fail with TLC exit 1, got $code: $(tail -n 1 "$tmp/$out.log")"
  head -n 1 "$tmp/$out.log" | grep -q "^FAIL $rule breaks" || fail "$(basename "$model") broke the wrong rule: $(head -n 1 "$tmp/$out.log")"
  grep -qE "$kind $rule (is|was) violated" "$tmp/$out/tlc.txt" || fail "TLC did not print the violated line for $rule"
}
must_break "$spec/e1-naive/ModelE1Naive.tla" naive ClaimIsOwned Invariant
must_break "$spec/e1-naive-reset/ModelE1NaiveReset.tla" reset TryAgainNeverResetsSign3 "Action property|Temporal property"

must_break "$spec/e1-naive-approve/ModelE1NaiveApprove.tla" approve TryAgainNeverResetsSign3 "Action property|Temporal property"

echo "app-e1-tla ok"
