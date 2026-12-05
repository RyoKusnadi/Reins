cd "$(dirname "$0")/.." || exit 1
. checks/helpers/review-demo.sh
[ -x "$skill/break-it" ] || fail "missing $skill/break-it"

# demo_with_tests <dir> <tests>: a change adding can_vote and its tests.
demo_with_tests() {
  make_demo "$1"
  printf 'def can_vote(age, citizen):\n    return age >= 18 and citizen\n' > "$1/age.py"
  printf 'from age import can_vote\n%s\nprint("ok")\n' "$2" > "$1/test_age.py"
  commit_change "$1"
}
snapshot() { (cd "$1" && git status --porcelain && find . -path ./.git -prune -o -type f -print | sort | xargs shasum); }

d=$tmp/good
demo_with_tests "$d" 'assert can_vote(18, True)
assert not can_vote(17, True)
assert not can_vote(30, False)'
before=$(snapshot "$d")
(cd "$d" && "$skill/break-it" "python3 test_age.py") > "$tmp/out.txt" 2>&1 \
  || fail "break-it failed although good tests catch every flip: $(tail -n 1 "$tmp/out.txt")"
grep -q 'caught' "$tmp/out.txt" || fail "break-it didn't say how many flips were caught"
[ "$(snapshot "$d")" = "$before" ] || fail "break-it changed the demo files"

d=$tmp/weak
demo_with_tests "$d" 'assert can_vote(30, True)
assert not can_vote(5, True)'
before=$(snapshot "$d")
(cd "$d" && "$skill/break-it" python3 test_age.py) > "$tmp/out.txt" 2>&1 \
  && fail "break-it passed although the tests miss >= becoming >"
grep 'age.py' "$tmp/out.txt" | grep -q '>=' || fail "break-it didn't name the flip that slipped through: $(tail -n 1 "$tmp/out.txt")"
[ "$(snapshot "$d")" = "$before" ] || fail "break-it changed the demo files"

d=$tmp/broken
demo_with_tests "$d" 'assert can_vote(5, True)'
(cd "$d" && "$skill/break-it" python3 test_age.py) > "$tmp/out.txt" 2>&1 \
  && fail "break-it passed although the tests fail before any flip"
exit 0
