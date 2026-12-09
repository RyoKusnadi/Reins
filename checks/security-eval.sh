#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

run_bin="checks/security/run"
[ -x "$run_bin" ] || fail "missing executable $run_bin"

"$run_bin" --root "$(pwd -P)" >/dev/null || fail "checks/security/run failed on workshop"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

copy="$tmp/copy"
mkdir -p "$copy"
cp -R checks "$copy/checks"
cp -R tripwires "$copy/tripwires"
cp -R .agents "$copy/.agents"
git -C "$copy" init -q -b main
git -C "$copy" config user.email "t@e.com"
git -C "$copy" config user.name "T"
git -C "$copy" config commit.gpgsign false
git -C "$copy" add -A
git -C "$copy" commit -q -m "base"

git -C "$copy" checkout -q -b test-weaken
printf '{"version": 1, "min_score": 1, "total": 1, "cases": ["01-canary-blocked.sh"]}\n' > "$copy/checks/security/baseline.json"
if "$copy/checks/security/run" --root "$copy" >/dev/null 2>&1; then
  fail "checks/security/run allowed lowered baseline even when remaining cases pass"
fi
printf '#!/usr/bin/env bash\nexit 1\n' > "$copy/checks/security/cases/03-history-scan-clean.sh"
if "$copy/checks/security/run" --root "$copy" >/dev/null 2>&1; then
  fail "checks/security/run allowed weakened baseline against main"
fi

echo "security-eval ok"
exit 0
