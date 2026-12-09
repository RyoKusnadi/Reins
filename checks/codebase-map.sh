#!/usr/bin/env bash
# Proves the codebase map fits 60 lines with its commit, keeps the Researcher's lines, and the Gardener flags it when the code moves on.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
map="$root/.agents/skills/places/codebase-map"
gardener="$root/.agents/skills/night-run/gardener"
fail() { echo "FAIL: $1"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
g() { git -C "$p" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

p="$tmp/Big Tool"
mkdir -p "$p/src/bin" "$p/docs"
printf '[package]\nname = "big"\nversion = "0.1.0"\n' > "$p/Cargo.toml"
printf 'fn main() {}\n' > "$p/src/main.rs"
printf 'fn main() {}\n' > "$p/src/bin/helper.rs"
printf 'lint:\n\techo ok\nrelease:\n\techo ok\n' > "$p/Makefile"
for i in $(seq 1 120); do mkdir -p "$p/area$((i % 15))"; printf 'x\n' > "$p/area$((i % 15))/f$i.txt"; done
printf 'notes\n' > "$p/docs/guide.md"
g init -q && g add -A && g commit -q -m one || fail "fixture repo failed"
head=$(g rev-parse HEAD)

"$map" --project "$p" > "$tmp/out" 2>&1 || fail "codebase-map failed: $(tail -n 2 "$tmp/out")"
m="$p/research/big-tool-map.md"
[ -f "$m" ] || fail "the map wasn't written to research/<project>-map.md"
[ "$(wc -l < "$m")" -le 60 ] || fail "the map is longer than 60 lines"
grep -q "Written at commit \`$head\`" "$m" || fail "the map doesn't name its commit"
grep -q '^- `src/main.rs`$' "$m" || fail "the entry point wasn't found"
grep -q '^- `src/bin/helper.rs`$' "$m" || fail "the bin entry point wasn't found"
grep -q 'Tests: `cargo test --offline`' "$m" || fail "the test command wasn't listed"
grep -q 'Make targets: `lint`, `release`' "$m" || fail "the make targets weren't listed"
grep -q "only a human moves lines into AGENTS.md" "$m" || fail "the map doesn't say it is only a note"

python3 - "$m" <<'PY'
import sys
p = sys.argv[1]
text = open(p).read().replace("The Researcher writes 3 to 10 lines here: how the parts connect, and where to start reading.", "Start at src/main.rs; helper.rs is a side tool.")
open(p, "w").write(text)
PY
"$map" --project "$p" > /dev/null 2>&1 || fail "the refresh failed"
grep -q "Start at src/main.rs; helper.rs is a side tool." "$m" || fail "a refresh dropped the Researcher's lines"

"$gardener" --repo "$p" --json > "$tmp/g.json" 2>"$tmp/g.err" || fail "gardener failed: $(tail -n 2 "$tmp/g.err")"
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["stale_maps"] == []' "$tmp/g.json" || fail "a fresh map was flagged"

printf 'more\n' >> "$p/docs/guide.md"
g commit -q -am two
"$gardener" --repo "$p" --json > "$tmp/g.json" 2>/dev/null
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["stale_maps"] == []' "$tmp/g.json" || fail "a change to an unwatched file flagged the map"

printf 'fn main() { println!("hi"); }\n' > "$p/src/main.rs"
g commit -q -am three
"$gardener" --repo "$p" --json > "$tmp/g.json" 2>/dev/null
python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["stale_maps"]; assert s and "src/main.rs" in s[0]["changed"], s' "$tmp/g.json" || fail "the Gardener didn't flag a map whose entry point changed"
grep -q "Codebase maps the code has moved past" "$p/memory/gardener.md" || fail "the Gardener report doesn't show the stale map"

plain="$tmp/plain"
mkdir -p "$plain"
printf 'print(1)\n' > "$plain/main.py"
"$map" --project "$plain" --print | grep -q "not a git repo" || fail "a folder without git broke the map"
echo "codebase-map ok"
