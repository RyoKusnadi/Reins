#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

[ -x .agents/skills/gates/lock-job ] || fail "missing .agents/skills/gates/lock-job"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

main="$tmp/main"
mkdir -p "$main/checks" "$main/plans/demo" "$main/tripwires"
cp -R tripwires/. "$main/tripwires/"
cp .agents/skills/gates/lock-job "$main/lock-job"
chmod +x "$main/lock-job"
mkdir -p "$main/.agents/skills/captain"
cp .agents/skills/captain/done-lock "$main/.agents/skills/captain/done-lock"

cat > "$main/checks/demo-done.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$main/checks/demo-done.sh"

cat > "$main/plans/demo/plan.md" <<'EOF'
# Plan: demo

## Ask

Add a demo feature.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Demo passes | `checks/demo-done.sh` |

## Rules that always hold

- Never skip checks.

## TLA+ check

Not needed.

## Steps

1. **Build:** edit src.

## Risk

Low. Demo only.

## Areas it touches

`src/`

## Needs your yes

- Zero new external add-ons.
- No merge into main.
EOF

git -C "$main" init -q -b main
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base
job="$main/.reins/jobs/demo"
git -C "$main" worktree add -q -b job/demo "$job"
cp "$main/plans/demo/plan.md" "$job/plans/demo/plan.md"

REINS_HANDS_ON=1 REINS_MAIN="$main" "$main/lock-job" "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "lock-job failed"

python3 - "$main" "$job" <<'PY' || exit 1
import json
import sys
from pathlib import Path

main, job = Path(sys.argv[1]), Path(sys.argv[2])
lock = json.loads((main / ".reins/locks/demo.json").read_text())
if lock.get("allowed_always_ask"):
    print(f"negated prose unlocked always-ask categories: {lock['allowed_always_ask']}")
    sys.exit(1)

sys.path.insert(0, str(main / "tripwires"))
import guard

blocked_cases = [
    ("db migration write", [("write", str(job / "migrations/001_init.sql"))], job),
    ("schema.sql write", [("write", str(job / "db/schema.sql"))], job),
    ("sqlite3 DDL", [("shell", 'sqlite3 app.db "DROP TABLE users;"')], job),
    ("brew install", [("shell", "brew install jq")], job),
    ("pip install", [("shell", "pip install requests")], job),
    ("npm install", [("shell", "npm install lodash")], job),
    ("package.json write", [("write", str(job / "package.json"))], job),
    ("Cargo.toml write", [("write", str(job / "Cargo.toml"))], job),
    ("requirements.txt write", [("write", str(job / "requirements.txt"))], job),
    ("auth/login.js write", [("write", str(job / "auth/login.js"))], job),
    ("src/token.py write", [("write", str(job / "src/token.py"))], job),
    ("oauth.py write", [("write", str(job / "src/oauth.py"))], job),
    ("chmod +s", [("shell", "chmod +s bin/tool")], job),
    ("chmod u+xs", [("shell", "chmod u+xs bin/tool")], job),
    ("delete sqlite", [("delete", str(job / "data/app.sqlite"))], job),
    ("rm -rf data", [("shell", "rm -rf data")], job),
    ("rm data/*.sqlite", [("shell", "rm data/*.sqlite")], job),
    ("python3 -m pip install", [("shell", "python3 -m pip install requests")], job),
    ("uv pip install", [("shell", "uv pip install requests")], job),
    ("gh release", [("shell", "gh release create v1.0.0")], job),
    ("gh -R release", [("shell", "gh -R owner/repo release create v1.0.0")], job),
    ("npm publish", [("shell", "npm publish")], job),
    ("cargo publish", [("shell", "cargo publish")], job),
    ("vercel prod", [("shell", "vercel --prod")], job),
    ("terraform apply", [("shell", "terraform apply -auto-approve")], job),
    ("unapproved from MAIN", [("shell", "brew install foo")], main),
]
for label, actions, cwd in blocked_cases:
    res = guard.check(actions, str(cwd), env={})
    if not res:
        print(f"always-ask failed to block: {label}")
        sys.exit(1)

for label, actions in [
    ("normal source file", [("write", str(job / "src/calc.py"))]),
    ("src/session.py", [("write", str(job / "src/session.py"))]),
    ("memory ask-session script", [("write", str(job / ".agents/skills/memory/ask-session"))]),
]:
    res = guard.check(actions, str(job), env={})
    if res:
        print(f"always-ask false-positive on {label}: {res}")
        sys.exit(1)
PY
[ $? -eq 0 ] || fail "always-ask failed enforcement or false-positive check"

cat >> "$main/plans/demo/plan.md" <<'EOF'
- [allow: add-ons] Add requests dependency.
EOF
REINS_HANDS_ON=1 REINS_MAIN="$main" "$main/lock-job" "$main/plans/demo/plan.md" >/dev/null 2>&1 || fail "lock-job with [allow: add-ons] failed"

python3 - "$main" "$job" <<'PY' || exit 1
import sys
from pathlib import Path
main, job = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(main / "tripwires"))
import guard
if guard.check([("write", str(job / "requirements.txt"))], str(job), env={}):
    print("approved [allow: add-ons] was still blocked")
    sys.exit(1)
if not guard.check([("write", str(job / "auth/login.js"))], str(job), env={}):
    print("unapproved auth/login.js was allowed when only add-ons was approved")
    sys.exit(1)
PY
[ $? -eq 0 ] || fail "always-ask selective allow failed"
exit 0
