#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
run_job="$root/.agents/skills/autopilot/run-job"
[ -x "$run_job" ] || { echo "missing autopilot/run-job"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/home/.ssh"
printf 'secret\n' > "$tmp/home/.ssh/id_test"
cat > "$tmp/bin/gitleaks" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$tmp/bin/claude" <<'SH'
#!/usr/bin/env bash
echo "claude $*" >> "$FAKE_LOG"
printf 'def val():\n    return 42\n' > val.py
git -c commit.gpgsign=false add val.py
git -c commit.gpgsign=false commit -q -m "set val"
printf '{"result":"ok","usage":{"input_tokens":50,"output_tokens":20}}\n'
SH
cat > "$tmp/bin/agy" <<'SH'
#!/usr/bin/env bash
printf 'Clean review.\n'
SH
chmod +x "$tmp/bin/gitleaks" "$tmp/bin/claude" "$tmp/bin/agy"

repo="$tmp/repo"
mkdir -p "$repo/.agents/skills" "$repo/checks" "$repo/plans/demo" "$repo/memory"
cp -R "$root/.agents/skills/." "$repo/.agents/skills/"
if [ -d "$root/tripwires" ]; then
  mkdir -p "$repo/tripwires"
  cp -R "$root/tripwires/." "$repo/tripwires/"
fi
printf 'checks/last.log\n.reins/\n' > "$repo/.gitignore"
printf 'def val():\n    return 1\n' > "$repo/val.py"
printf '#!/usr/bin/env bash\npython3 -c "import val; assert val.val() == 42"\n' > "$repo/checks/demo.sh"
printf '#!/usr/bin/env bash\nbash checks/demo.sh\n' > "$repo/checks/run"
chmod +x "$repo/checks/demo.sh" "$repo/checks/run"
cat > "$repo/plans/demo/plan.md" <<'PLAN'
# Plan: demo
## Ask
Set val.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | val is 42 | `checks/demo.sh` |
## Rules that always hold
- Stay on job branch.
## TLA+ check
Not needed.
## Steps
1. Set val to 42.
## Risk
Low. Demo only.
## Areas it touches
`val.py`
## Needs your yes
- Zero new add-ons.
PLAN
printf '# Lessons\n' > "$repo/memory/lessons.md"

git -C "$repo" init -q -b main
git -C "$repo" config user.email "test@example.com"
git -C "$repo" config user.name "Tester"
git -C "$repo" -c commit.gpgsign=false add -A
git -C "$repo" -c commit.gpgsign=false commit -q -m "base"
git -C "$repo" worktree add -q "$repo/.reins/jobs/demo" -b job/demo

mkdir -p "$repo/.reins/jobs/demo/.reins/test"
fake_log="$repo/.reins/jobs/demo/.reins/test/fake.log"
if PATH="$tmp/bin:$PATH" HOME="$tmp/home" REINS_MAIN="$repo" FAKE_LOG="$fake_log" "$repo/.agents/skills/autopilot/run-job" --repo "$repo" --tool claude demo >/dev/null 2>&1; then
  echo "run-job ran without a human plan lock"
  exit 1
fi
[ ! -s "$fake_log" ] || { echo "run-job called AI without lock"; exit 1; }

REINS_HANDS_ON=1 REINS_MAIN="$repo" "$repo/.agents/skills/gates/lock-job" --repo "$repo" --job demo "$repo/plans/demo/plan.md" >/dev/null
main_before=$(git -C "$repo" rev-parse main)
PATH="$tmp/bin:$PATH" HOME="$tmp/home" REINS_MAIN="$repo" FAKE_LOG="$fake_log" "$repo/.agents/skills/autopilot/run-job" --repo "$repo" --tool claude demo >/dev/null
main_after=$(git -C "$repo" rev-parse main)
[ "$main_before" = "$main_after" ] || { echo "Speed 1 moved main"; exit 1; }
python3 - "$repo/.reins/state/demo.json" "$repo/.reins/runtime/demo/heartbeat.json" "$repo/plans/demo/report.md" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"] == "verified", st
hb = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert hb["stage"] == "verified", hb
assert "git merge" in pathlib.Path(sys.argv[3]).read_text()
PY
exit 0
