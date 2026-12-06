#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

runner=checks/harness/run
baseline=checks/harness/baseline.json
[ -x "$runner" ] || fail "missing $runner"
[ -f "$baseline" ] || fail "missing $baseline"

tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

# Passes on current workshop.
out=$("$runner" 2>&1) || fail "checks/harness/run failed on current workshop: $(echo "$out" | tail -n 1)"

# Create a standalone copy of the workshop to test fail-closed and regression detection.
copy="$tmp/ws"
mkdir -p "$copy"
cp -R AGENTS.md CLAUDE.md .cursor .agents checks memory "$copy/"
main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
[ -f "$copy/memory/lessons.md" ] || cp "$main/memory/lessons.md" "$copy/memory/lessons.md"
git -C "$copy" init -q -b main
git -C "$copy" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$copy" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base

# Missing baseline fails closed (exit 2).
mv "$copy/checks/harness/baseline.json" "$copy/checks/harness/baseline.json.bak"
"$runner" --root "$copy" >/dev/null 2>&1
[ $? -eq 2 ] || fail "harness/run did not fail closed (exit 2) when baseline.json was missing"
mv "$copy/checks/harness/baseline.json.bak" "$copy/checks/harness/baseline.json"

# Weakening AGENTS.md (>100 lines) fails with regression and undo hint.
python3 -c 'print("\n".join(["extra rule"] * 60))' >> "$copy/AGENTS.md"
out=$("$runner" --root "$copy" 2>&1) && fail "harness/run passed after AGENTS.md exceeded 100 lines"
printf '%s\n' "$out" | grep -qi 'undo' || fail "harness/run regression output missing undo hint: $out"
git -C "$copy" checkout -- AGENTS.md

# Weakening a skill (removing reviewer/SKILL.md required rule) lowers score and fails.
: > "$copy/.agents/skills/reviewer/SKILL.md"
out=$("$runner" --root "$copy" 2>&1) && fail "harness/run passed after emptying reviewer/SKILL.md"
git -C "$copy" checkout -- .agents/skills/reviewer/SKILL.md

# Weakening memory/lessons.md lowers score and fails.
: > "$copy/memory/lessons.md"
"$runner" --root "$copy" >/dev/null 2>&1 && fail "harness/run passed after emptying memory/lessons.md"
exit 0
