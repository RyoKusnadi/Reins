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

repo="$tmp/repo"
mkdir -p "$repo/.agents/skills" "$repo/checks" "$repo/plans/j1" "$repo/plans/j2" "$repo/plans/a1" "$repo/plans/a2" "$repo/plans/d1" "$repo/memory"
cp -R "$root/.agents/skills/." "$repo/.agents/skills/"
printf 'checks/last.log\n.reins/\n__pycache__/\n' > "$repo/.gitignore"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/demo.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/run"
chmod +x "$repo/checks/demo.sh" "$repo/checks/run"
printf '# Lessons\n' > "$repo/memory/lessons.md"

for j in j1 j2 a1 a2 d1 r0 r1 r2 r3 r4; do
  mkdir -p "$repo/plans/$j"
  cat > "$repo/plans/$j/plan.md" <<PLAN
# Plan: $j
Approved.
## Ask
Demo $j.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Ok | \`checks/demo.sh\` |
## Rules that always hold
- Scope.
## TLA+ check
Not needed.
## Steps
1. Run.
## Risk
Low. Demo.
## Areas it touches
\`misc/$j.txt\`
## Needs your yes
- Zero add-ons.
PLAN
done

git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@e.com"
git -C "$repo" config user.name "T"
git -C "$repo" config commit.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m "base"

export REINS_MAIN="$repo"
"$bin" --repo "$repo" init >/dev/null || fail "board init failed"

for j in r0 r1 r2 r3 r4; do
  "$bin" --repo "$repo" add "$j" --risk low --areas "race/$j.txt" >/dev/null || fail "add $j failed"
done

mkdir -p "$tmp/race_out"
pids=""
for i in $(seq 1 20); do
  (
    out=$("$bin" --repo "$repo" claim "worker-$i" 2>/dev/null || true)
    printf '%s\n' "$out" > "$tmp/race_out/w$i.json"
  ) &
  pids="$pids $!"
done
for p in $pids; do wait "$p"; done

python3 - "$tmp/race_out" <<'PY' || fail "20-worker race claim assertion failed"
import json, pathlib, sys
claimed = []
for p in sorted(pathlib.Path(sys.argv[1]).glob("w*.json")):
    txt = p.read_text().strip()
    if txt:
        claimed.append(json.loads(txt))
assert len(claimed) == 5, f"expected 5 claims, got {len(claimed)}: {claimed}"
jobs = [c["job"] for c in claimed]
assert len(set(jobs)) == 5, f"duplicate job claimed: {jobs}"
PY

for j in r0 r1 r2 r3 r4; do
  "$bin" --repo "$repo" transition "$j" done >/dev/null || fail "transition done failed for $j"
done

"$bin" --repo "$repo" add j1 --risk low --areas "deps/one.py" >/dev/null || fail "add j1"
"$bin" --repo "$repo" add j2 --risk low --areas "deps/two.py" --depends-on j1 >/dev/null || fail "add j2"
"$bin" --repo "$repo" claim w-j2 --job j2 >/dev/null 2>&1 && fail "claimed inbox j2 before j1 done"
"$bin" --repo "$repo" claim w-j1 --job j1 >/dev/null || fail "failed to claim ready j1"
"$bin" --repo "$repo" transition j1 done >/dev/null || fail "transition j1 done"
"$bin" --repo "$repo" promote >/dev/null || fail "promote"
"$bin" --repo "$repo" claim w-j2 --job j2 >/dev/null || fail "failed to claim promoted j2"
"$bin" --repo "$repo" transition j2 done >/dev/null || fail "transition j2 done"

"$bin" --repo "$repo" add a1 --risk low --areas "src/" >/dev/null || fail "add a1"
"$bin" --repo "$repo" add a2 --risk low --areas "src/api.rs" >/dev/null || fail "add a2"
"$bin" --repo "$repo" add d1 --risk low --areas "docs/" >/dev/null || fail "add d1"
"$bin" --repo "$repo" claim w-a1 --job a1 >/dev/null || fail "claim a1"
"$bin" --repo "$repo" claim w-a2 --job a2 >/dev/null 2>&1 && fail "claimed overlapping a2 while a1 active"
"$bin" --repo "$repo" claim w-d1 --job d1 >/dev/null || fail "failed to claim disjoint d1 alongside a1"
"$bin" --repo "$repo" transition a1 done >/dev/null || fail "done a1"
"$bin" --repo "$repo" transition d1 done >/dev/null || fail "done d1"
"$bin" --repo "$repo" claim w-a2 --job a2 >/dev/null || fail "failed to claim a2 after a1 finished"

REINS_HANDS_ON=1 REINS_MAIN="$repo" "$repo/.agents/skills/gates/lock-job" --repo "$repo" --job a2 "$repo/plans/a2/plan.md" >/dev/null || fail "lock a2"
python3 - "$repo/.reins/locks/a2.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
d = json.loads(p.read_text())
d["caps"] = {"max_rounds": 2, "max_seconds": 3600, "max_tokens": 50000}
p.write_text(json.dumps(d, indent=2) + "\n")
PY
REINS_MAIN="$repo" "$repo/.agents/skills/gates/job-state" init a2 >/dev/null || fail "init state a2"
mkdir -p "$repo/.reins/runtime/a2"
printf '{"job":"a2","pid":999999,"stage":"building","round":1,"tokens":0,"updated_at":"2020-01-01T00:00:00Z"}\n' > "$repo/.reins/runtime/a2/heartbeat.json"

"$bin" --repo "$repo" health --stale-seconds 1 >/dev/null || fail "health watch pass 1 failed"
python3 - "$repo/.reins/state/a2.json" "$repo/.reins/board/board.json" <<'PY' || fail "health restart state invalid"
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert st["restarts"] == 1 and st["rounds"] == 1, st
bd = json.loads(pathlib.Path(sys.argv[2]).read_text())
job = [j for j in bd["jobs"] if j["id"] == "a2"][0]
assert job["status"] == "ready" and not job.get("owner"), job
PY

"$bin" --repo "$repo" claim w-a2-2 --job a2 >/dev/null || fail "reclaim a2 after restart"
"$bin" --repo "$repo" transition a2 building >/dev/null || fail "transition a2 building"
"$bin" --repo "$repo" health --stale-seconds 1 >/dev/null || fail "health watch pass 2 failed"
python3 - "$repo/.reins/board/board.json" "$repo/.reins/state/a2.json" <<'PY' || fail "Stop 2 park check failed"
import json, pathlib, sys
bd = json.loads(pathlib.Path(sys.argv[1]).read_text())
job = [j for j in bd["jobs"] if j["id"] == "a2"][0]
assert job["status"] == "parked", f"expected parked on Stop 2, got {job}"
st = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert st["status"].startswith("stopped"), st
PY

/bin/sleep 30 &
sleep_pid=$!
"$bin" --repo "$repo" add pidj --risk low --areas "pid/reuse.txt" >/dev/null || fail "add pidj"
"$bin" --repo "$repo" claim w-pidj --job pidj >/dev/null || fail "claim pidj"
mkdir -p "$repo/.reins/runtime/pidj"
printf '{"job":"pidj","pid":%s,"stage":"building","round":1,"tokens":0,"updated_at":"2020-01-01T00:00:00Z"}\n' "$sleep_pid" > "$repo/.reins/runtime/pidj/heartbeat.json"
"$bin" --repo "$repo" health --stale-seconds 1 >/dev/null || fail "health watch pid reuse failed"
if ! kill -0 "$sleep_pid" 2>/dev/null; then
  fail "health watch killed unrelated process without matching lstart"
fi
kill "$sleep_pid" 2>/dev/null || true
wait "$sleep_pid" 2>/dev/null || true

echo "board-concurrency ok"
exit 0
