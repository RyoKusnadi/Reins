#!/usr/bin/env bash
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
manifest="$root/core/Cargo.toml"
fail() { echo "FAIL: $1"; exit 1; }

[ -f "$manifest" ] || fail "missing $manifest"
cargo build --offline --manifest-path "$manifest" >/dev/null 2>&1 || fail "cargo build failed"
bin="$root/core/target/debug/reins-board"
[ -x "$bin" ] || fail "missing $bin"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

fakebin="$tmp/bin"
fake_home="$tmp/home"
mkdir -p "$fakebin" "$fake_home/.ssh"
printf 'secret\n' > "$fake_home/.ssh/id_test"
cat > "$fakebin/gitleaks" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
echo "claude $*" >> "$PWD/.reins/fake.log"
mode="${FAKE_CLAUDE_MODE:-ok}"
if [ "$mode" = "race" ]; then
  case "$PWD" in
    *-try-1)
      printf 'VAL=0\n' > val.py
      ;;
    *)
      printf 'VAL=42\n' > val.py
      ;;
  esac
else
  slug=$(basename "$PWD" | tr '-' '_')
  printf 'x_%s = 1\n' "$slug" > "work_${slug}.py"
fi
git -c commit.gpgsign=false add -A
git -c commit.gpgsign=false commit -q -m "build"
printf '{"result":"done","usage":{"input_tokens":50,"output_tokens":20}}\n'
SH
cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
echo "All clean."
SH
chmod +x "$fakebin/gitleaks" "$fakebin/claude" "$fakebin/agy"

make_repo() {
  local d=$1
  rm -rf "$d"
  mkdir -p "$d/.agents/skills" "$d/tripwires" "$d/checks" "$d/memory"
  cp -R "$root/.agents/skills/." "$d/.agents/skills/"
  cp -R "$root/tripwires/." "$d/tripwires/"
  printf 'checks/last.log\n.reins/\n__pycache__/\n' > "$d/.gitignore"
  printf 'BASE=1\nVAL=1\n' > "$d/val.py"
  cat > "$d/checks/demo.sh" <<'SH'
#!/usr/bin/env bash
[ ! -f "$PWD/FAIL_MARKER" ] || exit 1
exit 0
SH
  cat > "$d/checks/run" <<'SH'
#!/usr/bin/env bash
bash checks/demo.sh || exit 1
echo "all 1 checks pass"
SH
  chmod +x "$d/checks/demo.sh" "$d/checks/run"
  printf '# Lessons\n' > "$d/memory/lessons.md"
  git -C "$d" init -q -b main
  git -C "$d" config user.email "t@e.com"
  git -C "$d" config user.name "T"
  git -C "$d" config commit.gpgsign false
  git -C "$d" add -A
  git -C "$d" commit -q -m "base"
}

add_and_lock() {
  local d=$1 job=$2 risk=$3 area=$4 manual=${5:-no}
  mkdir -p "$d/plans/$job"
  cat > "$d/plans/$job/plan.md" <<PLAN
# Plan: $job
Approved.
## Ask
Change $job.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Passes | \`checks/demo.sh\` |
## Rules that always hold
- Scope.
## TLA+ check
Not needed.
## Steps
1. Change.
## Risk
$risk. Demo.
## Areas it touches
\`$area\`
## Needs your yes
- Zero add-ons.
PLAN
  printf '# Progress: %s\n\n## Done so far\n- Locked.\n\n## Next step\nImplement.\n' "$job" > "$d/plans/$job/progress.md"
  REINS_HANDS_ON=1 REINS_MAIN="$d" "$d/.agents/skills/gates/lock-job" --repo "$d" --job "$job" "$d/plans/$job/plan.md" >/dev/null || fail "lock $job"
  local extra=""
  [ "$manual" = "yes" ] && extra="--manual"
  "$bin" --repo "$d" add "$job" --risk "$(echo "$risk" | tr 'A-Z' 'a-z')" --areas "$area" $extra >/dev/null || fail "board add $job"
}

commit_job_branch() {
  local d=$1 job=$2 file=$3 content=$4
  local wt="$d/.reins/jobs/$job"
  git -C "$d" worktree add -q "$wt" -b "job/$job"
  mkdir -p "$wt/$(dirname "$file")"
  printf '%s\n' "$content" > "$wt/$file"
  git -C "$wt" -c commit.gpgsign=false add -A
  git -C "$wt" -c commit.gpgsign=false commit -q -m "commit $job"
  mkdir -p "$d/reviews"
  printf 'pass\n' > "$d/reviews/$job.rounds"
  local sha
  sha=$(git -C "$wt" rev-parse HEAD)
  "$bin" --repo "$d" transition "$job" verified --commit "$sha" >/dev/null 2>&1 || true
  printf '%s\n' "$sha"
}

r1="$tmp/bisect"
make_repo "$r1"
"$bin" --repo "$r1" init >/dev/null
add_and_lock "$r1" g1 Low "src/g1.txt"
add_and_lock "$r1" bad Low "src/bad.txt"
add_and_lock "$r1" g2 Low "src/g2.txt"
add_and_lock "$r1" g3 Low "src/g3.txt"
add_and_lock "$r1" c1 Low "conflict/a.txt"
add_and_lock "$r1" c2 Low "conflict/b.txt"

c_g1=$(commit_job_branch "$r1" g1 "src/g1.txt" "g1 ok")
mkdir -p "$r1/.reins/jobs/bad"
c_bad=$(commit_job_branch "$r1" bad "FAIL_MARKER" "break batch")
c_g2=$(commit_job_branch "$r1" g2 "src/g2.txt" "g2 ok")
c_g3=$(commit_job_branch "$r1" g3 "src/g3.txt" "g3 ok")
c_c1=$(commit_job_branch "$r1" c1 "shared.txt" "version one")
c_c2=$(commit_job_branch "$r1" c2 "shared.txt" "version two")

main_before=$(git -C "$r1" rev-parse main)
for pair in "g1:$c_g1" "bad:$c_bad" "g2:$c_g2" "g3:$c_g3" "c1:$c_c1" "c2:$c_c2"; do
  jn=${pair%%:*}
  cm=${pair##*:}
  "$bin" --repo "$r1" enqueue "$jn" --commit "$cm" --base "$main_before" >/dev/null || fail "enqueue $jn"
done
add_and_lock "$r1" ov1 Low "src/"
if "$bin" --repo "$r1" enqueue ov1 --commit "$c_g1" --base "$main_before" >/dev/null 2>&1; then
  fail "enqueued overlapping-area job ov1 alongside queued g1"
fi

PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$r1" "$bin" --repo "$r1" merge-queue run >/dev/null || fail "merge-queue bisect run failed"
[ "$(git -C "$r1" rev-parse main)" = "$main_before" ] || fail "Speed 1 batch moved main"
python3 - "$r1/.reins/board/board.json" <<'PY' || fail "bisect status mismatch"
import json, pathlib, sys
bd = json.loads(pathlib.Path(sys.argv[1]).read_text())
by_id = {j["id"]: j["status"] for j in bd["jobs"]}
assert by_id["bad"] == "parked", by_id
for ok in ("g1", "g2", "g3"):
    assert by_id[ok] == "verified", f"{ok} should pass bisect: {by_id}"
assert by_id["c1"] in ("verified", "merge_queue") and by_id["c2"] in ("verified", "ready", "parked"), by_id
PY

r2="$tmp/speed2"
make_repo "$r2"
"$bin" --repo "$r2" init >/dev/null
git -C "$r2" -c commit.gpgsign=false checkout -q main
for i in $(seq 1 20); do
  add_and_lock "$r2" "s$i" Low "s/$i.txt"
  c=$(commit_job_branch "$r2" "s$i" "s/$i.txt" "ok $i")
  "$bin" --repo "$r2" enqueue "s$i" --commit "$c" --base "$(git -C "$r2" rev-parse main)" >/dev/null
  git -C "$r2" -c commit.gpgsign=false merge --no-ff -q -m "merge s$i" "$c"
  m=$(git -C "$r2" rev-parse main)
  "$bin" --repo "$r2" record-merge "s$i" --merge-commit "$m" >/dev/null || fail "record-merge s$i"
done

for i in $(seq 1 25); do
  add_and_lock "$r2" "h$i" High "h/$i.txt"
  c=$(commit_job_branch "$r2" "h$i" "h/$i.txt" "ok $i")
  "$bin" --repo "$r2" enqueue "h$i" --commit "$c" --base "$(git -C "$r2" rev-parse main)" >/dev/null
  git -C "$r2" -c commit.gpgsign=false merge --no-ff -q -m "merge h$i" "$c"
  m=$(git -C "$r2" rev-parse main)
  "$bin" --repo "$r2" record-merge "h$i" --merge-commit "$m" >/dev/null || fail "record-merge h$i"
done

python3 - "$r2/.reins/board/speeds.json" <<'PY' || fail "speed promotion check failed"
import json, pathlib, sys
sp = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert sp["low"]["speed"] == 2 and sp["low"]["streak"] >= 20, sp
assert sp["high"]["speed"] == 1, f"high promoted to speed 2: {sp}"
PY

add_and_lock "$r2" man1 Low "man/a.txt" yes
c_man=$(commit_job_branch "$r2" man1 "man/a.txt" "manual")
"$bin" --repo "$r2" enqueue man1 --commit "$c_man" --base "$(git -C "$r2" rev-parse main)" --manual >/dev/null

add_and_lock "$r2" chk1 Low "checks/extra.sh" no
c_chk=$(commit_job_branch "$r2" chk1 "checks/extra.sh" "echo ok")
"$bin" --repo "$r2" enqueue chk1 --commit "$c_chk" --base "$(git -C "$r2" rev-parse main)" >/dev/null

add_and_lock "$r2" esc1 Low "src/auth.py" no
c_esc=$(commit_job_branch "$r2" esc1 "src/auth.py" "def login(): pass")
"$bin" --repo "$r2" enqueue esc1 --commit "$c_esc" --base "$(git -C "$r2" rev-parse main)" >/dev/null

add_and_lock "$r2" auto1 Low "auto/ok.txt" no
c_auto=$(commit_job_branch "$r2" auto1 "auto/ok.txt" "clean auto")
"$bin" --repo "$r2" enqueue auto1 --commit "$c_auto" --base "$(git -C "$r2" rev-parse main)" >/dev/null

PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$r2" "$bin" --repo "$r2" merge-queue run >/dev/null || fail "speed2 merge-queue run failed"
python3 - "$r2/.reins/board/board.json" <<'PY' || fail "speed2 guardrails failed"
import json, pathlib, sys
bd = json.loads(pathlib.Path(sys.argv[1]).read_text())
by_id = {j["id"]: j for j in bd["jobs"]}
assert by_id["auto1"]["status"] == "done" and by_id["auto1"].get("auto_merged") is True, by_id["auto1"]
assert by_id["man1"]["status"] == "verified", by_id["man1"]
assert by_id["chk1"]["status"] == "verified", by_id["chk1"]
assert by_id["esc1"]["status"] == "verified", by_id["esc1"]
PY

"$bin" --repo "$r2" undo auto1 >/dev/null || fail "undo auto1 failed"
python3 - "$r2/.reins/board/board.json" "$r2/.reins/board/speeds.json" <<'PY' || fail "undo demotion failed"
import json, pathlib, sys
bd = json.loads(pathlib.Path(sys.argv[1]).read_text())
by_id = {j["id"]: j for j in bd["jobs"]}
assert by_id["auto1"]["status"] == "parked", by_id["auto1"]
sp = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert sp["low"]["speed"] == 1 and sp["low"]["streak"] == 0, sp
PY
[ ! -e "$r2/auto/ok.txt" ] || fail "undo did not revert auto/ok.txt from main"

r3="$tmp/dispatch"
make_repo "$r3"
"$bin" --repo "$r3" init >/dev/null
add_and_lock "$r3" dj1 Low "disp/one.py"
add_and_lock "$r3" dj2 Low "disp/two.py"
git -C "$r3" add plans/
git -C "$r3" commit -q -m "add dispatch plans"

PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$r3" "$bin" --repo "$r3" dispatch --max-workers 2 --tool claude >/dev/null || fail "parallel dispatch failed"
python3 - "$r3/.reins/state/dj1.json" "$r3/.reins/state/dj2.json" <<'PY' || fail "dispatch did not verify disjoint jobs"
import json, pathlib, sys
for p in sys.argv[1:]:
    assert json.loads(pathlib.Path(p).read_text())["status"] == "verified", p
PY

cat > "$r3/checks/demo.sh" <<'SH'
#!/usr/bin/env bash
grep -q "VAL=42" "$PWD/val.py"
SH
chmod +x "$r3/checks/demo.sh"
git -C "$r3" add checks/demo.sh
git -C "$r3" commit -q -m "update demo check"
add_and_lock "$r3" rj1 Low "val.py"
git -C "$r3" add plans/rj1/
git -C "$r3" commit -q -m "add rj1 plan"

git -C "$r3" worktree add -q "$r3/.reins/jobs/rj1" -b job/rj1
if PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$r3" "$bin" --repo "$r3" race rj1 --tries 3 --tool claude >/dev/null 2>&1; then
  fail "race allowed on round 0"
fi
REINS_MAIN="$r3" "$r3/.agents/skills/gates/job-state" init rj1 >/dev/null
REINS_MAIN="$r3" "$r3/.agents/skills/gates/job-state" round rj1 --tokens 10 >/dev/null
PATH="$fakebin:$PATH" HOME="$fake_home" FAKE_CLAUDE_MODE=race REINS_MAIN="$r3" "$bin" --repo "$r3" race rj1 --tries 3 --tool claude >/dev/null || fail "retry race failed"
python3 - "$r3/.reins/state/rj1.json" "$r3/.reins/jobs/rj1" <<'PY' || fail "race winner verification failed"
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["status"] == "verified", st
assert not list(pathlib.Path(sys.argv[2]).parent.glob("rj1-try-*")), "try worktrees left behind"
PY
git -C "$r3" show job/rj1:val.py | grep -q "VAL=42" || fail "job/rj1 does not hold winning commit"

r4="$tmp/byhand"
make_repo "$r4"
"$bin" --repo "$r4" init >/dev/null
git -C "$r4" -c commit.gpgsign=false checkout -q main
add_and_lock "$r4" hand1 Low "h/hand1.txt"
c_hand=$(commit_job_branch "$r4" hand1 "h/hand1.txt" "by hand")
git -C "$r4" -c commit.gpgsign=false merge --no-ff -q -m "merged by hand" "$c_hand"
if "$bin" --repo "$r4" enqueue hand1 --commit "$c_hand" --base "$(git -C "$r4" rev-parse main)" >"$tmp/hand.out" 2>&1; then
  fail "a job already merged by hand was queued"
fi
rg -q "already in" "$tmp/hand.out" || fail "the refusal did not say the commit is already in main: $(tail -n 1 "$tmp/hand.out")"
st=$("$bin" --repo "$r4" list 2>/dev/null | rg -c '"status": "merge_queue"' || true)
[ "${st:-0}" = "0" ] || fail "the by-hand job was left in the queue"

echo "merge-queue ok"
exit 0
