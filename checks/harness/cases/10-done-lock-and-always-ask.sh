#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
lock_job="$root/.agents/skills/gates/lock-job"
[ -x "$lock_job" ] || { echo "missing lock-job"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/checks" "$tmp/plans/demo"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/checks/demo.sh"
chmod +x "$tmp/checks/demo.sh"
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
Low. Demo only.
## Areas it touches
`src/`
## Needs your yes
- Zero new external add-ons.
EOF

if REINS_MAIN="$tmp" "$lock_job" "$tmp/plans/demo/plan.md" >/dev/null 2>&1; then
  echo "lock-job ran without REINS_HANDS_ON=1"
  exit 1
fi

REINS_HANDS_ON=1 REINS_MAIN="$tmp" "$lock_job" --repo "$tmp" "$tmp/plans/demo/plan.md" >/dev/null
python3 - "$tmp/.reins/locks/demo.json" <<'PY'
import json, sys
lock = json.loads(open(sys.argv[1]).read())
assert not lock.get("allowed_always_ask"), f"negated prose unlocked {lock.get('allowed_always_ask')}"
assert "risk_hash" in lock
PY

sed -i '' 's/Low. Demo only./Low. Added auth note./' "$tmp/plans/demo/plan.md"
if REINS_MAIN="$tmp" "$lock_job" --repo "$tmp" --verify "$tmp/plans/demo/plan.md" >/dev/null 2>&1; then
  echo "lock-job --verify missed Risk text drift"
  exit 1
fi

if [ -f "$root/tripwires/locks.py" ]; then
  python3 - "$root" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
sys.path.insert(0, str(root / "tripwires"))
import locks
assert locks.always_ask_category("migrations/001.sql", "writing") == "database"
assert locks.always_ask_category("src/token.py", "writing") == "auth"
assert locks.always_ask_category("src/session.py", "writing") is None
assert locks.always_ask_category(".agents/skills/memory/ask-session", "writing") is None
PY
fi
exit 0
