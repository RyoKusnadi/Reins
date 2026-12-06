#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

gate=.agents/skills/gates/after-edit
[ -x "$gate" ] || fail "missing $gate"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

repo="$tmp/repo"
mkdir -p "$repo/checks/harness" "$repo/research" "$repo/src" "$repo/.agents/skills" "$repo/models"
printf '.reins/\n' > "$repo/.gitignore"
cat > "$repo/AGENTS.md" <<'EOF'
# Reins
## Run the checks
## Stop and ask a human
## Tripwires
## Where things go
EOF
cat > "$repo/checks/harness/run" <<'EOF'
#!/usr/bin/env bash
lines=$(wc -l < AGENTS.md)
[ "$lines" -le 100 ] || { echo "FAIL rulebook: AGENTS.md over 100 lines ($lines). Undo the last rulebook edit."; exit 1; }
echo "harness: 1/1 pass"
EOF
chmod +x "$repo/checks/harness/run"

cp -R .agents/skills/formal-check "$repo/.agents/skills/formal-check"
cp .agents/skills/formal-check/examples/job-board/BoardBuggy.tla "$repo/models/Demo.tla"
cp .agents/skills/formal-check/examples/job-board/BoardBuggy.cfg "$repo/models/Demo.cfg"
sed -i '' 's/MODULE BoardBuggy/MODULE Demo/' "$repo/models/Demo.tla"

cat > "$repo/src/ok.py" <<'EOF'
def add(a, b):
    return a + b
EOF
cat > "$repo/src/ok.sh" <<'EOF'
#!/usr/bin/env bash
echo ok
EOF
cat > "$repo/research/note.md" <<'EOF'
# Note
Just a note.
EOF
git -C "$repo" init -q -b main
git -C "$repo" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$repo" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base

out=$(REINS_MAIN="$repo" "$gate" "$repo/src/ok.py" 2>&1) || fail "after-edit failed clean python file: $out"
[ -z "$out" ] || fail "after-edit was noisy on clean python file: $out"
out=$(REINS_MAIN="$repo" "$gate" "$repo/src/ok.sh" 2>&1) || fail "after-edit failed clean shell file: $out"
out=$(REINS_MAIN="$repo" "$gate" "$repo/research/note.md" 2>&1) || fail "after-edit failed plain note: $out"
[ -z "$(git -C "$repo" status --porcelain)" ] || fail "after-edit dirtied git status on clean edits"

printf 'def broken(:\n  pass\n' > "$repo/src/bad.py"
out=$(REINS_MAIN="$repo" "$gate" "$repo/src/bad.py" 2>&1) && fail "after-edit passed broken python"
[ "$(printf '%s\n' "$out" | wc -l)" -le 5 ] || fail "after-edit output exceeded 5 lines"
printf '%s\n' "$out" | grep -q 'Fix:' || fail "after-edit missing Fix: hint for python: $out"
[ -s "$repo/.reins/logs/after-edit.log" ] || fail "after-edit did not write .reins/logs/after-edit.log"

printf 'if [ -z "$x" ; then\n' > "$repo/src/bad.sh"
REINS_MAIN="$repo" "$gate" "$repo/src/bad.sh" >/dev/null 2>&1 && fail "after-edit passed broken shell"

printf '{bad json\n' > "$repo/src/bad.json"
REINS_MAIN="$repo" "$gate" "$repo/src/bad.json" >/dev/null 2>&1 && fail "after-edit passed broken json"

if command -v node >/dev/null 2>&1; then
  printf 'function broken( {\n' > "$repo/src/bad.js"
  REINS_MAIN="$repo" "$gate" "$repo/src/bad.js" >/dev/null 2>&1 && fail "after-edit passed broken js"
fi

printf 'x = 1   \n' > "$repo/src/ws.py"
out=$(REINS_MAIN="$repo" "$gate" "$repo/src/ws.py" 2>&1) && fail "after-edit passed trailing whitespace"
printf '%s\n' "$out" | grep -q 'Fix:' || fail "after-edit missing Fix: hint for trailing whitespace"
grep -q '   $' "$repo/src/ws.py" || fail "after-edit mutated file in place"

cat > "$repo/checks/demo.sh" <<'EOF'
#!/usr/bin/env bash
echo "demo failed on purpose"
exit 1
EOF
chmod +x "$repo/checks/demo.sh"
REINS_MAIN="$repo" "$gate" "$repo/checks/demo.sh" >/dev/null 2>&1 && fail "after-edit passed failing targeted check"

out=$(REINS_MAIN="$repo" "$gate" "$repo/models/Demo.tla" 2>&1) && fail "after-edit passed broken TLA+ model"
printf '%s\n' "$out" | grep -q 'Fix:' || fail "after-edit missing Fix: hint for broken TLA+ model: $out"

python3 -c 'print("\n".join(["line"] * 110))' >> "$repo/AGENTS.md"
out=$(REINS_MAIN="$repo" "$gate" "$repo/AGENTS.md" 2>&1) && fail "after-edit passed AGENTS.md harness regression"
printf '%s\n' "$out" | grep -q 'Fix:' || fail "after-edit missing Fix: hint on harness regression"

rm -f "$repo/src/bad."* "$repo/src/ws.py" "$repo/checks/demo.sh"
git -C "$repo" checkout -- AGENTS.md
[ -z "$(git -C "$repo" status --porcelain)" ] || fail "after-edit dirtied git status"
exit 0
