#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

state=.agents/skills/gates/job-state
stopc=.agents/skills/gates/stop-check
lock=.agents/skills/gates/lock-job
handoff=.agents/skills/memory/handoff
[ -x "$state" ] || fail "missing $state"
[ -x "$stopc" ] || fail "missing $stopc"
[ -x "$lock" ] || fail "missing $lock"
[ -x "$handoff" ] || fail "missing $handoff"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

main="$tmp/main"
mkdir -p "$main/checks" "$main/plans/demo" "$main/memory"
cat > "$main/checks/demo-done.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$main/checks/demo-done.sh"
printf '# Lessons\n' > "$main/memory/lessons.md"
cat > "$main/plans/demo/plan.md" <<'EOF'
# Plan: demo

## Ask

Demo stop signs.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Demo passes | `checks/demo-done.sh` |

## Rules that always hold

- Never skip checks.

## TLA+ check

Not needed.

## Steps

1. **Step:** run.

## Risk

Low. Demo.

## Areas it touches

`src/`

## Needs your yes

- None.
EOF

git -C "$main" init -q -b main
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base

REINS_MAIN="$main" "$stopc" demo >/dev/null 2>&1 && fail "stop-check passed when lock and state were missing"
REINS_MAIN="$main" "$state" init demo >/dev/null 2>&1 && fail "job-state init succeeded without lock or REINS_HANDS_ON=1"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$lock" "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "lock-job failed"
REINS_MAIN="$main" "$stopc" demo >/dev/null 2>&1 && fail "stop-check passed when state was missing"

REINS_MAIN="$main" "$state" init demo --max-rounds 99 >/dev/null 2>&1 && fail "job-state init allowed unprivileged custom caps"
REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" init demo --max-rounds 3 --max-seconds 100 --max-tokens 1000 >/dev/null 2>&1 || fail "job-state init failed"
[ -f "$main/.reins/state/demo.json" ] || fail "job-state did not create .reins/state/demo.json"

REINS_MAIN="$main" "$handoff" write --job demo --status "paused" --completed "Step 1 done" --next "Keep this exact next step" --resume-cmd "echo resume-ok" --plan "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "handoff write failed"
printf '\n## Files & commits\n\n- abc1234 demo commit\n' >> "$main/plans/demo/progress.md"

REINS_MAIN="$main" "$state" reset demo >/dev/null 2>&1 && fail "job-state reset succeeded without REINS_HANDS_ON=1"
REINS_MAIN="$main" "$stopc" demo --elapsed 999 >/dev/null 2>&1
[ $? -eq 2 ] || fail "stop-check allowed --elapsed without REINS_HANDS_ON=1"

REINS_MAIN="$main" "$state" round demo --tokens 200 >/dev/null 2>&1
REINS_MAIN="$main" "$state" round demo --tokens 200 >/dev/null 2>&1
REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "stop-check stopped before cap"
REINS_MAIN="$main" "$state" restart demo >/dev/null 2>&1
out=$(REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" 2>&1) && fail "stop-check missed round cap after restart"
printf '%s\n' "$out" | grep -q 'STOP 2' || fail "expected STOP 2 on round cap: $out"

REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" >/dev/null 2>&1 && fail "stop-check passed after job was stopped"
REINS_MAIN="$main" "$state" round demo --tokens 1 >/dev/null 2>&1 && fail "job-state round succeeded on stopped job"
grep -q 'Keep this exact next step' "$main/plans/demo/progress.md" || fail "stop-check/job-state stop overwrote Next step in progress.md"
grep -q 'abc1234 demo commit' "$main/plans/demo/progress.md" || fail "stop-check/job-state stop dropped Files & commits section in progress.md"
grep -q 'echo resume-ok' "$main/plans/demo/progress.md" || fail "stop-check/job-state stop overwrote Resume command in progress.md"
grep -q 'stop-sign-2' "$main/memory/lessons.md" || fail "stop-check did not record lesson automatically"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" reset demo --max-rounds 5 --max-seconds 100 --max-tokens 500 >/dev/null 2>&1
REINS_MAIN="$main" "$state" round demo --tokens 600 >/dev/null 2>&1
out=$(REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" 2>&1) && fail "stop-check missed token cap"
printf '%s\n' "$out" | grep -q 'STOP 2' || fail "expected STOP 2 on token cap: $out"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" reset demo --max-rounds 5 --max-seconds 10 --max-tokens 5000 >/dev/null 2>&1
out=$(REINS_HANDS_ON=1 REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" --elapsed 15 2>&1) && fail "stop-check missed time cap"
printf '%s\n' "$out" | grep -q 'STOP 2' || fail "expected STOP 2 on time cap: $out"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" reset demo --max-rounds 5 --max-seconds 100 --max-tokens 5000 >/dev/null 2>&1
out=$(REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" --action database 2>&1) && fail "stop-check missed unlisted always-ask action"
printf '%s\n' "$out" | grep -q 'STOP 1' || fail "expected STOP 1 on unlisted always-ask: $out"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" reset demo --max-rounds 5 --max-seconds 100 --max-tokens 5000 >/dev/null 2>&1
out=$(REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" --irreversible publish-live 2>&1) && fail "stop-check missed irreversible action"
printf '%s\n' "$out" | grep -q 'STOP 3' || fail "expected STOP 3 on irreversible action: $out"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" reset demo --max-rounds 5 --max-seconds 100 --max-tokens 5000 >/dev/null 2>&1
sed -i '' 's/Never skip checks./Skip checks when slow./' "$main/plans/demo/plan.md"
out=$(REINS_MAIN="$main" "$stopc" demo --plan "$main/plans/demo/plan.md" 2>&1) && fail "stop-check missed plan rules drift"
printf '%s\n' "$out" | grep -q 'STOP 1' || fail "expected STOP 1 on plan drift: $out"
grep -q 'Keep this exact next step' "$main/plans/demo/progress.md" || fail "stop-sign-1 overwrote Next step in progress.md"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$state" reset demo --max-rounds 5 --max-seconds 100 --max-tokens 5000 >/dev/null 2>&1
REINS_MAIN="$main" "$state" park demo --reason "unlisted database change" --tag "plan-drift" >/dev/null 2>&1 || fail "job-state park failed"
grep -q 'parked' "$main/plans/demo/progress.md" || fail "progress.md missing parked status"
grep -q 'Keep this exact next step' "$main/plans/demo/progress.md" || fail "park overwrote Next step in progress.md"
grep -q 'plan-drift' "$main/memory/lessons.md" || fail "park did not append lesson to memory/lessons.md"
exit 0
