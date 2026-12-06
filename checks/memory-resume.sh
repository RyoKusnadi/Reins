#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

mem=.agents/skills/memory
for bin in record-lesson record-decision handoff ask-session; do
  [ -x "$mem/$bin" ] || fail "missing $mem/$bin"
done

tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

main="$tmp/main"
mkdir -p "$main/memory" "$main/plans/demo" "$main/checks" "$main/src"
printf '# Lessons\n\n' > "$main/memory/lessons.md"
printf '# Decisions\n\n| ID | Date | Job | What | Why | Proof |\n| --- | --- | --- | --- | --- | --- |\n' > "$main/memory/decisions.md"
cat > "$main/checks/demo-done.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$main/checks/demo-done.sh"
cat > "$main/plans/demo/plan.md" <<'EOF'
# Plan: demo

## Ask

Two-step paused job.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Step B marker exists | `checks/demo-done.sh` |

## Rules that always hold

- Never drop step A.

## TLA+ check

Not needed.

## Steps

1. **Step A:** create a.txt
2. **Step B:** create b.txt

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

# 1. record-lesson: 1st time normal, 2nd time with same tag escalates.
out1=$(REINS_MAIN="$main" "$mem/record-lesson" --tag "relative-path" --job "demo" --text "resolve relative paths before cd" 2>&1) || fail "record-lesson failed: $out1"
printf '%s\n' "$out1" | grep -q '\[ESCALATE\]' && fail "record-lesson escalated on first occurrence"
out2=$(REINS_MAIN="$main" "$mem/record-lesson" --tag "relative-path" --job "demo" --text "another relative path bug" 2>&1) || fail "record-lesson 2nd call failed: $out2"
printf '%s\n' "$out2" | grep -q '\[ESCALATE\]' || fail "record-lesson did not escalate on 2nd occurrence: $out2"
printf '%s\n' "$out2" | grep -q 'impossible by design' || fail "escalation missing ladder: $out2"

# 2. record-decision: structured diary + duplicate ID rejection.
REINS_MAIN="$main" "$mem/record-decision" --id "atomic-claim" --job "demo" --what "Use hard links" --why "Single atomic kernel op" --proof "checks/formal-check.sh" >/dev/null 2>&1 || fail "record-decision failed"
grep -q 'atomic-claim' "$main/memory/decisions.md" || fail "decision not written to memory/decisions.md"
REINS_MAIN="$main" "$mem/record-decision" --id "atomic-claim" --job "demo" --what "Dup" --why "Dup" --proof "Dup" >/dev/null 2>&1 && fail "record-decision accepted duplicate ID"

# 3. handoff write/check + drift detection + fresh resume from progress.md alone.
REINS_HANDS_ON=1 REINS_MAIN="$main" .agents/skills/gates/lock-job "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "lock-job failed in memory-resume"
echo "step-a" > "$main/src/a.txt"
REINS_MAIN="$main" "$mem/handoff" write --job demo --status "paused" --completed "Step A: wrote src/a.txt" --next "Create src/b.txt with content step-b" --resume-cmd "echo step-b > src/b.txt" --plan "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "handoff write failed"
REINS_MAIN="$main" "$mem/handoff" check --job demo --plan "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "handoff check failed on valid progress.md"

# Fresh subshell receives ONLY the path to progress.md and completes Step B.
(
  cd "$main" || exit 1
  progress="$main/plans/demo/progress.md"
  cmd=$(awk '/^## Resume command/{f=1;next} /^## /{f=0} f && /[^[:space:]]/{print}' "$progress" | grep -v '^```' | head -n 1)
  eval "$cmd"
) || fail "fresh resume subshell failed"
[ -f "$main/src/b.txt" ] || fail "fresh resume did not create src/b.txt from progress.md"

# Plan drift in Done fails handoff check.
sed -i '' 's/Step B marker exists/Anything goes/' "$main/plans/demo/plan.md"
REINS_MAIN="$main" "$mem/handoff" check --job demo --plan "$main/plans/demo/plan.md" >/dev/null 2>&1 && fail "handoff check missed drift in ## Done"

# 4. ask-session: Antigravity + Claude JSONL query + secret redaction.
token="ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890"
cat > "$tmp/agy.jsonl" <<EOF
{"timestamp":"2026-12-06T01:00:00Z","role":"user","text":"Why did the formal-check fail earlier?"}
{"timestamp":"2026-12-06T01:00:05Z","role":"assistant","text":"Because tla2tools pin was missing; token=$token"}
EOF
cat > "$tmp/claude.jsonl" <<EOF
{"type":"user","timestamp":"2026-12-06T02:00:00Z","message":{"content":"Check comment-sweep design"}}
{"type":"assistant","timestamp":"2026-12-06T02:00:05Z","message":{"content":[{"type":"text","text":"comment-sweep uses python tokenize for safe stripping"}]}}
EOF

q1=$("$mem/ask-session" --query "tla2tools" --file "$tmp/agy.jsonl" 2>&1) || fail "ask-session failed on Antigravity JSONL: $q1"
printf '%s\n' "$q1" | grep -q 'pin was missing' || fail "ask-session missed Antigravity match: $q1"
printf '%s\n' "$q1" | grep -q "$token" && fail "ask-session leaked secret token"

q2=$("$mem/ask-session" --query "tokenize" --file "$tmp/claude.jsonl" 2>&1) || fail "ask-session failed on Claude JSONL: $q2"
printf '%s\n' "$q2" | grep -q 'safe stripping' || fail "ask-session missed Claude match: $q2"
exit 0
