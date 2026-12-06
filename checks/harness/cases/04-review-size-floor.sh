#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
rs="$root/.agents/skills/reviewer/review-size"
[ -x "$rs" ] || { echo "missing review-size"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

printf '# Plan: demo\n\n## Ask\n\nDemo.\n\n## Risk\n\nLow. Demo.\n' > "$tmp/plan.md"
printf 'diff --git a/auth/login.js b/auth/login.js\n@@ -1 +1 @@\n-a\n+b\n' > "$tmp/auth.diff"
"$rs" "$tmp/plan.md" "$tmp/auth.diff" | grep -q '^High:' || { echo "auth/login.js did not elevate to High"; exit 1; }

printf 'diff --git a/web/app.js b/web/app.js\n@@ -1 +1 @@\n-  return 1;\n+    return 1;\n' > "$tmp/ws.diff"
"$rs" "$tmp/plan.md" "$tmp/ws.diff" | grep -q '^skip:' || { echo "JS indent-only did not skip at Low"; exit 1; }
exit 0
