#!/usr/bin/env bash
# Proves a paused job only resumes after a clear test call, for claude and agy.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1

fail() { echo "FAIL: $1"; exit 1; }
. "$root/checks/helpers/limit-fixture.sh"

d4="$tmp/four"
setup_repo "$d4" demo
FAKE_MODE=limit run_auto "$d4" demo >/dev/null 2>&1
due_now "$d4"
FAKE_PROBE=broken FAKE_MODE=happy run_auto "$d4" demo >"$tmp/out" 2>&1
[ $? = 75 ] || fail "a failed test call let the job resume"
[ "$(builds "$d4")" = 2 ] || fail "a failed test call still built"
python3 -c 'import json,sys,time; d=json.load(open(sys.argv[1])); assert d["probe_failures"]==1 and d["resume_at"]>time.time()+3000 and d["session_id"]=="sess-limit-0001", d' "$(pause_file "$d4")" || fail "a failed test call didn't wait an hour and keep the chat"
due_now "$d4"
bump "$d4" probe_failures 2
FAKE_PROBE=broken FAKE_MODE=happy run_auto "$d4" demo >"$tmp/out" 2>&1
[ $? = 75 ] && fail "three failed test calls kept the job paused"
[ -e "$(pause_file "$d4")" ] && fail "a stopped job kept its pause record"
grep -q "failed 3 times" "$tmp/out" "$d4/plans/demo/progress.md" 2>/dev/null || fail "three failed test calls didn't say why the job stopped"

d5="$tmp/five"
setup_repo "$d5" demo
FAKE_MODE=limit run_auto "$d5" demo >/dev/null 2>&1
due_now "$d5"
bump "$d5" tool '"agy"'
FAKE_TOOL=agy FAKE_PROBE=limited run_auto "$d5" demo >"$tmp/out" 2>&1
[ $? = 75 ] || fail "a limited agy job resumed without a test call: $(tail -n 2 "$tmp/out")"
grep -q '^agy .*Reply with the single word ok' "$d5/.reins/jobs/demo/.reins/test/claude.log" || fail "agy got no test call"
bump "$d5" resume_at '"soon"'
FAKE_TOOL=agy FAKE_PROBE=limited run_auto "$d5" demo >"$tmp/out" 2>&1
[ $? = 75 ] || fail "a pause record with a bad time crashed run-job: $(tail -n 2 "$tmp/out")"
echo "limit-test-call ok"
