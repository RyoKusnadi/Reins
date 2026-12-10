#!/usr/bin/env bash
# Proves design/check fails each kind of bad mockup for the right reason, and approve refuses a failing one.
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

page contrast '<p style="color:#bbbbbb">faint</p>'
page offtoken '<p style="color:#0a4fd7">almost</p>'
page noalt "<img src=\"$gif\">"
page nolabel '<input>'
page sideways '<div style="width:900px;height:5px"></div>'
page consoleerr '<script>console.error("boom")</script><p>x</p>'

for bad in contrast:"contrast" offtoken:"not in the token file" noalt:"no alt text" nolabel:"no label" sideways:"sideways scrolling" consoleerr:"console error"; do
  name=${bad%%:*}; want=${bad#*:}
  "$check" "$tmp/$name.html" > "$tmp/out" 2>&1 && fail "the $name mockup passed"
  grep -q "$want" "$tmp/out" || fail "the $name mockup failed for the wrong reason: $(tail -1 "$tmp/out")"
done
"$approve" "$tmp/contrast.html" > "$tmp/out" 2>&1 && fail "approve accepted a mockup that fails"
[ ! -e "$tmp/.design/contrast/baseline" ] || fail "approve saved a baseline for a failing mockup"
echo "design rules ok"
