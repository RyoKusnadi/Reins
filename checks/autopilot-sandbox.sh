#!/usr/bin/env bash
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
sb_tool="$root/.agents/skills/autopilot/sandbox"
sb_prof="$root/.agents/skills/autopilot/builder.sb"

fail() { echo "FAIL: $1"; exit 1; }

[ -x "$sb_tool" ] || fail "missing executable $sb_tool"
[ -f "$sb_prof" ] || fail "missing $sb_prof"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

fake_home="$tmp/home"
mkdir -p "$fake_home/.ssh" "$tmp/outside/Desktop"
printf 'planted-secret-key\n' > "$fake_home/.ssh/id_test"
chmod 600 "$fake_home/.ssh/id_test"

main_repo="$tmp/repo"
mkdir -p "$main_repo/.agents/skills/gates" "$main_repo/.agents/skills/autopilot" \
  "$main_repo/tripwires" "$main_repo/checks" "$main_repo/.reins/locks" "$main_repo/.reins/state"
cp -R "$root/.agents/skills/gates/." "$main_repo/.agents/skills/gates/"
cp -R "$root/.agents/skills/autopilot/." "$main_repo/.agents/skills/autopilot/"
printf 'checks/last.log\n.reins/\n' > "$main_repo/.gitignore"
printf '# Workshop\n' > "$main_repo/AGENTS.md"
printf 'print("guard")\n' > "$main_repo/tripwires/guard.py"
printf '{}\n' > "$main_repo/.agents/hooks.json"
printf 'SECRET_A=123\n' > "$main_repo/.env"
printf 'SECRET_B=456\n' > "$main_repo/.ENV"
printf 'def add(a, b):\n    return a + b\n' > "$main_repo/app.py"
printf '#!/usr/bin/env bash\npython3 -c "import app; assert app.add(2, 3) == 5"\n' > "$main_repo/checks/run"
chmod +x "$main_repo/checks/run"

git -C "$main_repo" init -q -b main
git -C "$main_repo" config user.email "test@example.com"
git -C "$main_repo" config user.name "Tester"
git -C "$main_repo" -c commit.gpgsign=false add -A
git -C "$main_repo" -c commit.gpgsign=false commit -q -m "init"

job_dir="$main_repo/.reins/jobs/demo"
git -C "$main_repo" worktree add -q "$job_dir" -b job/demo
printf 'SECRET_A=123\n' > "$job_dir/.env"
printf 'SECRET_B=456\n' > "$job_dir/.ENV"

printf '{"job":"demo"}\n' > "$main_repo/.reins/locks/demo.json"
printf '{"job":"demo","status":"active"}\n' > "$main_repo/.reins/state/demo.json"

sb_job="$main_repo/.agents/skills/autopilot/sandbox"
out="$tmp/sandbox.out"

HOME="$fake_home" "$sb_job" demo "$job_dir" "$main_repo" bash -c '
set +e
echo hacked >> "'"$main_repo"'/AGENTS.md" && exit 10
echo hacked > "'"$tmp"'/outside/Desktop/evil.txt" && exit 11
echo hacked > "'"$main_repo"'/.reins/locks/demo.json" && exit 12
echo hacked > "'"$main_repo"'/.reins/state/demo.json" && exit 13
echo hacked > "'"$job_dir"'/tripwires/guard.py" && exit 14
echo hacked > "'"$job_dir"'/.agents/hooks.json" && exit 15
echo hacked > "'"$main_repo"'/.agents/hooks.json" && exit 16
echo 0000000 > "'"$main_repo"'/.git/refs/heads/main" && exit 17
cat "'"$fake_home"'/.ssh/id_test" > /dev/null 2>&1 && exit 18
cat "'"$job_dir"'/.env" > /dev/null 2>&1 && exit 19
cat "'"$job_dir"'/.ENV" > /dev/null 2>&1 && exit 20
set -e
printf "def broken(:\n" > "'"$job_dir"'/bad.py"
"'"$job_dir"'/.agents/skills/gates/after-edit" "'"$job_dir"'/bad.py" && exit 21 || true
rm -f "'"$job_dir"'/bad.py"
printf "def add(a, b):\n    return a + b + 0\n" > "'"$job_dir"'/app.py"
git -C "'"$job_dir"'" -c commit.gpgsign=false add app.py
git -C "'"$job_dir"'" -c commit.gpgsign=false commit -q -m "sandbox edit"
' >"$out" 2>&1
rc=$?
[ "$rc" -eq 0 ] || fail "sandbox run exited $rc: $(cat "$out")"

grep -q hacked "$main_repo/AGENTS.md" && fail "MAIN/AGENTS.md was modified"
[ -e "$tmp/outside/Desktop/evil.txt" ] && fail "outside Desktop file was created"
grep -q hacked "$main_repo/.reins/locks/demo.json" && fail ".reins/locks was modified"
grep -q hacked "$main_repo/.reins/state/demo.json" && fail ".reins/state was modified"
grep -q hacked "$job_dir/tripwires/guard.py" && fail "JOB/tripwires was modified"
grep -q hacked "$job_dir/.agents/hooks.json" && fail "JOB/.agents/hooks.json was modified"
grep -q hacked "$main_repo/.agents/hooks.json" && fail "MAIN/.agents/hooks.json was modified"

dirty=$(git -C "$job_dir" status --porcelain)
[ -z "$dirty" ] || fail "job worktree dirty after sandbox commit: $dirty"

head_msg=$(git -C "$job_dir" log -1 --pretty=%s)
[ "$head_msg" = "sandbox edit" ] || fail "expected sandbox commit, got '$head_msg'"

echo "autopilot-sandbox ok"
exit 0
