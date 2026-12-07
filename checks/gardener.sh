#!/usr/bin/env bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
tool="$root/.agents/skills/night-run/gardener"
fail() { echo "FAIL: $1"; exit 1; }

[ -x "$tool" ] || fail "missing executable $tool"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

repo="$tmp/repo"
mkdir -p "$repo/memory" "$repo/.reins/board" "$repo/checks" "$repo/plans" "$repo/research" "$repo/reviews" "$repo/tripwires" "$repo/.agents/skills/night-run"

i=1
while [ "$i" -le 10 ]; do
  printf 'Line %d\n' "$i" >> "$repo/AGENTS.md"
  i=$((i + 1))
done
printf 'See `plans/` `research/` `reviews/` `checks/` `tripwires/` `memory/` `.agents/skills/`\n' >> "$repo/AGENTS.md"

cat > "$repo/memory/lessons.md" <<'MD'
# Lessons

- 2025-01-01, old-job: legacy untagged lesson that is very old.
- 2026-10-01, stale-job [tag:old-rule]: lesson older than 30 days.
- 2026-12-07, job-a [tag:repeat-bug]: first repeat mistake.
- 2026-12-08, job-b [tag:repeat-bug]: second repeat mistake.
MD

cat > "$repo/.reins/board/board.json" <<'JSON'
{
  "version": 1,
  "jobs": [
    {"id": "j1", "status": "done", "risk": "low", "areas": ["src/core.py"]},
    {"id": "j2", "status": "parked", "risk": "low", "areas": ["src/flaky.py"]},
    {"id": "j3", "status": "parked", "risk": "low", "areas": ["src/flaky.py"]}
  ]
}
JSON

"$tool" --repo "$repo" --stale-days 30 --today 2026-12-08 --check-agents --json > "$tmp/g.json" || fail "gardener failed on valid repo"
[ -f "$repo/memory/gardener.md" ] || fail "missing memory/gardener.md"
python3 - "$tmp/g.json" "$repo/memory/gardener.md" <<'PY' || fail "gardener output assertions failed"
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert len(d["stale_lessons"]) >= 2, d["stale_lessons"]
assert "repeat-bug" in d["escalations"], d["escalations"]
assert d["agents_ok"] is True, d
grades = d["area_grades"]
assert grades["src/core.py"] == "A", grades
assert grades["src/flaky.py"] in ("C", "D"), grades
md = pathlib.Path(sys.argv[2]).read_text()
assert "repeat-bug" in md and "src/flaky.py" in md, md
PY

j=1
while [ "$j" -le 95 ]; do
  printf 'Extra rule %d\n' "$j" >> "$repo/AGENTS.md"
  j=$((j + 1))
done
if "$tool" --repo "$repo" --check-agents >/dev/null 2>&1; then
  fail "gardener accepted AGENTS.md over 100 lines"
fi

plist_xml=$("$tool" --repo "$repo" --render-plist) || fail "render-plist failed"
python3 - "$plist_xml" <<'PY' || fail "invalid gardener launchd plist"
import plistlib, sys
p = plistlib.loads(sys.argv[1].encode("utf-8"))
assert p["Label"] == "com.reins.gardener", p
assert "StartCalendarInterval" in p, p
assert "PATH" in p["EnvironmentVariables"], p
PY

echo "gardener ok"
exit 0
