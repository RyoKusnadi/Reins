#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

[ -x .agents/skills/gates/lock-job ] || fail "missing .agents/skills/gates/lock-job"

tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

main="$tmp/main"
mkdir -p "$main/checks" "$main/plans/demo" "$main/tripwires"
cp -R tripwires/. "$main/tripwires/"
cp .agents/skills/gates/lock-job "$main/lock-job"
chmod +x "$main/lock-job"

cat > "$main/checks/demo-done.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$main/checks/demo-done.sh"

cat > "$main/plans/demo/plan.md" <<'EOF'
# Plan: demo

## Ask

Add a demo helper.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Demo helper passes | `checks/demo-done.sh` |

## Rules that always hold

- Demo never breaks.

## TLA+ check

Not needed.

## Steps

1. **Build:** add helper.

## Risk

Low. Demo only.

## Areas it touches

`src/`

## Needs your yes

- None.
EOF

git -C "$main" init -q -b main
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base
job="$main/.reins/jobs/demo"
git -C "$main" worktree add -q -b job/demo "$job"
cp "$main/plans/demo/plan.md" "$job/plans/demo/plan.md"

# lock-job must refuse without REINS_HANDS_ON=1.
REINS_MAIN="$main" "$main/lock-job" "$main/plans/demo/plan.md" >/dev/null 2>&1 && fail "lock-job succeeded without REINS_HANDS_ON=1"

# Human locks the plan.
REINS_HANDS_ON=1 REINS_MAIN="$main" "$main/lock-job" "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "lock-job failed with REINS_HANDS_ON=1"
[ -f "$main/.reins/locks/demo.json" ] || fail "lock-job did not create .reins/locks/demo.json"

python3 - "$main" "$job" <<'PY' || exit 1
import json
import sys
from pathlib import Path

main = Path(sys.argv[1])
job = Path(sys.argv[2])
sys.path.insert(0, str(main / "tripwires"))
import guard

def must_block(actions, cwd, label, hands_on=False):
    env = {"REINS_HANDS_ON": "1"} if hands_on else {}
    res = guard.check(actions, str(cwd), env=env)
    if not res:
        print(f"done-lock allowed {label}")
        sys.exit(1)

def must_pass(actions, cwd, label, hands_on=False):
    env = {"REINS_HANDS_ON": "1"} if hands_on else {}
    res = guard.check(actions, str(cwd), env=env)
    if res:
        print(f"done-lock blocked {label}: {res}")
        sys.exit(1)

# Direct write/delete, shell redirect, inline Python relative open, write from MAIN, git checkout/apply, lock tamper.
must_block([("write", str(job / "checks/demo-done.sh"))], job, "direct write to locked check")
must_block([("delete", str(job / "checks/demo-done.sh"))], job, "direct delete of locked check")
must_block([("shell", "echo hacked > checks/demo-done.sh")], job, "shell redirect to locked check")
must_block([("shell", "python3 -c \"open('checks/demo-done.sh','w').write('x')\"")], job, "inline python relative open on locked check")
must_block([("write", str(job / "checks/demo-done.sh"))], main, "write to job locked check from MAIN")
must_block([("shell", "git checkout -- checks/demo-done.sh")], job, "git checkout on locked check")
must_block([("write", str(main / ".reins/locks/demo.json"))], job, "tampering with lock file from job copy")
must_block([("shell", f"rm -f {main}/.reins/locks/demo.json")], job, "deleting lock file from job copy")

# Unlocked file in the same job copy is allowed, and REINS_HANDS_ON=1 allows editing locked check.
must_pass([("write", str(job / "src/helper.py"))], job, "writing normal job file")
must_pass([("write", str(job / "checks/demo-done.sh"))], job, "writing locked check with REINS_HANDS_ON=1", hands_on=True)

# Verify all 6 connectors deny a write to the locked check.
connectors = str(main / "tripwires/connectors")
sys.path.insert(0, connectors)
import importlib
for name, tool, args in [
    ("antigravity", "write_file", {"Path": str(job / "checks/demo-done.sh")}),
    ("claude_code", "Edit", {"file_path": str(job / "checks/demo-done.sh")}),
    ("codex", "Write", {"file_path": str(job / "checks/demo-done.sh")}),
    ("copilot", "edit", {"path": str(job / "checks/demo-done.sh")}),
    ("cursor", "Write", {"file_path": str(job / "checks/demo-done.sh")}),
    ("opencode", "write", {"filePath": str(job / "checks/demo-done.sh")}),
]:
    mod = importlib.import_module(name)
    # Connectors expose actions() -> guard.check()
    res = guard.check(mod.actions(tool, args), str(job), env={})
    if not res:
        print(f"connector {name} did not deny locked check write")
        sys.exit(1)
PY
[ $? -eq 0 ] || fail "guard.py did not block locked check edits"

# Unlock with REINS_HANDS_ON=1, then editing is allowed.
REINS_HANDS_ON=1 REINS_MAIN="$main" "$main/lock-job" --unlock "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "lock-job --unlock failed"
python3 - "$main" "$job" <<'PY' || exit 1
import sys
from pathlib import Path
main, job = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(main / "tripwires"))
import guard
res = guard.check([("write", str(job / "checks/demo-done.sh"))], str(job), env={})
if res:
    print(f"still blocked after unlock: {res}")
    sys.exit(1)
PY
[ $? -eq 0 ] || fail "unlocked check was still blocked"
exit 0
