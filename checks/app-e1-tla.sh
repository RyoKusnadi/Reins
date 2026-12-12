#!/usr/bin/env bash
# The Part E1 board routes (Enqueue, Park, Try again, Drop) in TLA+: the guarded model passes, the one with no guard fails. Skips with a plain line when Java or the pinned jar is missing.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
fc="$root/.agents/skills/formal-check/run"
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

"$fc" "$root/plans/reins-app-flow/e1/ModelE1.tla" "$tmp/ok" >"$tmp/ok.log" 2>&1
status=$?
if [ $status -eq 2 ]; then echo "skipped: $(tail -n 1 "$tmp/ok.log")"; exit 0; fi
[ $status -eq 0 ] || { echo "the guarded E1 model failed: $(tail -n 1 "$tmp/ok.log")"; exit 1; }
if "$fc" "$root/plans/reins-app-flow/e1-naive/ModelE1Naive.tla" "$tmp/bad" >"$tmp/bad.log" 2>&1; then
  echo "the unguarded E1 model passed, so the check proves nothing"; exit 1
fi
grep -q "OnlyVerifiedIsEnqueued" "$tmp/bad.log" || { echo "the unguarded E1 model failed for the wrong reason: $(tail -n 1 "$tmp/bad.log")"; exit 1; }
echo "app-e1-tla ok"
