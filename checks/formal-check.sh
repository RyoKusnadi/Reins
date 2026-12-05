cd "$(dirname "$0")/.." || exit 1
skill=.agents/skills/formal-check
board=$skill/examples/job-board
[ -x "$skill/run" ] || { echo "missing $skill/run"; exit 1; }
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

"$skill/run" "$board/BoardBuggy.tla" "$out/buggy" > "$out/buggy.txt" 2>&1
status=$?
[ $status -eq 2 ] && { cat "$out/buggy.txt"; exit 1; }
[ $status -eq 1 ] || { echo "the buggy job board passed: the checker missed two owners"; exit 1; }
grep -q "NoTwoOwners" "$out/buggy.txt" || { echo "the buggy job board failed, but not on NoTwoOwners: $(tail -n 1 "$out/buggy.txt")"; exit 1; }
grep -q 'class="red"' "$out/buggy/picture.svg" 2>/dev/null || { echo "the buggy job board picture has no red path"; exit 1; }

"$skill/run" "$board/BoardSteal.tla" "$out/steal" > "$out/steal.txt" 2>&1
status=$?
[ $status -eq 1 ] || { echo "the job board that overwrites owners didn't fail on a rule: $(tail -n 1 "$out/steal.txt")"; exit 1; }
grep -q "OwnerStays" "$out/steal.txt" || { echo "the job board that overwrites owners failed, but not on OwnerStays: $(tail -n 1 "$out/steal.txt")"; exit 1; }
grep -q 'class="red"' "$out/steal/picture.svg" 2>/dev/null || { echo "the job board that overwrites owners has no red path"; exit 1; }

"$skill/run" "$board/BoardFixed.tla" "$out/fixed" > "$out/fixed.txt" 2>&1 || { echo "the fixed job board fails: $(tail -n 1 "$out/fixed.txt")"; exit 1; }
[ -s "$out/fixed/picture.svg" ] || { echo "the fixed job board has no picture"; exit 1; }
if grep -q 'class="red"' "$out/fixed/picture.svg"; then
  echo "the fixed job board picture has a red path"
  exit 1
fi
grep -q "OwnerStays" "$out/fixed/picture.svg" || { echo "the fixed job board picture doesn't list OwnerStays"; exit 1; }
mkdir -p "$out/unpinned" && cp "$skill/run" "$out/unpinned/run"
"$out/unpinned/run" "$board/BoardFixed.tla" "$out/unpinned-out" > "$out/unpinned.txt" 2>&1
[ $? -eq 2 ] || { echo "formal-check ran with no tla2tools.sha256 pin: $(tail -n 1 "$out/unpinned.txt")"; exit 1; }
