lines=$(wc -l < AGENTS.md)
[ "$lines" -le 100 ] || { echo "AGENTS.md has $lines lines, the limit is 100"; exit 1; }
for heading in "Run the checks" "Stop and ask a human" "Tripwires" "Where things go"; do
  grep -q "^## $heading" AGENTS.md || { echo "AGENTS.md is missing the section: $heading"; exit 1; }
done
echo "AGENTS.md: $lines lines"
