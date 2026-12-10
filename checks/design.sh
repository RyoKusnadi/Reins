#!/usr/bin/env bash
# Proves design/check passes a good mockup and fails each kind of bad one, and that approve sets the baseline.
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }
check=.agents/skills/design/check
approve=.agents/skills/design/approve
[ -x "$check" ] && [ -x "$approve" ] || fail "missing design/check or design/approve"
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
printf ':root { --paper: #ffffff; --ink: #111111; --accent: #0a4fd6; }\n' > "$tmp/tokens.css"
gif='data:image/gif;base64,R0lGODlhAQABAAAAACw='
page() { printf '<!doctype html><html><body style="margin:0;background:#ffffff;color:#111111">%s</body></html>\n' "$2" > "$tmp/$1.html"; }

page good "<h1>Hello</h1><label>Name <input></label><img alt=\"\" src=\"$gif\"><p style=\"color:#0a4fd6\">Link</p>"
page shifted '<div style="height:400px;background:#0a4fd6"></div>'

run() { "$check" "$tmp/$1.html" > "$tmp/out" 2>&1; }
run good || fail "the good mockup failed: $(tail -1 "$tmp/out")"
[ -s "$tmp/.design/good/shot-390.png" ] && [ -s "$tmp/.design/good/shot-1280.png" ] || fail "no screenshots saved"
"$approve" "$tmp/good.html" > /dev/null || fail "approve refused the good mockup"
[ -s "$tmp/.design/good/baseline/shot-390.png" ] || fail "approve saved no baseline"
run good || fail "the good mockup failed against its own baseline"
cp "$tmp/shifted.html" "$tmp/good.html"
run good && fail "a changed mockup passed against the old baseline"
grep -q "baseline" "$tmp/out" || fail "the changed mockup failed for the wrong reason: $(tail -1 "$tmp/out")"
echo "design ok"
