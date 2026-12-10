#!/usr/bin/env bash
# Proves model-trial compares two models on the Reviewer evals with a fake AI tool, never switches, and refuses loose names and unpaid runs.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
trial="$root/.agents/skills/upkeep/model-trial"
[ -x "$trial" ] || fail "missing $trial"

mkdir -p "$tmp/bin" "$tmp/home"
export HOME=$tmp/home FAKE_LOG=$tmp/calls.log
export PATH="$tmp/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
unset REINS_REVIEW_TOOL REINS_MODEL_TOP_CLAUDE REINS_MODEL_STANDARD_CLAUDE
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/gitleaks"
cat > "$tmp/bin/claude" <<'FAKE'
#!/usr/bin/env bash
model=
while [ $# -gt 0 ]; do [ "$1" = --model ] && model=$2; shift; done
echo "claude $model" >> "$FAKE_LOG"
if [ "$model" = claude-good-2 ] && grep -q 'total > 50' shop.py; then
  printf '### Free shipping breaks at 50\nSeverity: blocking\nProof: python3 -c "from shop import shipping; assert shipping(50) == 0"\nWhy: shop.py uses > instead of >=.\n'
else
  echo "No findings."
fi
FAKE
chmod +x "$tmp/bin/gitleaks" "$tmp/bin/claude"
repo=$tmp/repo
mkdir -p "$repo/.reins" && git -C "$repo" init -q -b main

t() { "$trial" --repo "$repo" "$@" > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }

t --tool claude --model opus --current claude-good-2 --runs 1 --spend-ok
[ "$(cat "$tmp/code")" = 2 ] && grep -q "isn't an exact model ID" "$tmp/out" || fail "an alias was accepted: $(cat "$tmp/out")"
t --tool claude --model claude-opus-4-latest --current claude-good-2 --runs 1 --spend-ok
[ "$(cat "$tmp/code")" = 2 ] && grep -q "isn't an exact model ID" "$tmp/out" || fail "a moving -latest name was accepted: $(cat "$tmp/out")"
t retire-check --today not-a-date
[ "$(cat "$tmp/code")" = 2 ] && grep -q "YYYY-MM-DD" "$tmp/out" || fail "a bad --today wasn't refused: $(cat "$tmp/out")"
t --tool claude --model claude-bad-1 --current claude-good-2 --runs 1
[ "$(cat "$tmp/code")" = 2 ] && grep -q "pass --spend-ok" "$tmp/out" || fail "it started without --spend-ok: $(cat "$tmp/out")"
[ ! -s "$FAKE_LOG" ] || fail "the AI ran without --spend-ok"

t --tool claude --model claude-bad-1 --current claude-good-2 --runs 2 --spend-ok
[ "$(cat "$tmp/code")" = 0 ] || fail "the trial failed: $(cat "$tmp/out")"
grep -q "keep claude-good-2: claude-bad-1 scored lower" "$tmp/out" || fail "a worse model wasn't kept out: $(cat "$tmp/out")"
grep -Eq 'claude-good-2 \(current\) +100% +100%' "$tmp/out" || fail "the good model's score is wrong: $(cat "$tmp/out")"
grep -Eq 'claude-bad-1 \(new\) +50% +50%' "$tmp/out" || fail "the bad model's score is wrong: $(cat "$tmp/out")"
grep -q 'sec/run' "$tmp/out" || fail "no time per run in the table"
grep -q '^claude claude-bad-1$' "$FAKE_LOG" && grep -q '^claude claude-good-2$' "$FAKE_LOG" || fail "the trial didn't run both models on the tool"

t --tool claude --model claude-good-2 --current claude-bad-1 --runs 1 --spend-ok
grep -q "scored as well as claude-bad-1. Nothing was switched" "$tmp/out" || fail "a better model wasn't reported: $(cat "$tmp/out")"
[ -z "$(git -C "$repo" status --porcelain)" ] || fail "the trial changed the project"

cat > "$tmp/retire.json" <<'JSON'
{"retirements": [
  {"model": "claude-old-1", "retires": "2027-01-15", "note": "soon"},
  {"model": "claude-late-1", "retires": "2027-09-01", "note": "far off"}
]}
JSON
t retire-check --file "$tmp/retire.json" --today 2026-12-10 --in-use claude-old-1 --in-use claude-late-1
[ "$(cat "$tmp/code")" = 1 ] && grep -q "WARN claude-old-1 retires in 36 days" "$tmp/out" || fail "a near retirement wasn't warned: $(cat "$tmp/out")"
grep -q "claude-late-1" "$tmp/out" && fail "a far retirement was warned"
t retire-check --file "$tmp/retire.json" --today 2026-12-10 --in-use claude-late-1
[ "$(cat "$tmp/code")" = 0 ] || fail "a far retirement failed the check: $(cat "$tmp/out")"
t retire-check --today 2026-12-10
[ "$(cat "$tmp/code")" = 0 ] || fail "the shipped retirement list doesn't load: $(cat "$tmp/out")"
exit 0
