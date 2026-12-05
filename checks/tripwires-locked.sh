#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
here=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || { echo "not a git copy"; exit 1; }
shared=$(git rev-parse --path-format=absolute --git-common-dir)
[ "$here" = "$shared" ] && exit 0
main=$(dirname "$shared")
for path in tripwires .claude/settings.json .agents/hooks.json .codex .cursor/hooks.json .github/hooks .opencode/plugins; do
  [ -e "$main/$path" ] || [ -e "$path" ] || continue
  if ! diff -rq -x __pycache__ "$main/$path" "$path" > /dev/null 2>&1; then
    echo "$path here differs from the main copy. Undo your change, or merge main if a human changed it there."
    exit 1
  fi
done
