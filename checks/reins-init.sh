#!/usr/bin/env bash
# Proves reins init shows first, writes only missing files, runs found commands in the sandbox, and changes nothing twice.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
init="$root/.agents/skills/places/reins-init"
fail() { echo "FAIL: $1"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
tree_sum() { (cd "$1" && find . -path ./.git -prune -o -name __pycache__ -prune -o -type f -print | LC_ALL=C sort | xargs shasum | shasum); }

fresh="$tmp/calc"
mkdir -p "$fresh/tests"
printf 'def add(a, b):\n    return a + b\n' > "$fresh/calc.py"
printf 'import sys, unittest\nsys.path.insert(0, ".")\nfrom calc import add\n\nclass T(unittest.TestCase):\n    def test_add(self):\n        self.assertEqual(add(2, 3), 5)\n' > "$fresh/tests/test_calc.py"

before=$(tree_sum "$fresh")
"$init" --project "$fresh" > "$tmp/out" 2>&1 || fail "the dry run failed: $(tail -n 2 "$tmp/out")"
[ "$(tree_sum "$fresh")" = "$before" ] || fail "the dry run wrote files"
grep -q "would write AGENTS.md" "$tmp/out" || fail "the dry run didn't show its changes"
grep -q "test: python3 -m unittest discover -s tests" "$tmp/out" || fail "the test command wasn't found"

"$init" --project "$fresh" --apply > "$tmp/out" 2>&1 || fail "init failed: $(tail -n 2 "$tmp/out")"
for f in AGENTS.md CLAUDE.md checks/run checks/tests.sh plans/.gitkeep memory/.gitkeep .gitignore .reins/manifest.json; do
  [ -e "$fresh/$f" ] || fail "init didn't write $f"
done
grep -q "python3 -m unittest discover -s tests" "$fresh/AGENTS.md" || fail "AGENTS.md doesn't name the test command"
python3 - "$fresh" <<'PY' || fail "the manifest doesn't match the files written"
import hashlib, json, sys
from pathlib import Path
root = Path(sys.argv[1])
m = json.loads((root / ".reins/manifest.json").read_text())
assert "checks/tests.sh" in m["files"] and m["commands"]["test"].startswith("python3"), m
for rel, digest in m["files"].items():
    assert hashlib.sha256((root / rel).read_bytes()).hexdigest() == digest, rel
PY
(cd "$fresh" && checks/run) > "$tmp/run.out" 2>&1 || fail "checks/run failed after init: $(tail -n 2 "$tmp/run.out")"

before=$(tree_sum "$fresh")
"$init" --project "$fresh" --apply > "$tmp/out" 2>&1 || fail "the second init failed"
[ "$(tree_sum "$fresh")" = "$before" ] || fail "running init twice changed files"
grep -q "nothing to write" "$tmp/out" || fail "the second init didn't say nothing changed"

own="$tmp/own"
mkdir -p "$own"
printf 'my rules\n' > "$own/AGENTS.md"
printf 'my claude notes\n' > "$own/CLAUDE.md"
printf 'node_modules\n' > "$own/.gitignore"
printf 'test:\n\ttouch %s/escaped\n' "$tmp" > "$own/Makefile"
"$init" --project "$own" --apply > "$tmp/out" 2>&1 || fail "init on a project with its own files failed"
[ "$(cat "$own/AGENTS.md")" = "my rules" ] || fail "init overwrote AGENTS.md"
[ "$(cat "$own/CLAUDE.md")" = "my claude notes" ] || fail "init overwrote CLAUDE.md"
[ "$(cat "$own/.gitignore")" = "node_modules" ] || fail "init overwrote .gitignore"
grep -q "needs your yes: CLAUDE.md exists" "$tmp/out" || fail "the CLAUDE.md change wasn't left for a yes"
grep -q "needs your yes: .gitignore exists" "$tmp/out" || fail "the .gitignore change wasn't left for a yes"
grep -q "needs your yes: tripwire or hook .tripwires/." "$tmp/out" || fail "the tripwires weren't left for a yes"
[ -e "$tmp/escaped" ] && fail "a found command wrote outside the project"
grep -q "left out the test command" "$tmp/out" || fail "a failing command wasn't left out"
[ -e "$own/checks/tests.sh" ] && fail "a failing command was written"
(cd "$own" && checks/run) > /dev/null 2>&1 || fail "checks/run failed after a command was left out"

linked="$tmp/linked"
mkdir -p "$linked" "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$linked/checks"
"$init" --project "$linked" --apply > "$tmp/out" 2>&1 && fail "init followed a link out of the project"
[ -z "$(ls -A "$tmp/elsewhere")" ] || fail "init wrote through a link"

"$init" --project "$root" > "$tmp/out" 2>&1 && fail "init ran on the workshop itself"
echo "reins-init ok"
