#!/usr/bin/env bash
# Shared by autopilot checks: a demo repo with a locked job, and run-job with fake tools.
# The caller sets root, tmp, fakebin, fake_home and fail().

setup_repo() {
  local d=$1 job=$2 lock_it=${3:-yes} max_tok=${4:-50000} max_rounds=${5:-3}
  rm -rf "$d"
  mkdir -p "$d/.agents/skills" "$d/tripwires" "$d/checks" "$d/plans/$job" "$d/memory"
  cp -R "$root/.agents/skills/." "$d/.agents/skills/"
  cp -R "$root/tripwires/." "$d/tripwires/"
  printf 'checks/last.log\n.reins/\n' > "$d/.gitignore"
  printf 'def add(a, b):\n    return a + b\n' > "$d/app.py"
  cat > "$d/checks/demo.sh" <<'SH'
#!/usr/bin/env bash
python3 -c "import app; assert app.add(2, 3) == 5" > checks/last.log 2>&1 || { echo "FAIL: app.add failed (see checks/last.log)"; exit 1; }
SH
  cat > "$d/checks/run" <<'SH'
#!/usr/bin/env bash
bash checks/demo.sh || exit 1
echo "all 1 checks pass"
SH
  chmod +x "$d/checks/demo.sh" "$d/checks/run"
  cat > "$d/plans/$job/plan.md" <<PLAN
# Plan: $job

Approved by human.

## Ask

Adjust app cleanly.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Add works | \`checks/demo.sh\` |

## Rules that always hold

- Stay in scope.

## TLA+ check

Not needed.

## Steps

1. Update app.

## Risk

Low. Demo change.

## Areas it touches

\`app.py\`

## Needs your yes

- Zero new add-ons.
PLAN
  printf '# Progress: %s\n\n## Done so far\n- Locked.\n\n## Next step\nImplement step 1 in app.py.\n' "$job" > "$d/plans/$job/progress.md"
  printf '# Lessons\n' > "$d/memory/lessons.md"

  git -C "$d" init -q -b main
  git -C "$d" config user.email "test@example.com"
  git -C "$d" config user.name "Tester"
  git -C "$d" -c commit.gpgsign=false add -A
  git -C "$d" -c commit.gpgsign=false commit -q -m "base"

  if [ "$lock_it" = "yes" ]; then
    REINS_HANDS_ON=1 REINS_MAIN="$d" "$d/.agents/skills/gates/lock-job" --repo "$d" --job "$job" "$d/plans/$job/plan.md" >/dev/null || fail "lock-job failed"
    python3 - "$d/.reins/locks/$job.json" "$max_rounds" "$max_tok" <<'PY'
import json, sys
p = sys.argv[1]
data = json.loads(open(p).read())
data["caps"] = {"max_rounds": int(sys.argv[2]), "max_seconds": 3600, "max_tokens": int(sys.argv[3])}
open(p, "w").write(json.dumps(data, indent=2) + "\n")
PY
  fi
  git -C "$d" worktree add -q "$d/.reins/jobs/$job" -b "job/$job"
  mkdir -p "$d/.reins/jobs/$job/.reins/test"
}

run_auto() {
  local d=$1 job=$2
  local tdir="$d/.reins/jobs/$job/.reins/test"
  mkdir -p "$tdir"
  PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$d" \
    FAKE_BUILDER_LOG="$tdir/claude.log" FAKE_REV_LOG="$tmp/agy.log" \
    FAKE_COUNTER="$tdir/cnt" FAKE_REV_COUNTER="$tmp/rcnt" \
    FAKE_BUILDER_ARGS="$tdir/bargs" FAKE_JOB="$job" \
    "$d/.agents/skills/autopilot/run-job" --repo "$d" --tool "${FAKE_TOOL:-claude}" "$job"
}
