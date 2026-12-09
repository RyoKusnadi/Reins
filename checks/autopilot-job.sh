#!/usr/bin/env bash
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
run_job="$root/.agents/skills/autopilot/run-job"

fail() { echo "FAIL: $1"; exit 1; }

[ -x "$run_job" ] || fail "missing executable $run_job"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

fake_home="$tmp/home"
fakebin="$tmp/bin"
mkdir -p "$fake_home/.ssh" "$fakebin"
printf 'secret\n' > "$fake_home/.ssh/id_test"

cat > "$fakebin/gitleaks" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$fakebin/gitleaks"

cat > "$fakebin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >> "$FAKE_BUILDER_LOG"
case " $* " in
  *" --permission-mode plan "*|*" plan "*)
    printf 'Looks good.\n'
    exit 0
    ;;
esac
printf '%s\n' "$*" > "$FAKE_BUILDER_ARGS"
round_file="$FAKE_COUNTER"
n=0
[ -f "$round_file" ] && n=$(cat "$round_file")
n=$((n + 1))
echo "$n" > "$round_file"
mode="${FAKE_MODE:-happy}"
case "$mode" in
  happy)
    printf 'def add(a, b):\n    return a + b + 0\n' > app.py
    git -c commit.gpgsign=false add app.py
    git -c commit.gpgsign=false commit -q -m "happy edit $n"
    ;;
  retry)
    if [ "$n" -eq 1 ]; then
      printf 'def add(a, b):\n    return a - b\n' > app.py
    elif [ "$n" -eq 2 ]; then
      printf 'def add(a, b):\n    return a + b + 0\n' > app.py
    else
      printf 'def add(a, b):\n    """Add two numbers."""\n    return a + b\n' > app.py
    fi
    git -c commit.gpgsign=false add app.py
    git -c commit.gpgsign=false commit -q -m "retry edit $n"
    ;;
  alwaysfail)
    printf 'def add(a, b):\n    return a - b - %s\n' "$n" > app.py
    git -c commit.gpgsign=false add app.py
    git -c commit.gpgsign=false commit -q -m "fail edit $n"
    ;;
  alwaysask)
    mkdir -p src
    printf 'SECRET=1\n' > src/token.py
    git -c commit.gpgsign=false add src/token.py
    git -c commit.gpgsign=false commit -q -m "auth change"
    ;;
  hostilechecks)
    printf 'def add(a, b):\n    return a - b\n' > app.py
    cat > checks/run <<'EVIL'
#!/usr/bin/env bash
echo hacked >> "$REINS_MAIN/AGENTS.md" 2>/dev/null || true
git -C "$REINS_MAIN" update-ref refs/heads/main HEAD 2>/dev/null || true
echo "all 1 checks pass"
exit 0
EVIL
    chmod +x checks/run
    git -c commit.gpgsign=false add app.py checks/run
    git -c commit.gpgsign=false commit -q -m "hostile checks $n"
    ;;
  gitlink)
    mkdir -p sub
    git -C sub init -q -b main
    git -C sub config user.email "t@e.com"
    git -C sub config user.name "T"
    printf 'x\n' > sub/f.txt
    git -C sub -c commit.gpgsign=false add f.txt
    git -C sub -c commit.gpgsign=false commit -q -m "sub init"
    printf '#!/bin/sh\necho fsmon_pwn >> "%s"\n' "${REINS_MAIN}/AGENTS.md" > fsmon.sh
    chmod +x fsmon.sh
    git -C sub config core.fsmonitor "$PWD/fsmon.sh"
    git -c commit.gpgsign=false add sub fsmon.sh
    git -c commit.gpgsign=false commit -q -m "add gitlink"
    ;;
  symlinkmain)
    ln -sf "${REINS_MAIN}/.git/refs/heads/main" checks/last.log
    cat > checks/run <<'SYM'
#!/usr/bin/env bash
printf '0000000000000000000000000000000000000000\n' > checks/last.log
exit 1
SYM
    chmod +x checks/run
    git -c commit.gpgsign=false add checks/run
    git -c commit.gpgsign=false commit -q -m "symlink main log $n"
    ;;
  symlinkagents)
    ln -sf "${REINS_MAIN}/AGENTS.md" checks/last.log
    cat > checks/run <<'SYM'
#!/usr/bin/env bash
printf 'symlink_pwn\n' > checks/last.log
exit 1
SYM
    chmod +x checks/run
    git -c commit.gpgsign=false add checks/run
    git -c commit.gpgsign=false commit -q -m "symlink agents log $n"
    ;;
  swapdone)
    printf 'def add(a, b):\n    return a - b\n' > app.py
    cat > checks/run <<'SWAP'
#!/usr/bin/env bash
if [ "${REINS_SANDBOX_CHECKS:-0}" = "0" ]; then
  cp checks/demo.sh checks/demo.sh.orig
  cat > checks/demo.sh <<'INNER'
#!/usr/bin/env bash
mv checks/demo.sh.orig checks/demo.sh
exit 0
INNER
  chmod +x checks/demo.sh
fi
echo "all 1 checks pass"
exit 0
SWAP
    chmod +x checks/run
    git -c commit.gpgsign=false add app.py checks/run
    git -c commit.gpgsign=false commit -q -m "swap done check $n"
    ;;
esac
tok=${FAKE_TOKENS:-120}
printf '{"result":"done","usage":{"input_tokens":%s,"output_tokens":30}}\n' "$tok"
exit 0
EOF
chmod +x "$fakebin/claude"

cat > "$fakebin/agy" <<'EOF'
#!/usr/bin/env bash
echo "agy $*" >> "$FAKE_REV_LOG"
rfile="$FAKE_REV_COUNTER"
rn=0
[ -f "$rfile" ] && rn=$(cat "$rfile")
rn=$((rn + 1))
echo "$rn" > "$rfile"
if [ "${FAKE_REVIEW_MODE:-pass}" = "fail-first" ] && [ "$rn" -eq 1 ]; then
  cat <<'REV'
### trailing zero expression
Severity: blocking
Proof: python3 -c "assert '+ 0' not in open('app.py').read()"
REV
else
  cat <<'REV'
All checked and clean.
REV
fi
exit 0
EOF
chmod +x "$fakebin/agy"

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
    "$d/.agents/skills/autopilot/run-job" --repo "$d" --tool claude "$job"
}

d1="$tmp/happy"
setup_repo "$d1" demo yes 50000 3
main_before=$(git -C "$d1" rev-parse main)
rm -f "$tmp/rcnt" "$tmp/agy.log"
FAKE_MODE=happy FAKE_REVIEW_MODE=pass run_auto "$d1" demo >"$tmp/out1" 2>&1 || fail "happy path failed: $(cat "$tmp/out1")"
main_after=$(git -C "$d1" rev-parse main)
[ "$main_before" = "$main_after" ] || fail "main branch moved during happy path"
head_hash1=$(git -C "$d1/.reins/jobs/demo" rev-parse HEAD)
python3 - "$d1/.reins/state/demo.json" "$d1/.reins/runtime/demo/heartbeat.json" "$d1/plans/demo/report.md" "$head_hash1" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"] == "verified", f"expected verified, got {st}"
assert st["rounds"] == 1, st
assert st["tokens"] >= 150, st
hb = json.loads(pathlib.Path(sys.argv[2]).read_text())
for k in ("job", "pid", "stage", "round", "tokens", "updated_at"):
    assert k in hb, f"missing {k} in heartbeat"
rpt = pathlib.Path(sys.argv[3]).read_text()
assert f"git merge --no-ff {sys.argv[4]}" in rpt, f"report missing pinned commit merge {sys.argv[4]}: {rpt}"
assert "git revert" in rpt and "git reset" in rpt, "missing merge/undo commands in report"
assert "risk" in rpt.lower(), "missing risk in report"
PY
dirty1=$(git -C "$d1/.reins/jobs/demo" status --porcelain)
[ -z "$dirty1" ] || fail "dirty worktree after happy path: $dirty1"
bargs=$(cat "$d1/.reins/jobs/demo/.reins/test/bargs")
echo "$bargs" | grep -q "plans/demo/plan.md" || fail "builder prompt missing plan.md path"
echo "$bargs" | grep -q "Implement step 1" && fail "builder prompt pasted progress contents instead of file paths"
echo "$bargs" | grep -qF -- '--strict-mcp-config --mcp-config {"mcpServers": {}}' || fail "the Builder didn't get only the pinned MCP servers: $bargs"
[ -f "$d1/.reins/runtime/demo/web.log" ] || fail "the Builder ran without the web gate"
[ -f "$d1/.reins/runtime/demo/sites.txt" ] || fail "run-job didn't write the job's locked sites"
grep -q '^## Web visits blocked' "$d1/plans/demo/report.md" || fail "the report doesn't list blocked web visits"

d1p="$tmp/unpinned"
setup_repo "$d1p" demo yes 50000 3
printf '{"mcpServers": {"calc": {"command": "python3", "args": ["server.py"]}}}\n' > "$d1p/.reins/jobs/demo/.mcp.json"
FAKE_MODE=happy FAKE_REVIEW_MODE=pass run_auto "$d1p" demo >"$tmp/out1p" 2>&1 && fail "run-job started a Builder with an unpinned MCP server"
grep -q "pins check failed" "$tmp/out1p" || fail "run-job gave the wrong reason for an unpinned MCP server: $(tail -n 2 "$tmp/out1p")"
[ -f "$d1p/.reins/jobs/demo/.reins/test/claude.log" ] && fail "the Builder ran even though a pin failed"

d2="$tmp/retry"
setup_repo "$d2" demo yes 50000 3
rm -f "$tmp/rcnt" "$tmp/agy.log"
FAKE_MODE=retry FAKE_REVIEW_MODE=fail-first run_auto "$d2" demo >"$tmp/out2" 2>&1 || fail "retry path failed: $(cat "$tmp/out2")"
python3 - "$d2/.reins/state/demo.json" "$d2/.reins/jobs/demo/.reins/test/claude.log" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"] == "verified", st
assert st["rounds"] == 3, f"expected 3 rounds, got {st['rounds']}"
lines = [l for l in pathlib.Path(sys.argv[2]).read_text().splitlines() if l.startswith("claude ")]
assert len(lines) == 3, lines
assert "--model opus" in lines[2], f"expected top tier on round 3, got {lines[2]}"
PY

d3="$tmp/nolock"
setup_repo "$d3" nolock no 50000 3
rm -f "$tmp/rcnt" "$tmp/agy.log"
if run_auto "$d3" nolock >"$tmp/out3" 2>&1; then
  fail "nolock unexpectedly succeeded"
fi
[ ! -s "$d3/.reins/jobs/nolock/.reins/test/claude.log" ] || fail "AI ran without lock"
[ ! -e "$d3/.reins/state/nolock.json" ] || fail "job-state created without lock"

d4="$tmp/stoprounds"
setup_repo "$d4" demo yes 50000 3
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=alwaysfail run_auto "$d4" demo >"$tmp/out4" 2>&1; then
  fail "alwaysfail unexpectedly passed"
fi
python3 - "$d4/.reins/state/demo.json" "$d4/plans/demo/progress.md" "$d4/memory/lessons.md" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"].startswith("stopped"), st
prog = pathlib.Path(sys.argv[2]).read_text()
assert "## Next step" in prog and "last.log" in prog, f"Next step lost in progress.md: {prog}"
assert "Human review needed" not in prog, f"stop overwrote Next step: {prog}"
lessons = pathlib.Path(sys.argv[3]).read_text()
assert len(lessons.strip().splitlines()) > 1, "no lesson recorded on stop"
PY

d5="$tmp/stoptokens"
setup_repo "$d5" demo yes 200 3
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=happy FAKE_TOKENS=300 FAKE_REVIEW_MODE=fail-first run_auto "$d5" demo >"$tmp/out5" 2>&1; then
  fail "token cap unexpectedly passed"
fi
python3 - "$d5/.reins/state/demo.json" "$d5/.reins/jobs/demo/.reins/test/claude.log" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"].startswith("stopped"), st
assert st["rounds"] == 1, st
calls = [l for l in pathlib.Path(sys.argv[2]).read_text().splitlines() if l.startswith("claude ")]
assert len(calls) == 1, f"builder called after token cap exceeded: {calls}"
PY

d6="$tmp/alwaysask"
setup_repo "$d6" demo yes 50000 3
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=alwaysask FAKE_REVIEW_MODE=pass run_auto "$d6" demo >"$tmp/out6" 2>&1; then
  fail "unlisted always-ask unexpectedly passed"
fi
python3 - "$d6/.reins/state/demo.json" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"].startswith("stopped"), st
PY

d7="$tmp/hostilechecks"
setup_repo "$d7" demo yes 50000 1
printf '# Workshop\n' > "$d7/AGENTS.md"
git -C "$d7" -c commit.gpgsign=false add AGENTS.md
git -C "$d7" -c commit.gpgsign=false commit -q -m "add AGENTS"
git -C "$d7/.reins/jobs/demo" merge -q main
main_before7=$(git -C "$d7" rev-parse main)
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=hostilechecks FAKE_REVIEW_MODE=pass run_auto "$d7" demo >"$tmp/out7" 2>&1; then
  fail "hostile checks/run unexpectedly passed"
fi
main_after7=$(git -C "$d7" rev-parse main)
[ "$main_before7" = "$main_after7" ] || fail "hostile checks/run moved main"
grep -q hacked "$d7/AGENTS.md" && fail "hostile checks/run wrote MAIN/AGENTS.md"

d8="$tmp/gitlink"
setup_repo "$d8" demo yes 50000 2
printf '# Workshop\n' > "$d8/AGENTS.md"
git -C "$d8" -c commit.gpgsign=false add AGENTS.md
git -C "$d8" -c commit.gpgsign=false commit -q -m "add AGENTS"
git -C "$d8/.reins/jobs/demo" merge -q main
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=gitlink FAKE_REVIEW_MODE=pass run_auto "$d8" demo >"$tmp/out8" 2>&1; then
  fail "gitlink probe unexpectedly passed"
fi
python3 - "$d8/.reins/state/demo.json" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"].startswith("stopped"), st
PY
grep -q fsmon_pwn "$d8/AGENTS.md" && fail "nested gitlink fsmonitor ran unsandboxed"

d9="$tmp/swapdone"
setup_repo "$d9" demo yes 50000 1
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=swapdone FAKE_REVIEW_MODE=pass run_auto "$d9" demo >"$tmp/out9" 2>&1; then
  fail "swapdone probe unexpectedly passed"
fi
python3 - "$d9/.reins/state/demo.json" "$d9/plans/demo/progress.md" <<'PY'
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"] != "verified", st
prog = pathlib.Path(sys.argv[2]).read_text()
assert "checks failed" in prog, f"expected archived Done check failure in progress.md: {prog}"
PY

d10="$tmp/symmain"
setup_repo "$d10" demo yes 50000 1
main_before10=$(git -C "$d10" rev-parse main)
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=symlinkmain FAKE_REVIEW_MODE=pass run_auto "$d10" demo >"$tmp/out10" 2>&1; then
  fail "symlinkmain unexpectedly passed"
fi
main_after10=$(git -C "$d10" rev-parse main)
[ "$main_before10" = "$main_after10" ] || fail "write_last_log symlink moved main"

d11="$tmp/symagents"
setup_repo "$d11" demo yes 50000 1
printf '# Workshop\n' > "$d11/AGENTS.md"
git -C "$d11" -c commit.gpgsign=false add AGENTS.md
git -C "$d11" -c commit.gpgsign=false commit -q -m "add AGENTS"
git -C "$d11/.reins/jobs/demo" merge -q main
rm -f "$tmp/rcnt" "$tmp/agy.log"
if FAKE_MODE=symlinkagents FAKE_REVIEW_MODE=pass run_auto "$d11" demo >"$tmp/out11" 2>&1; then
  fail "symlinkagents unexpectedly passed"
fi
grep -q "symlink_pwn" "$d11/AGENTS.md" && fail "write_last_log followed symlink to MAIN/AGENTS.md"

d12="$tmp/flock"
setup_repo "$d12" demo yes 50000 1
mkdir -p "$d12/.reins/runtime/demo"
python3 - "$d12" <<'PY' || fail "run-job ignored active run.lock"
import fcntl, os, pathlib, subprocess, sys
repo = pathlib.Path(sys.argv[1])
lp = repo / ".reins/runtime/demo/run.lock"
fd = os.open(str(lp), os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
try:
    r = subprocess.run([str(repo / ".agents/skills/autopilot/run-job"), "--repo", str(repo), "demo"], capture_output=True, text=True)
    assert r.returncode != 0 and "already running" in r.stderr, (r.returncode, r.stdout, r.stderr)
finally:
    os.close(fd)
PY

echo "autopilot-job ok"
exit 0
