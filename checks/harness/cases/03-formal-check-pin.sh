#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
fc="$root/.agents/skills/formal-check"
[ -x "$fc/run" ] || { echo "missing formal-check/run"; exit 1; }
grep -q "BoardSteal" "$fc/SKILL.md" || { echo "formal-check SKILL.md missing BoardSteal"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$fc/run" "$tmp/run"
set +e
"$tmp/run" "$fc/examples/job-board/BoardFixed.tla" "$tmp/out" >/dev/null 2>&1
st=$?
set -e
[ "$st" -eq 2 ] || { echo "formal-check ran without tla2tools.sha256 pin"; exit 1; }
exit 0
