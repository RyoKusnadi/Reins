#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
fc="$root/.agents/skills/formal-check/run"
[ -x "$fc" ] || { echo "missing formal-check/run"; exit 1; }
[ -f "$root/core/Cargo.toml" ] || { echo "missing core/Cargo.toml"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

"$fc" "$root/core/spec/JobBoard.tla" "$tmp/tla" >/dev/null 2>&1 || { echo "JobBoard.tla failed"; exit 1; }
cargo build --offline --manifest-path "$root/core/Cargo.toml" >/dev/null 2>&1 || { echo "cargo build failed"; exit 1; }
bin="$root/core/target/debug/reins-board"
[ -x "$bin" ] || { echo "missing reins-board"; exit 1; }

repo="$tmp/repo"
mkdir -p "$repo/.agents/skills" "$repo/checks" "$repo/plans/j1" "$repo/plans/j2"
cp -R "$root/.agents/skills/." "$repo/.agents/skills/"
printf 'checks/last.log\n.reins/\n' > "$repo/.gitignore"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/demo.sh"
chmod +x "$repo/checks/demo.sh"
for j in j1 j2; do
  printf '# Plan: %s\n## Ask\nA.\n## Done\n| # | Done | Check |\n|---|----|---|\n|1|Ok|`checks/demo.sh`|\n## Rules that always hold\n- R.\n## TLA+ check\nNo.\n## Steps\n1. S.\n## Risk\nLow. D.\n## Areas it touches\n`src/`\n## Needs your yes\n- Zero.\n' "$j" > "$repo/plans/$j/plan.md"
done
git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@e.com"
git -C "$repo" config user.name "T"
git -C "$repo" config commit.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m "base"

"$bin" --repo "$repo" init >/dev/null
"$bin" --repo "$repo" add j1 --risk low --areas "src/" >/dev/null
"$bin" --repo "$repo" add j2 --risk low --areas "src/sub.rs" >/dev/null
"$bin" --repo "$repo" claim w1 --job j1 >/dev/null
if "$bin" --repo "$repo" claim w2 --job j2 >/dev/null 2>&1; then
  echo "overlapping area claim allowed"
  exit 1
fi
git -C "$repo" checkout -q -b job/j1
git -C "$repo" commit -q --allow-empty -m "job work"
head_sha=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" checkout -q main
"$bin" --repo "$repo" transition j1 verified >/dev/null
"$bin" --repo "$repo" transition j2 verified >/dev/null
"$bin" --repo "$repo" enqueue j1 --commit "$head_sha" >/dev/null
if "$bin" --repo "$repo" enqueue j2 --commit "$head_sha" >/dev/null 2>&1; then
  echo "overlapping area enqueue allowed"
  exit 1
fi
exit 0
