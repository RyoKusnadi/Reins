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
sed 's/^Medium\./Lowball./' "$skill/plan-template.md" > "$tmp/plan.md"
if "$skill/check-plan" "$tmp/plan.md" > /dev/null; then
  echo "check-plan passed a risk of Lowball, which isn't Low, Medium or High"
  exit 1
fi
awk '/^## /{done = ($0 == "## Done"); rows = 0}
     done && /^\|/{rows++; if (rows == 1) print; else if (rows == 2) print "| :--- | :--- | :--- |"; next}
     {print}' "$skill/plan-template.md" > "$tmp/plan.md"
grep -q '^| :--- |' "$tmp/plan.md" || { echo "test setup: couldn't build an empty aligned Done table"; exit 1; }
if "$skill/check-plan" "$tmp/plan.md" > /dev/null; then
  echo "check-plan passed a Done table with no rows"
  exit 1
fi
