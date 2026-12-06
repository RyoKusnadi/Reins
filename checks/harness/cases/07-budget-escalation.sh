#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
b="$root/.agents/skills/gates/budget"
[ -x "$b" ] || { echo "missing budget"; exit 1; }
"$b" --dial large --role checks --failures 0 --format json | grep -q '"effort": "medium"' || { echo "checks effort not one level lower"; exit 1; }
"$b" --dial medium --role builder --failures 1 --format json | grep -q '"tier": "standard"' || { echo "top tier unlocked too early"; exit 1; }
"$b" --dial medium --role builder --failures 2 --format json | grep -q '"tier": "top"' || { echo "top tier did not unlock at 2 failures"; exit 1; }
exit 0
