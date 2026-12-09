#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

runner=checks/harness/run
baseline=checks/harness/baseline.json
[ -x "$runner" ] || fail "missing $runner"
[ -f "$baseline" ] || fail "missing $baseline"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

out=$("$runner" 2>&1) || fail "checks/harness/run failed on current workshop: $(echo "$out" | tail -n 1)"

copy="$tmp/ws"
mkdir -p "$copy"
cp -R AGENTS.md CLAUDE.md .cursor .agents checks memory "$copy/"
main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
[ -f "$copy/memory/lessons.md" ] || cp "$main/memory/lessons.md" "$copy/memory/lessons.md"
git -C "$copy" init -q -b main
git -C "$copy" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$copy" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base

mv "$copy/checks/harness/baseline.json" "$copy/checks/harness/baseline.json.bak"
"$runner" --root "$copy" >/dev/null 2>&1
[ $? -eq 2 ] || fail "harness/run did not fail closed (exit 2) when baseline.json was missing"
cp "$copy/checks/harness/baseline.json.bak" "$copy/checks/harness/baseline.json"

python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); d["min_score"]=1; open(sys.argv[1],"w").write(json.dumps(d))' "$copy/checks/harness/baseline.json"
"$runner" --root "$copy" >/dev/null 2>&1
[ $? -eq 2 ] || fail "harness/run allowed lowering min_score in evaluated baseline.json"
git -C "$copy" checkout -qb feature
git -C "$copy" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qam "lower baseline"
"$copy/checks/harness/run" >/dev/null 2>&1
[ $? -eq 2 ] || fail "branch's own harness/run allowed lowering min_score relative to main"
git -C "$copy" checkout -q main
git -C "$copy" branch -D -q feature
cp "$copy/checks/harness/baseline.json.bak" "$copy/checks/harness/baseline.json"
rm -f "$copy/checks/harness/baseline.json.bak"

python3 -c 'print("\n".join(["extra rule"] * 60))' >> "$copy/AGENTS.md"
out=$("$runner" --root "$copy" 2>&1) && fail "harness/run passed after AGENTS.md exceeded 100 lines"
printf '%s\n' "$out" | grep -qi 'undo' || fail "harness/run regression output missing undo hint: $out"
git -C "$copy" checkout -- AGENTS.md

for sk in reviewer/SKILL.md captain/SKILL.md gates/SKILL.md; do
  : > "$copy/.agents/skills/$sk"
  "$runner" --root "$copy" >/dev/null 2>&1 && fail "harness/run passed after emptying $sk"
  git -C "$copy" checkout -- ".agents/skills/$sk"
done

: > "$copy/memory/lessons.md"
"$runner" --root "$copy" >/dev/null 2>&1 && fail "harness/run passed after emptying memory/lessons.md"
exit 0
