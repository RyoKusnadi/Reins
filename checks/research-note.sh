cd "$(dirname "$0")/.." || exit 1
skill=.agents/skills/researcher
[ -f "$skill/SKILL.md" ] || { echo "missing $skill/SKILL.md"; exit 1; }
[ -x "$skill/check-research" ] || { echo "missing $skill/check-research"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "$1"; exit 1; }

printf '# Tools\n\n- gitleaks scans files for secrets.\n' > "$tmp/no-sources.md"
"$skill/check-research" "$tmp/no-sources.md" > /dev/null && fail "check-research passed a note with no sources"

printf '# Tools\n\n- gitleaks scans files for secrets.\n\n## Sources\n\n- docs, read today\n' > "$tmp/no-links.md"
"$skill/check-research" "$tmp/no-links.md" > /dev/null && fail "check-research passed a Sources part with no link or file"

printf '# Tools\n\n- gitleaks scans files for secrets.\n\n## Sources\n\n- https://github.com/gitleaks/gitleaks\n' > "$tmp/linked.md"
"$skill/check-research" "$tmp/linked.md" > /dev/null || fail "check-research failed a note with a linked source"

printf '# Tools\n\n- gitleaks scans files.\n- Sources: https://github.com/gitleaks/gitleaks\n' > "$tmp/inline.md"
"$skill/check-research" "$tmp/inline.md" > /dev/null || fail "check-research failed a note with an inline Sources line"

printf '# Project\n\n- The runner is short.\n\n## Sources\n\n- `checks/run`\n' > "$tmp/file-source.md"
"$skill/check-research" "$tmp/file-source.md" > /dev/null || fail "check-research failed a note whose source is a project file"

{ printf '# Long\n\n## Sources\n\n- https://example.com\n'; seq 1 300 | sed 's/^/- line /'; } > "$tmp/long.md"
"$skill/check-research" "$tmp/long.md" > /dev/null && fail "check-research passed a 300-line note: notes stay short"

"$skill/check-research" "$tmp/missing.md" > /dev/null 2>&1
[ $? -eq 2 ] || fail "check-research didn't stop on a missing note"
exit 0
