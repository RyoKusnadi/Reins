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

# Verify all 6 connectors deny a write to the locked check via their real stdin JSON interface.
import subprocess
target_file = str(job / "checks/demo-done.sh")
connector_cases = [
    ("antigravity.py", {"toolCall": {"name": "write_file", "args": {"Path": target_file, "Cwd": str(job)}}},
     lambda r: json.loads(r.stdout).get("decision") == "deny"),
    ("claude_code.py", {"tool_name": "Edit", "tool_input": {"file_path": target_file}, "cwd": str(job)},
     lambda r: r.returncode == 2),
    ("codex.py", {"tool_name": "apply_patch", "tool_input": {"command": f"*** Update File: {target_file}\n@@\n-exit 0\n+exit 1\n"}, "cwd": str(job)},
     lambda r: r.returncode == 2),
    ("copilot.py", {"toolName": "edit", "toolArgs": {"path": target_file}, "cwd": str(job)},
     lambda r: json.loads(r.stdout).get("permissionDecision") == "deny"),
    ("cursor.py", {"hook_event_name": "preToolUse", "tool_name": "Write", "tool_input": {"file_path": target_file}, "cwd": str(job)},
     lambda r: json.loads(r.stdout).get("permission") == "deny"),
    ("opencode.py", {"tool": "write", "args": {"filePath": target_file}, "directory": str(job)},
     lambda r: bool(json.loads(r.stdout).get("deny"))),
]
for script_name, payload, is_denied in connector_cases:
    script_path = main / "tripwires/connectors" / script_name
    proc = subprocess.run([sys.executable, str(script_path)], input=json.dumps(payload), capture_output=True, text=True)
    if not is_denied(proc):
        print(f"connector {script_name} did not deny locked check write: rc={proc.returncode} out={proc.stdout!r} err={proc.stderr!r}")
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
