#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

budget=.agents/skills/gates/budget
[ -x "$budget" ] || fail "missing $budget"

# Reject unknown dial or role fail-closed.
"$budget" --dial huge --role builder --failures 0 >/dev/null 2>&1
[ $? -eq 2 ] || fail "budget accepted unknown dial"
"$budget" --dial medium --role wizard --failures 0 >/dev/null 2>&1
[ $? -eq 2 ] || fail "budget accepted unknown role"

python3 - "$budget" <<'PY' || fail "budget dial matrix or model escalation check failed"
import json
import subprocess
import sys

budget = sys.argv[1]

def query(*args):
    out = subprocess.check_output([budget, *args, "--format", "json"], text=True)
    return json.loads(out)

# Checks and reviewer run one level lower than builder/captain.
assert query("--dial", "large", "--role", "builder", "--failures", "0")["effort"] == "high"
assert query("--dial", "large", "--role", "captain", "--failures", "0")["effort"] == "high"
assert query("--dial", "large", "--role", "reviewer", "--failures", "0")["effort"] == "medium"
assert query("--dial", "large", "--role", "checks", "--failures", "0")["effort"] == "medium"

assert query("--dial", "medium", "--role", "builder", "--failures", "0")["effort"] == "medium"
assert query("--dial", "medium", "--role", "researcher", "--failures", "0")["effort"] == "medium"
assert query("--dial", "medium", "--role", "reviewer", "--failures", "0")["effort"] == "low"
assert query("--dial", "medium", "--role", "checks", "--failures", "0")["effort"] == "low"

assert query("--dial", "small", "--role", "builder", "--failures", "0")["effort"] == "low"
assert query("--dial", "small", "--role", "checks", "--failures", "0")["effort"] == "low"

# Top model unlocks only at failures >= 2.
assert query("--dial", "medium", "--role", "builder", "--failures", "0")["tier"] == "standard"
assert query("--dial", "medium", "--role", "builder", "--failures", "1")["tier"] == "standard"
assert query("--dial", "medium", "--role", "builder", "--failures", "2")["tier"] == "top"

# Tool-specific flags: agy never gets Claude-only names; claude gets sonnet then opus.
agy0 = subprocess.check_output([budget, "--dial", "large", "--role", "reviewer", "--failures", "0", "--tool", "agy", "--format", "flags"], text=True)
assert "--effort medium" in agy0
for bad in ("sonnet", "opus", "haiku"):
    assert bad not in agy0, f"agy received Claude model {bad}"

cl0 = subprocess.check_output([budget, "--dial", "medium", "--role", "reviewer", "--failures", "1", "--tool", "claude", "--format", "flags"], text=True)
assert "--effort low" in cl0 and "--model sonnet" in cl0

cl2 = subprocess.check_output([budget, "--dial", "medium", "--role", "reviewer", "--failures", "2", "--tool", "claude", "--format", "flags"], text=True)
assert "--model opus" in cl2
PY
[ $? -eq 0 ] || exit 1

# Verify reviewer/review passes computed --effort flag to stand-in reviewer.
. checks/helpers/review-demo.sh
fake_reviewers
cat > "$fakebin/agy" <<EOF
#!/usr/bin/env bash
echo "ARGV: \$*" >> "\$FAKE_LOG"
prompt="\${*: -1}"
angle=\$(printf '%s\n' "\$prompt" | sed -n 's/^Angle: //p' | head -n 1)
echo "agy \$angle" >> "\$FAKE_LOG"
echo "No findings."
exit 0
EOF
chmod +x "$fakebin/agy"

d=$tmp/demo
make_demo "$d"
sed -i '' 's/a + b;/a - b;/' "$d/web/app.js"
commit_change "$d"
out=$(cd "$d" && REINS_BUDGET=large "$skill/review" plans/demo/plan.md 2>&1) || fail "review with REINS_BUDGET=large failed: $out"
grep -q -- '--effort medium' "$FAKE_LOG" || fail "review did not pass --effort medium under REINS_BUDGET=large"
exit 0
