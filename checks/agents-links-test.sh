cd "$(dirname "$0")/.." || exit 1
[ -f checks/agents-links.sh ] || { echo "missing checks/agents-links.sh: nothing catches a path that doesn't exist"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{ cat AGENTS.md; echo '- Old notes live in `notes-old/`.'; } > "$tmp/AGENTS.md"
if out=$(bash checks/agents-links.sh "$tmp/AGENTS.md" 2>&1); then
  echo "agents-links passed an AGENTS.md that names notes-old/, which doesn't exist"
  exit 1
fi
echo "$out" | grep -q 'notes-old/' || { echo "agents-links failed, but didn't name notes-old/: $(echo "$out" | tail -n 1)"; exit 1; }
