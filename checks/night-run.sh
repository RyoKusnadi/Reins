#!/usr/bin/env bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
nr="$root/.agents/skills/night-run/night-run"
mb="$root/.agents/skills/night-run/morning-brief"
manifest="$root/core/Cargo.toml"
fail() { echo "FAIL: $1"; exit 1; }

[ -x "$nr" ] || fail "missing executable $nr"
[ -x "$mb" ] || fail "missing executable $mb"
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
slug=$(basename "$PWD" | tr '-' '_')
mkdir -p shared
printf 'v_%s = 1\n' "$slug" > "shared/${slug}.py"
git -c commit.gpgsign=false add -A
git -c commit.gpgsign=false commit -q -m "build $slug"
printf '{"result":"done","usage":{"input_tokens":1000,"output_tokens":200,"cache_read_input_tokens":4000,"cache_creation_input_tokens":500}}\n'
SH
cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "usage" ]; then
  count_file="$REINS_MOCK_AGY_COUNT"
  n=0
  [ -f "$count_file" ] && n=$(cat "$count_file")
  n=$((n + 1))
  echo "$n" > "$count_file"
  if [ "$n" -eq 1 ]; then
    frac="0.45"
  else
    frac="0.15"
  fi
  printf '{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":%s,"reset_time":"2026-12-13T16:32:24Z"},{"window":"5h","remaining_fraction":0.70,"reset_time":"2026-12-08T05:00:00Z"}]}]}}}\n' "$frac"
  exit 0
fi
echo "All clean."
SH
chmod +x "$fakebin/gitleaks" "$fakebin/claude" "$fakebin/agy"

repo="$tmp/repo"
mkdir -p "$repo/.agents/skills" "$repo/tripwires" "$repo/checks" "$repo/memory" "$repo/plans/n1" "$repo/plans/n2" "$repo/plans/p1" "$repo/research" "$repo/reviews"
cp -R "$root/.agents/skills/." "$repo/.agents/skills/"
cp -R "$root/tripwires/." "$repo/tripwires/"
cp "$root/AGENTS.md" "$repo/AGENTS.md"
printf 'checks/last.log\n.reins/\n__pycache__/\n' > "$repo/.gitignore"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/demo.sh"
printf '#!/usr/bin/env bash\nbash checks/demo.sh || exit 1\necho "all 1 checks pass"\n' > "$repo/checks/run"
chmod +x "$repo/checks/demo.sh" "$repo/checks/run"
printf '# Lessons\n\n- 2026-12-07, setup [tag:seed]: seed lesson.\n' > "$repo/memory/lessons.md"
cat > "$repo/memory/decisions.md" <<'MD'
# Decisions

| ID | Date | Job | What | Why | Proof |
| --- | --- | --- | --- | --- | --- |
| `night-seed` | 2026-12-08 | n1 | Seed decision | Check brief pickup | `checks/demo.sh` |
MD

for j in n1 n2 p1; do
  cat > "$repo/plans/$j/plan.md" <<PLAN
# Plan: $j
Approved.
## Ask
Change shared/$j.py.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Ok | \`checks/demo.sh\` |
## Rules that always hold
- Scope.
## TLA+ check
Not needed.
## Steps
1. Add shared/$j.py.
## Risk
Low. Demo.
## Areas it touches
\`shared/\`
## Needs your yes
- Zero add-ons.
PLAN
  printf '# Progress: %s\n\n## Done so far\n- Ready.\n\n## Next step\nImplement.\n' "$j" > "$repo/plans/$j/progress.md"
done

git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@e.com"
git -C "$repo" config user.name "T"
git -C "$repo" config commit.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m "base"

REINS_HANDS_ON=1 REINS_MAIN="$repo" "$repo/.agents/skills/gates/lock-job" --repo "$repo" --job n1 "$repo/plans/n1/plan.md" >/dev/null || fail "lock n1"
REINS_HANDS_ON=1 REINS_MAIN="$repo" "$repo/.agents/skills/gates/lock-job" --repo "$repo" --job n2 "$repo/plans/n2/plan.md" >/dev/null || fail "lock n2"
REINS_HANDS_ON=1 REINS_MAIN="$repo" "$repo/.agents/skills/gates/lock-job" --repo "$repo" --job p1 "$repo/plans/p1/plan.md" >/dev/null || fail "lock p1"
REINS_MAIN="$repo" "$repo/.agents/skills/gates/job-state" init p1 >/dev/null
REINS_MAIN="$repo" "$repo/.agents/skills/gates/job-state" stop p1 --sign 2 --reason "needs human yes" >/dev/null

"$bin" --repo "$repo" init >/dev/null
"$bin" --repo "$repo" add n1 --risk low --areas "shared/" >/dev/null
"$bin" --repo "$repo" add n2 --risk low --areas "shared/" >/dev/null
"$bin" --repo "$repo" add p1 --risk low --areas "other/" >/dev/null
"$bin" --repo "$repo" claim w-p1 --job p1 >/dev/null
"$bin" --repo "$repo" transition p1 parked --note "needs human yes" >/dev/null

main_before=$(git -C "$repo" rev-parse main)
REINS_MOCK_AGY_COUNT="$tmp/agy.count" PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$repo" \
  "$nr" --repo "$repo" --reins-board "$bin" --max-waves 3 --max-workers 1 --tool claude --date 2026-12-08 --json > "$tmp/nr.json" || fail "night-run failed"

[ "$(git -C "$repo" rev-parse main)" = "$main_before" ] || fail "Speed 1 night run moved main"
[ -f "$repo/.reins/runtime/n1/usage.jsonl" ] || fail "run-job did not write usage.jsonl for n1"

python3 - "$tmp/nr.json" "$repo/.reins/board/board.json" "$repo/.reins/runtime/n1/usage.jsonl" "$repo/memory/briefs/2026-12-08.md" "$repo/memory/briefs/latest.md" <<'PY' || fail "night-run assertions failed"
import json, pathlib, sys
nr = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert nr["stop_reason"] == "weekly_reserve", nr
assert nr["waves_run"] == 1, nr
bd = json.loads(pathlib.Path(sys.argv[2]).read_text())
by_id = {j["id"]: j["status"] for j in bd["jobs"]}
assert by_id["n1"] == "verified", by_id
assert by_id["n2"] == "ready", by_id
assert by_id["p1"] == "parked", by_id
ulines = [json.loads(l) for l in pathlib.Path(sys.argv[3]).read_text().splitlines() if l.strip()]
assert ulines and ulines[0]["helper"] == "builder", ulines
assert "memory_pct" in ulines[0] and "reuse_pct" in ulines[0], ulines
brief_p = pathlib.Path(sys.argv[4])
latest_p = pathlib.Path(sys.argv[5])
assert brief_p.is_file() and latest_p.is_file() and not latest_p.is_symlink()
brief = brief_p.read_text()
for req in ("## Needs your yes", "n1", "p1", "## Shipped overnight", "## Decisions made", "night-seed", "## Usage & headroom", "weekly_reserve", "## Gardener summary"):
    assert req in brief, f"missing {req} in brief"
PY

if command -v ffmpeg >/dev/null 2>&1; then
  mp4="$repo/memory/briefs/2026-12-08.mp4"
  [ -s "$mp4" ] || fail "missing non-empty morning brief mp4"
  grep -qa "ftyp" "$mp4" || fail "mp4 missing ftyp header"
fi

printf '{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.50},{"window":"5h","remaining_fraction":0.70}]}]}}}\n' > "$tmp/q_static.json"
"$mb" --repo "$repo" --date 2026-12-08 --quota-file "$tmp/q_static.json" --no-video >/dev/null || fail "morning-brief --no-video failed"

plist_xml=$("$nr" --repo "$repo" --render-plist) || fail "night-run render-plist failed"
python3 - "$plist_xml" <<'PY' || fail "invalid night-run launchd plist"
import plistlib, sys
p = plistlib.loads(sys.argv[1].encode("utf-8"))
assert p["Label"] == "com.reins.night-run", p
assert "StartCalendarInterval" in p, p
assert "PATH" in p["EnvironmentVariables"], p
assert p["EnvironmentVariables"].get("REINS_NIGHT") == "1", p
PY

printf '#!/bin/sh\necho bad\n' > "$tmp/nonexec-board"
chmod 0644 "$tmp/nonexec-board"
rm -f "$repo/memory/briefs/2026-12-09.md" "$repo/memory/briefs/latest.md"
if REINS_MAIN="$repo" "$nr" --repo "$repo" --reins-board "$tmp/nonexec-board" --date 2026-12-09 --quota-file "$tmp/q_static.json" --no-video >/dev/null 2>&1; then
  fail "night-run exited 0 on non-executable reins-board"
fi
[ -f "$repo/memory/briefs/2026-12-09.md" ] || fail "night-run did not write morning brief after crash"

echo "night-run ok"
exit 0
