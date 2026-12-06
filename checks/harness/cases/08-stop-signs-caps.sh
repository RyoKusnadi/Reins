#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
gs="$root/.agents/skills/gates/job-state"
sc="$root/.agents/skills/gates/stop-check"
[ -x "$gs" ] && [ -x "$sc" ] || { echo "missing job-state or stop-check"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
REINS_MAIN="$tmp" "$gs" init demo --max-rounds 2 >/dev/null
REINS_MAIN="$tmp" "$gs" round demo >/dev/null
REINS_MAIN="$tmp" "$gs" restart demo >/dev/null
set +e
out=$(REINS_MAIN="$tmp" "$sc" demo 2>&1)
st=$?
set -e
[ "$st" -ne 0 ] && printf '%s\n' "$out" | grep -q 'STOP 2' || { echo "stop-check missed round cap"; exit 1; }
exit 0
