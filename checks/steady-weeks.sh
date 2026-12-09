#!/usr/bin/env bash
# Proves a job pauses at the usage limit, resumes after the reset, and the weekly recap adds up.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1

fail() { echo "FAIL: $1"; exit 1; }

python3 -I - "$root/.agents/skills/autopilot" <<'PY' || fail "usage_limit read a wording wrong"
import sys
sys.path.insert(0, sys.argv[1])
import usage_limit as u
from datetime import datetime
from zoneinfo import ZoneInfo
tokyo = ZoneInfo("Asia/Tokyo")
now = datetime(2026, 12, 10, 14, 0, tzinfo=tokyo).timestamp()
def at(text, failed=True):
    got = u.read_limit(text, failed, now)
    return None if got is None else (datetime.fromtimestamp(got["reset_at"], tokyo).strftime("%a %H:%M"), got["read"], got["resume_at"] - got["reset_at"])
cases = {
    "You've hit your session limit · resets 5am (Asia/Tokyo)": ("Fri 05:00", True, 300),
    "You're out of extra usage · resets 6:40pm (America/New_York)": ("Fri 08:40", True, 300),
    "Claude AI usage limit reached|%d" % (now + 7200): ("Thu 16:00", True, 300),
    "usage limit reached, try later": ("Thu 14:55", False, 300),
}
for text, want in cases.items():
    assert at(text) == want, (text, at(text))
assert at("You've hit your weekly limit · resets Mon 12:00am")[0].startswith("Mon"), "weekly"
assert at("Claude usage limit reached. Your limit will reset at 3pm")[1], "reset at"
assert at("5-hour limit reached - resets 4:30pm")[1], "5-hour"
assert at("You've hit your session limit · resets 5am (Asia/Tokyo)", failed=False) is None, "a success is never a limit"
assert at("checks failed: 3 errors") is None, "a plain failure is not a limit"
assert u.session_of('{"type":"result","session_id":"abc12345-6789"}') == "abc12345-6789"
assert u.session_of('{"session_id":"../../etc"}') is None
PY

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
fake_home="$tmp/home"
fakebin="$tmp/bin"
mkdir -p "$fake_home" "$fakebin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/gitleaks"

cat > "$fakebin/claude" <<'EOF'
#!/usr/bin/env bash
echo "claude $*" >> "$FAKE_BUILDER_LOG"
limited() {
  printf '{"type":"result","is_error":true,"result":"You%shit your session limit · resets 3am (UTC)"%s}\n' "'ve " "$1"
  exit 1
}
case " $* " in
  *" --max-turns 1 "*)
    [ "${FAKE_PROBE:-clear}" = limited ] && limited ""
    printf '{"type":"result","result":"ok"}\n'
    exit 0
    ;;
esac
case "${FAKE_MODE:-happy}" in
  limit) limited ',"session_id":"sess-limit-0001"' ;;
  resumefail)
    case " $* " in *" --resume "*) echo "No conversation found with session ID" >&2; exit 1 ;; esac ;;
esac
printf 'def add(a, b):\n    return a + b + 0\n' > app.py
git -c commit.gpgsign=false add app.py
git -c commit.gpgsign=false commit -q -m "edit"
printf '{"result":"done; the usage limit reached nobody","session_id":"sess-next-0002","usage":{"input_tokens":120,"output_tokens":30}}\n'
EOF
printf '#!/usr/bin/env bash\necho "All checked and clean."\n' > "$fakebin/agy"
chmod +x "$fakebin/claude" "$fakebin/gitleaks" "$fakebin/agy"

. "$root/checks/helpers/job-fixture.sh"

pause_file() { echo "$1/.reins/state/demo.pause.json"; }
builds() { grep -c '^claude ' "$1/.reins/jobs/demo/.reins/test/claude.log" 2>/dev/null || echo 0; }
last_call() { grep '^claude ' "$1/.reins/jobs/demo/.reins/test/claude.log" | tail -n 1; }
rounds() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["rounds"])' "$1/.reins/state/demo.json"; }
due_now() {
  python3 - "$(pause_file "$1")" <<'PY'
import json, sys, time
p = sys.argv[1]
d = json.load(open(p))
d["resume_at"] = int(time.time()) - 1
open(p, "w").write(json.dumps(d))
PY
}

d1="$tmp/one"
setup_repo "$d1" demo
FAKE_MODE=limit run_auto "$d1" demo >"$tmp/out" 2>&1
rc=$?
[ "$rc" = 75 ] || fail "a limit didn't pause the job (exit $rc): $(tail -n 2 "$tmp/out")"
grep -q "paused at the usage limit until" "$tmp/out" || fail "run-job didn't say when it resumes"
python3 - "$(pause_file "$d1")" "$d1/.reins/runtime/demo/heartbeat.json" <<'PY' || fail "pause record or heartbeat wrong"
import json, sys, time
p = json.load(open(sys.argv[1]))
assert p["session_id"] == "sess-limit-0001" and p["tool"] == "claude", p
assert p["resume_at"] - p["reset_at"] == 300 and p["reset_at"] > time.time() - 60, p
assert json.load(open(sys.argv[2]))["stage"] == "paused"
PY
[ "$(rounds "$d1")" = 0 ] || fail "a limit round was counted"
grep -q "usage limit" "$d1/plans/demo/progress.md" || fail "the pause wasn't saved in progress.md"

FAKE_MODE=happy run_auto "$d1" demo >"$tmp/out" 2>&1
[ $? = 75 ] || fail "a paused job ran before its reset"
[ "$(builds "$d1")" = 1 ] || fail "a paused job called the AI before its reset"

due_now "$d1"
before=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["resume_at"])' "$(pause_file "$d1")")
FAKE_PROBE=limited FAKE_MODE=happy run_auto "$d1" demo >"$tmp/out" 2>&1
[ $? = 75 ] || fail "a still-limited test call didn't pause again"
[ "$(builds "$d1")" = 2 ] || fail "the test call wasn't a single call"
last_call "$d1" | grep -q -- "--max-turns 1" || fail "the test call wasn't the cheap one"
after=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["resume_at"])' "$(pause_file "$d1")")
[ "$after" -gt "$before" ] || fail "pausing again kept the old resume time"

due_now "$d1"
FAKE_PROBE=clear FAKE_MODE=happy run_auto "$d1" demo >"$tmp/out" 2>&1 || fail "the resumed job failed: $(tail -n 3 "$tmp/out")"
grep -- "--resume sess-limit-0001" "$d1/.reins/jobs/demo/.reins/test/claude.log" | grep -q -- "--permission-mode acceptEdits" || fail "the resume didn't continue the same chat"
[ -e "$(pause_file "$d1")" ] && fail "the pause record outlived the resume"
[ "$(rounds "$d1")" = 1 ] || fail "the resumed job counted the wrong rounds"

d2="$tmp/two"
setup_repo "$d2" demo
FAKE_MODE=limit run_auto "$d2" demo >/dev/null 2>&1
due_now "$d2"
FAKE_PROBE=clear FAKE_MODE=resumefail run_auto "$d2" demo >"$tmp/out" 2>&1 || fail "a failed resume didn't fall back to a fresh chat: $(tail -n 3 "$tmp/out")"
grep -q "starting a fresh chat from progress.md" "$tmp/out" || fail "the fresh-chat fallback said nothing"
last_call "$d2" | grep -q -- "--resume" && fail "the fallback still resumed"
[ "$(rounds "$d2")" = 1 ] || fail "the fallback counted the wrong rounds"

cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build reins-board failed"
board=$root/core/target/debug/reins-board
d3="$tmp/three"
setup_repo "$d3" demo
"$board" --repo "$d3" init >/dev/null && "$board" --repo "$d3" add demo >/dev/null || fail "board setup failed"
tdir="$d3/.reins/jobs/demo/.reins/test"
PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$d3" FAKE_MODE=limit \
  FAKE_BUILDER_LOG="$tdir/claude.log" FAKE_REV_LOG="$tmp/agy3.log" FAKE_COUNTER="$tdir/cnt" \
  FAKE_REV_COUNTER="$tmp/rcnt3" FAKE_BUILDER_ARGS="$tdir/bargs" FAKE_JOB=demo \
  "$board" --repo "$d3" dispatch --max-workers 1 --tool claude >"$tmp/dispatch.json" 2>&1 || fail "dispatch failed"
python3 - "$d3/.reins/board/board.json" "$tmp/dispatch.json" <<'PY' || fail "dispatch didn't mark the job paused"
import json, sys
job = [j for j in json.load(open(sys.argv[1]))["jobs"] if j["id"] == "demo"][0]
assert job["status"] == "paused" and job["note"].startswith("paused at the usage limit until"), job
assert json.load(open(sys.argv[2]))["paused"] == ["demo"]
PY
"$board" --repo "$d3" wake | grep -q '"demo"' && fail "wake moved a job before its reset"
due_now "$d3"
"$board" --repo "$d3" wake | grep -q '"demo"' || fail "wake missed a job whose reset passed"
grep -q '"status": "ready"' "$d3/.reins/board/board.json" || fail "a woken job isn't ready"

printf '{"command":{"name":"usage","data":{"groups":[{"name":"Models","buckets":[{"window":"weekly","remaining_fraction":0.55},{"window":"5h","remaining_fraction":0.70}]}]}}}\n' > "$tmp/quota.json"
nr="$root/.agents/skills/night-run/night-run"
night() {
  PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$d3" FAKE_PROBE=limited FAKE_MODE=happy \
    FAKE_BUILDER_LOG="$tdir/claude.log" FAKE_REV_LOG="$tmp/agy3.log" FAKE_COUNTER="$tdir/cnt" \
    FAKE_REV_COUNTER="$tmp/rcnt3" FAKE_BUILDER_ARGS="$tdir/bargs" FAKE_JOB=demo \
    "$nr" --repo "$d3" --reins-board "$board" --max-waves 1 --max-workers 1 --tool claude \
    --quota-file "$tmp/quota.json" --no-video --json "$@" >"$tmp/nr.out" 2>&1
}
"$board" --repo "$d3" transition demo paused --note "paused at the usage limit" >/dev/null || fail "board transition failed"
due_now "$d3"
calls=$(builds "$d3")
night --date 2026-12-12 || fail "night-run failed: $(tail -n 2 "$tmp/nr.out")"
[ "$(builds "$d3")" = "$calls" ] || fail "night-run resumed a paused job without --resume-paused"
night --date 2026-12-13 --resume-paused || fail "night-run --resume-paused failed: $(tail -n 2 "$tmp/nr.out")"
[ "$(builds "$d3")" = $((calls + 1)) ] || fail "night-run --resume-paused didn't make one test call"
grep -q '"status": "paused"' "$d3/.reins/board/board.json" || fail "a still-limited job didn't go back to paused"
[ -f "$d3/memory/briefs/week-2026-12-13.md" ] || fail "night-run wrote no recap on Sunday"
[ -f "$d3/memory/briefs/week-2026-12-12.md" ] && fail "night-run wrote a recap on a Saturday"
"$nr" --repo "$d3" --render-plist --resume-paused | grep -q -- "<string>--resume-paused</string>" || fail "the timer can't carry --resume-paused"

d4="$tmp/recap"
mkdir -p "$d4/.reins/board" "$d4/.reins/state" "$d4/memory"
python3 - "$d4" <<'PY'
import json, sys, time
from datetime import datetime
from pathlib import Path
d = Path(sys.argv[1])
in_week = int(datetime(2026, 12, 9, 12).timestamp())
old = int(datetime(2026, 11, 1, 12).timestamp())
jobs = [("first", "done", in_week, 1, 1000, ""), ("rework", "done", in_week, 3, 3000, ""),
        ("oldjob", "done", old, 1, 9, ""), ("stuckjob", "parked", in_week, 3, 0, "run-job failed"),
        ("waitjob", "paused", in_week, 1, 0, "paused at the usage limit until 2026-12-11 05:05 JST"),
        ("readyjob", "ready", in_week, 0, 0, "")]
board = {"jobs": [{"id": i, "status": s, "updated_at": u, "note": n} for i, s, u, r, t, n in jobs]}
(d / ".reins/board/board.json").write_text(json.dumps(board))
for i, s, u, r, t, n in jobs:
    (d / f".reins/state/{i}.json").write_text(json.dumps({"rounds": r, "tokens": t}))
(d / "memory/lessons.md").write_text("# Lessons\n\n- 2026-11-01, oldjob: an old lesson.\n- 2026-12-08, rework: test the missing case, not only the wrong one.\n")
(d / "memory/decisions.md").write_text("| id | date | job | decision | why | proof |\n| --- | --- | --- | --- | --- | --- |\n| `new-rule` | 2026-12-09 | rework | Pause at the limit, never park | why | proof |\n| `old-rule` | 2026-10-01 | oldjob | An old decision | why | proof |\n")
PY
recap="$root/.agents/skills/night-run/weekly-recap"
PATH="$fakebin:$PATH" "$recap" --repo "$d4" --date 2026-12-10 --quota-file "$tmp/quota.json" >/dev/null || fail "weekly-recap failed"
python3 - "$d4/memory/briefs/week-2026-12-10.md" <<'PY' || fail "the weekly recap is wrong"
import sys
text = open(sys.argv[1]).read()
lines = text.splitlines()
assert len(lines) <= 40, len(lines)
for want in ("Merged with no changes: 1 of 2", "Reworked: 1 of 2", "Cost per job: 2,000 tokens", "Weekly limit left: 55%",
             "`first`: first try", "`rework`: reworked, 3 rounds", "test the missing case, not only the wrong one.",
             "Pause at the limit, never park", "`stuckjob` parked: run-job failed", "`waitjob` paused: paused at the usage limit"):
    assert want in text, want
for gone in ("oldjob", "an old lesson", "An old decision", "readyjob", "%)"):
    assert gone not in text, gone
section = None
for line in lines:
    if line.startswith("## "):
        section = line
    elif section and line.startswith("- ") and "Nothing" not in line:
        assert "`" in line.split("(")[-1], line
PY
python3 - "$d4" <<'PY'
import json, sys
from datetime import datetime
from pathlib import Path
d = Path(sys.argv[1])
board = json.loads((d / ".reins/board/board.json").read_text())
for n in range(5):
    board["jobs"].append({"id": f"more{n}", "status": "done", "updated_at": int(datetime(2026, 12, 9).timestamp())})
(d / ".reins/board/board.json").write_text(json.dumps(board))
PY
PATH="$fakebin:$PATH" "$recap" --repo "$d4" --date 2026-12-10 --quota-file "$tmp/quota.json" --print | grep -q "Merged with no changes: 6 of 7 (86%)" || fail "a full week didn't show percentages"
