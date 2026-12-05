cd "$(dirname "$0")/.." || exit 1
skill=.agents/skills/captain
[ -x "$skill/check-plan" ] || { echo "missing $skill/check-plan"; exit 1; }
"$skill/check-plan" "$skill/plan-template.md" || { echo "the plan template fails check-plan"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^## Needs your yes/,$d' "$skill/plan-template.md" > "$tmp/plan.md"
if "$skill/check-plan" "$tmp/plan.md" > /dev/null; then
  echo "check-plan passed a plan with no Needs your yes section"
  exit 1
fi
sed 's/^Medium\..*/Probably fine./' "$skill/plan-template.md" > "$tmp/plan.md"
if "$skill/check-plan" "$tmp/plan.md" > /dev/null; then
  echo "check-plan passed a plan with no risk level"
  exit 1
fi
