#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
ug="$root/.agents/skills/night-run/usage-gauge"
gd="$root/.agents/skills/night-run/gardener"
mb="$root/.agents/skills/night-run/morning-brief"
[ -x "$ug" ] || { echo "missing usage-gauge"; exit 1; }
[ -x "$gd" ] || { echo "missing gardener"; exit 1; }
[ -x "$mb" ] || { echo "missing morning-brief"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

repo="$tmp/repo"
mkdir -p "$repo/memory" "$repo/.reins/board" "$repo/.reins/state" "$repo/checks" "$repo/plans" "$repo/research" "$repo/reviews" "$repo/tripwires" "$repo/.agents/skills"
cp "$root/AGENTS.md" "$repo/AGENTS.md"
printf '{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.10},{"window":"5h","remaining_fraction":0.90}]}]}}}\n' > "$tmp/q_low.json"
if "$ug" --repo "$repo" --quota-file "$tmp/q_low.json" --check-headroom --strict --weekly-reserve 20 >/dev/null 2>&1; then
  echo "usage-gauge allowed below-reserve weekly quota"
  exit 1
fi

python3 - "$repo/AGENTS.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text() + "\n" + "\n".join(f"extra {i}" for i in range(110)) + "\n")
PY
if "$gd" --repo "$repo" --check-agents >/dev/null 2>&1; then
  echo "gardener allowed AGENTS.md over 100 lines"
  exit 1
fi

printf '{"version":1,"jobs":[{"id":"j1","status":"verified","risk":"low","areas":["a.py"]}]}\n' > "$repo/.reins/board/board.json"
printf '{"job":"j2","status":"stopped (sign 2)","rounds":3,"restarts":2,"tokens":500}\n' > "$repo/.reins/state/j2.json"
"$mb" --repo "$repo" --date 2026-12-08 --quota-file "$tmp/q_low.json" --no-video >/dev/null || { echo "morning-brief failed"; exit 1; }
grep -q "j1" "$repo/memory/briefs/2026-12-08.md" || { echo "missing verified job j1 in brief"; exit 1; }
grep -q "j2" "$repo/memory/briefs/2026-12-08.md" || { echo "missing stopped job j2 in brief"; exit 1; }

exit 0
