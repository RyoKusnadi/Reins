#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
gs="$root/.agents/skills/gates/job-state"
sc="$root/.agents/skills/gates/stop-check"
lk="$root/.agents/skills/gates/lock-job"
[ -x "$gs" ] && [ -x "$sc" ] && [ -x "$lk" ] || { echo "missing job-state, stop-check, or lock-job"; exit 1; }
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/checks" "$tmp/plans/demo" "$tmp/memory"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/checks/demo.sh"
chmod +x "$tmp/checks/demo.sh"
printf '# Lessons\n' > "$tmp/memory/lessons.md"
cat > "$tmp/plans/demo/plan.md" <<'EOF'
# Plan: demo
## Ask
Demo.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Passes | `checks/demo.sh` |
## Rules that always hold
- Rule 1.
## TLA+ check
Not needed.
## Steps
1. Step 1.
## Risk
Low. Demo.
## Areas it touches
`src/`
## Needs your yes
- None.
EOF
REINS_HANDS_ON=1 REINS_MAIN="$tmp" "$lk" --repo "$tmp" "$tmp/plans/demo/plan.md" >/dev/null
REINS_HANDS_ON=1 REINS_MAIN="$tmp" "$gs" init demo --max-rounds 2 >/dev/null
REINS_MAIN="$tmp" "$gs" round demo >/dev/null
REINS_MAIN="$tmp" "$gs" restart demo >/dev/null
set +e
out=$(REINS_MAIN="$tmp" "$sc" demo --plan "$tmp/plans/demo/plan.md" 2>&1)
st=$?
set -e
[ "$st" -ne 0 ] && printf '%s\n' "$out" | grep -q 'STOP 2' || { echo "stop-check missed round cap: $out"; exit 1; }
exit 0
