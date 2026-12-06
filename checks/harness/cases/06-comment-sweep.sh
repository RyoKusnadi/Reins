#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
sweep="$root/.agents/skills/gates/comment-sweep"
[ -x "$sweep" ] || { echo "missing comment-sweep"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/demo.py" <<'EOF'
# SPDX-License-Identifier: MIT
# Why: atomic (memory/decisions.md#atomic-claim)
def f(x):
    # workaround: temp
    return x + 1  # noqa
EOF
if "$sweep" --check "$tmp/demo.py" >/dev/null 2>&1; then
  echo "comment-sweep missed workaround and # noqa"
  exit 1
fi
"$sweep" --apply "$tmp/demo.py" >/dev/null 2>&1
"$sweep" --check "$tmp/demo.py" >/dev/null 2>&1
grep -q 'SPDX-License-Identifier: MIT' "$tmp/demo.py" || { echo "comment-sweep dropped license"; exit 1; }
grep -q 'memory/decisions.md#atomic-claim' "$tmp/demo.py" || { echo "comment-sweep dropped decision pointer"; exit 1; }
exit 0
