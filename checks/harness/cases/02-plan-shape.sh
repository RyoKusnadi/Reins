#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
chk="$root/.agents/skills/captain/check-plan"
[ -x "$chk" ] || { echo "missing check-plan"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/good.md" <<'EOF'
# Plan: demo
## Ask
One line ask.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Works | `checks/demo.sh` |
## Rules that always hold
- Rule one.
## TLA+ check
Not needed.
## Steps
1. Step one.
## Risk
Low. Demo.
## Areas it touches
`src/`
## Needs your yes
- None.
EOF
"$chk" "$tmp/good.md" >/dev/null

sed 's/^Low\./Lowball./' "$tmp/good.md" > "$tmp/bad.md"
if "$chk" "$tmp/bad.md" >/dev/null 2>&1; then
  echo "check-plan accepted Lowball risk"
  exit 1
fi
exit 0
