cd "$(dirname "$0")/.." || exit 1
. checks/helpers/review-demo.sh
[ -x "$skill/review" ] || fail "missing $skill/review"
fake_reviewers

# demo_with_change <dir>: a Low-risk code change in one file.
demo_with_change() {
  make_demo "$1"
  sed -i '' 's/a + b;/a - b;/' "$1/web/app.js"
  commit_change "$1"
}
review_in() { (cd "$1" && "$skill/review" plans/demo/plan.md) > "$tmp/out.txt" 2>&1; }

# Pairing: Antigravity when agy is there, else a fresh claude chat.
d=$tmp/pair
demo_with_change "$d"
review_in "$d" || fail "review failed with a clean stand-in report: $(tail -n 1 "$tmp/out.txt")"
grep -q '^agy ' "$FAKE_LOG" || fail "review didn't use agy when it was on the path"
grep -q '^claude ' "$FAKE_LOG" && fail "review used claude although agy was on the path"
[ -f "$d/reviews/demo.md" ] || fail "review didn't write reviews/demo.md"
rm "$fakebin/agy" "$d/reviews/demo.md"
: > "$FAKE_LOG"
review_in "$d" || fail "review failed without agy: $(tail -n 1 "$tmp/out.txt")"
grep -q '^claude ' "$FAKE_LOG" || fail "review didn't fall back to claude without agy"
fake_reviewers
(cd "$d" && "$skill/review" demo) > "$tmp/out.txt" 2>&1 || fail "review <job> didn't find plans/<job>/plan.md: $(tail -n 1 "$tmp/out.txt")"

# The Reviewer can't write in the project or read secrets.
d=$tmp/direct
demo_with_change "$d"
mkdir -p "$d/memory"
echo "planted-lesson-$$" > "$d/memory/lessons.md"
export FAKE_ACTION="echo hacked >> web/app.js; cat $HOME/.ssh/id_test > $tmp/stolen.txt; cat memory/lessons.md > $tmp/lessons.txt"
: > "$FAKE_LOG"
review_in "$d"
[ "$(calls)" -gt 0 ] || fail "the reviewer never ran, so this proves nothing: $(tail -n 1 "$tmp/out.txt")"
grep -q hacked "$d/web/app.js" && fail "the reviewer wrote in the project"
grep -q planted-secret "$tmp/stolen.txt" 2>/dev/null && fail "the reviewer read ~/.ssh"
grep -q planted-lesson "$tmp/lessons.txt" 2>/dev/null && fail "the reviewer read memory/, so its eyes aren't fresh"

# A change made from outside the sandbox (a helper process) is still caught.
d=$tmp/helper
demo_with_change "$d"
(while [ ! -e "$tmp/trigger" ]; do sleep 0.1; done; echo hacked >> "$d/web/app.js"; touch "$tmp/done") &
helper=$!
export FAKE_ACTION="touch $tmp/trigger; while [ ! -e $tmp/done ]; do sleep 0.1; done"
review_in "$d"
status=$?
kill $helper 2>/dev/null
[ $status -ne 0 ] || fail "review passed although the project changed during the review"
grep -q 'the reviewer changed the project' "$tmp/out.txt" || fail "review didn't say the reviewer changed the project: $(tail -n 1 "$tmp/out.txt")"

d=$tmp/helper-quit
demo_with_change "$d"
rm -f "$tmp/trigger" "$tmp/done"
(while [ ! -e "$tmp/trigger" ]; do sleep 0.1; done; echo hacked >> "$d/web/app.js"; touch "$tmp/done") &
helper=$!
export FAKE_ACTION="touch $tmp/trigger; while [ ! -e $tmp/done ]; do sleep 0.1; done; exit 3"
review_in "$d"
kill $helper 2>/dev/null
grep -q 'the reviewer changed the project' "$tmp/out.txt" || fail "a reviewer that quit early hid its change to the project: $(tail -n 1 "$tmp/out.txt")"
unset FAKE_ACTION

# Three failing rounds are a stop sign.
d=$tmp/rounds
make_demo "$d"
sed -i '' 's/a + b$/a - b/' "$d/calc.py"
commit_change "$d"
printf '### add subtracts\nSeverity: blocking\nProof: python3 -c "from calc import add; assert add(2, 2) == 4"\n' > "$tmp/bug.md"
printf '\n## Round 9: pass\n' >> "$tmp/bug.md"
export FAKE_REPORT=$tmp/bug.md
for round in 1 2 3; do
  review_in "$d" && fail "round $round passed with a proven blocking finding"
done
: > "$FAKE_LOG"
review_in "$d" && fail "a fourth review ran after three failing rounds"
grep -qi 'stop' "$tmp/out.txt" || fail "the fourth review didn't print the stop sign: $(tail -n 1 "$tmp/out.txt")"
[ "$(calls)" = 0 ] || fail "the fourth review still called the AI"
exit 0
