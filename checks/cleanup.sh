#!/usr/bin/env bash
# Proves cleanup moves only safe things to trash, restores them, purges only when on, and writes verified backups.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
tool="$root/.agents/skills/upkeep/cleanup"
main=$tmp/main
day=$(date +%Y-%m-%d)
g() { git -C "$main" -c user.email=t@example.com -c user.name=t "$@"; }
gj() { local d=$1; shift; git -C "$d" -c user.email=t@example.com -c user.name=t "$@"; }
run() { "$tool" --repo "$main" "$@" > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }
settings() { printf '%s\n' "$1" > "$main/.reins/settings.json"; }

mkdir -p "$main/.reins/logs" "$main/.reins/jobs" "$main/memory/briefs" "$main/plans/keep"
git -C "$main" init -q -b main
printf 'tracked video\n' > "$main/memory/briefs/tracked-old.mp4"
printf 'note\n' > "$main/memory/briefs/old-note.md"
printf 'plan\n' > "$main/plans/keep/plan.md"
printf '.reins/\nmemory/briefs/*.mp4\n!memory/briefs/tracked-old.mp4\n' > "$main/.gitignore"
g add -A && g add -f memory/briefs/tracked-old.mp4 && g commit -qm base

for job in merged dirty locked unmerged parked; do
  g worktree add -q "$main/.reins/jobs/$job" -b "job/$job"
done
gj "$main/.reins/jobs/merged" commit -q --allow-empty -m "merged work"
g merge -q --no-ff job/merged -m "ship merged"
for job in dirty locked parked; do g merge -q --no-ff "job/$job" -m "ship $job" 2> /dev/null || true; done
gj "$main/.reins/jobs/unmerged" commit -q --allow-empty -m "not shipped"
printf 'wip\n' > "$main/.reins/jobs/dirty/scratch.txt"
g worktree lock "$main/.reins/jobs/locked"
python3 - "$main/.reins/board" <<'PY'
import json, os, sys
os.makedirs(sys.argv[1])
status = {"merged": "done", "dirty": "done", "locked": "done", "unmerged": "done", "parked": "parked"}
json.dump({"jobs": [{"id": k, "status": v} for k, v in status.items()]}, open(sys.argv[1] + "/board.json", "w"))
PY

old=$(python3 -c 'import time; print(time.time() - 40 * 86400)')
touch_old() { python3 -c 'import os, sys; t = float(sys.argv[1]); [os.utime(p, (t, t)) for p in sys.argv[2:]]' "$old" "$@"; }
printf 'old\n' > "$main/.reins/logs/old.log"; printf 'new\n' > "$main/.reins/logs/new.log"
printf 'video\n' > "$main/memory/briefs/old.mp4"; printf 'video\n' > "$main/memory/briefs/new.mp4"
touch_old "$main/.reins/logs/old.log" "$main/memory/briefs/old.mp4" "$main/memory/briefs/tracked-old.mp4" "$main/memory/briefs/old-note.md" "$main/plans/keep/plan.md"

run
[ "$(cat "$tmp/code")" = 0 ] || fail "dry run failed: $(cat "$tmp/out")"
grep -q "would move log .reins/logs/old.log" "$tmp/out" && grep -q "would move video memory/briefs/old.mp4" "$tmp/out" && grep -q "would move job .reins/jobs/merged" "$tmp/out" || fail "the dry run missed something: $(cat "$tmp/out")"
[ -f "$main/.reins/logs/old.log" ] && [ -d "$main/.reins/jobs/merged" ] && [ ! -e "$main/.reins/trash" ] || fail "the dry run moved something"

run --apply
[ "$(cat "$tmp/code")" = 0 ] || fail "apply failed: $(cat "$tmp/out")"
trash=$main/.reins/trash/$day
[ -f "$trash/manifest.json" ] || fail "no manifest"
[ ! -e "$main/.reins/logs/old.log" ] && [ ! -e "$main/memory/briefs/old.mp4" ] && [ ! -d "$main/.reins/jobs/merged" ] || fail "something wasn't moved: $(cat "$tmp/out")"
for keep in .reins/logs/new.log memory/briefs/new.mp4 memory/briefs/tracked-old.mp4 memory/briefs/old-note.md plans/keep/plan.md \
  .reins/jobs/dirty/scratch.txt .reins/jobs/locked .reins/jobs/unmerged .reins/jobs/parked; do
  [ -e "$main/$keep" ] || fail "cleanup took $keep"
done
python3 - "$trash/manifest.json" <<'PY' || fail "the manifest doesn't list the moves"
import json, sys
items = {i["kind"] + ":" + i["from"] for i in json.load(open(sys.argv[1]))["items"]}
want = {"log:.reins/logs/old.log", "video:memory/briefs/old.mp4", "job:.reins/jobs/merged"}
assert items == want, items
PY
for job in merged dirty locked unmerged parked; do g rev-parse --verify -q "job/$job" > /dev/null || fail "job branch $job is gone"; done
g worktree list | grep -q "trash.*merged" || fail "git doesn't know the moved job copy"

run --apply
grep -q "moved 0 item" "$tmp/out" || fail "a second run moved more: $(cat "$tmp/out")"

run restore "$day"
[ "$(cat "$tmp/code")" = 0 ] || fail "restore failed: $(cat "$tmp/out")"
[ -f "$main/.reins/logs/old.log" ] && [ -f "$main/memory/briefs/old.mp4" ] && [ -f "$main/.reins/jobs/merged/.git" ] || fail "restore didn't put everything back"
[ -z "$(gj "$main/.reins/jobs/merged" status --porcelain)" ] && [ "$(gj "$main/.reins/jobs/merged" rev-parse --abbrev-ref HEAD)" = job/merged ] || fail "the restored job copy is broken"
[ ! -e "$trash" ] || fail "the trash folder stayed after restore"
run restore "$day"
[ "$(cat "$tmp/code")" = 2 ] || fail "restoring an empty day didn't say so"

run --apply
future=$(python3 -c 'import time; print(time.time() + 40 * 86400)')
run purge --now "$future"
[ "$(cat "$tmp/code")" = 2 ] && grep -q "purge is off" "$tmp/out" && [ -f "$trash/items/.reins/logs/old.log" ] || fail "purge ran while off: $(cat "$tmp/out")"
settings '{"upkeep": {"cleanup": {"purge": true}}}'
run purge
grep -q "purged 0 file" "$tmp/out" && [ -f "$trash/items/.reins/logs/old.log" ] || fail "purge deleted trash that was too young: $(cat "$tmp/out")"
run purge --now "$future"
[ "$(cat "$tmp/code")" = 0 ] || fail "purge failed: $(cat "$tmp/out")"
[ ! -e "$trash/items/.reins/logs/old.log" ] && [ ! -e "$trash/items/memory/briefs/old.mp4" ] || fail "purge left a log or video"
[ -d "$trash/items/.reins/jobs/merged" ] || fail "purge touched a job copy"
g rev-parse --verify -q job/merged > /dev/null || fail "purge lost a job branch"

mkdir -p "$main/plans/keep" "$main/.reins/trash/2000-01-01" && echo plan > "$main/plans/keep/plan.md"
printf '{"date":"2000-01-01","items":[{"kind":"log","from":".reins/logs/x.log","to":"plans/keep/plan.md"}]}' > "$main/.reins/trash/2000-01-01/manifest.json"
run purge --now "$future"
[ -f "$main/plans/keep/plan.md" ] && grep -q "outside" "$tmp/out" || fail "a tampered manifest let purge delete a note: $(cat "$tmp/out")"
run restore 2000-01-01
[ -f "$main/plans/keep/plan.md" ] && grep -q "outside" "$tmp/out" || fail "a tampered manifest let restore move a note: $(cat "$tmp/out")"
rm -rf "$main/.reins/trash/2000-01-01"

mkdir -p "$tmp/bin"
printf '#!/bin/sh\necho "[Excluded]    $2"\n' > "$tmp/bin/tmutil"; chmod +x "$tmp/bin/tmutil"
export PATH="$tmp/bin:$PATH"
settings '{"upkeep": {"cleanup": {"keep_backups": 2}}}'
for stamp in 1900000000 1900000100 1900000200; do run backup --now "$stamp"; [ "$(cat "$tmp/code")" = 0 ] || fail "backup failed: $(cat "$tmp/out")"; done
[ "$(ls "$main/.reins/backups" | wc -l | tr -d ' ')" = 2 ] || fail "the last 2 backups weren't kept"
grep -q "Time Machine: skips the workshop" "$tmp/out" || fail "no Time Machine note: $(cat "$tmp/out")"
newest=$(ls "$main/.reins/backups"/*.bundle | tail -n 1)
git bundle verify "$newest" > /dev/null 2>&1 || fail "the bundle doesn't verify"
git bundle list-heads "$newest" 2> /dev/null | grep -q "refs/heads/job/unmerged" || fail "the bundle lacks a branch"
run --render-plist
grep -q "com.reins.cleanup" "$tmp/out" && grep -q "StartCalendarInterval" "$tmp/out" || fail "no weekly timer printed"
exit 0
