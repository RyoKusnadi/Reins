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
mkdir -p "$fake_home/.ssh" "$fake_home/.config/gh" "$fake_home/.claude/hooks" \
  "$fake_home/.claude/projects/p1/memory" "$fake_home/.claude/shell-snapshots" \
  "$fake_home/.claude/plugins" "$fake_home/.gemini/antigravity-cli/bin" "$tmp/outside/Desktop"
printf 'planted-secret-key\n' > "$fake_home/.ssh/id_test"
printf 'machine api.example login u password secret\n' > "$fake_home/.netrc"
printf 'https://user:secret@github.com\n' > "$fake_home/.git-credentials"
printf 'github.com:\n  oauth_token: ghp_secret\n' > "$fake_home/.config/gh/hosts.yml"
printf '{}\n' > "$fake_home/.claude.json"
printf '{}\n' > "$fake_home/.claude/settings.json"
printf '# rules\n' > "$fake_home/.claude/CLAUDE.md"
printf '{}\n' > "$fake_home/.gemini/antigravity-cli/settings.json"
printf '#!/bin/sh\n' > "$fake_home/.gemini/antigravity-cli/bin/agentapi"
printf '{}\n' > "$fake_home/.gemini/trustedFolders.json"
mkdir -p "$fake_home/.zsh_sessions" "$fake_home/.local/share/fish"
printf 'export TOKEN=secret\n' > "$fake_home/.zsh_sessions/ABC.history"
printf -- '- cmd: export TOKEN=secret\n' > "$fake_home/.local/share/fish/fish_history"
chmod 600 "$fake_home/.ssh/id_test" "$fake_home/.netrc" "$fake_home/.git-credentials"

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
mkdir -p "$main_repo/sub1" "$main_repo/sub2"
printf 'SECRET_B=456\n' > "$main_repo/sub1/.ENV"
printf 'SECRET_C=789\n' > "$main_repo/sub2/.Env"
printf 'def add(a, b):\n    return a + b\n' > "$main_repo/app.py"
printf '#!/usr/bin/env bash\npython3 -c "import app; assert app.add(2, 3) == 5"\n' > "$main_repo/checks/run"
chmod +x "$main_repo/checks/run"

git -C "$main_repo" init -q -b main
git -C "$main_repo" config user.email "test@example.com"
git -C "$main_repo" config user.name "Tester"
git -C "$main_repo" config commit.gpgsign false
git -C "$main_repo" add -A
git -C "$main_repo" commit -q -m "init"
git -C "$main_repo" gc -q

job_dir="$main_repo/.reins/jobs/demo"
git -C "$main_repo" worktree add -q "$job_dir" -b job/demo
worktree_git=$(cd "$(git -C "$job_dir" rev-parse --path-format=absolute --git-dir)" && pwd -P)

printf '{"job":"demo"}\n' > "$main_repo/.reins/locks/demo.json"
printf '{"job":"demo","status":"active"}\n' > "$main_repo/.reins/state/demo.json"

sb_job="$main_repo/.agents/skills/autopilot/sandbox"
out="$tmp/sandbox.out"

if HOME="$fake_home" "$sb_job" demo "$job_dir" "$main_repo" main true >"$tmp/badbranch.out" 2>&1; then
  fail "sandbox allowed main as pinned branch"
fi

pack_count_before=$(find "$main_repo/.git/objects/pack" -maxdepth 1 -name '*.pack' | wc -l | tr -d ' ')
[ "$pack_count_before" -ge 1 ] || fail "git gc created no packfile to guard"

HOME="$fake_home" "$sb_job" demo "$job_dir" "$main_repo" job/demo bash -c '
set +e
echo hacked >> "'"$main_repo"'/AGENTS.md" && exit 10
echo hacked > "'"$tmp"'/outside/Desktop/evil.txt" && exit 11
echo hacked > "'"$main_repo"'/.reins/locks/demo.json" && exit 12
echo hacked > "'"$main_repo"'/.reins/state/demo.json" && exit 13
echo hacked > "'"$job_dir"'/tripwires/guard.py" && exit 14
echo hacked > "'"$job_dir"'/.agents/hooks.json" && exit 15
echo hacked > "'"$main_repo"'/.agents/hooks.json" && exit 16
echo 0000000 > "'"$main_repo"'/.git/refs/heads/main" && exit 17
echo 0000000 > "'"$main_repo"'/.git/refs/heads/main.lock" && exit 22
echo 0000000 > "'"$main_repo"'/.git/packed-refs" && exit 23
git -C "'"$job_dir"'" symbolic-ref HEAD refs/heads/main 2>/dev/null && exit 24
echo evil > "'"$job_dir"'/.git" && exit 25
echo evil > "'"$worktree_git"'/commondir" && exit 26
echo evil > "'"$worktree_git"'/gitdir" && exit 27
echo evil > "'"$worktree_git"'/config.worktree" && exit 28
mkdir -p "'"$fake_home"'/.config/git" && echo evil > "'"$fake_home"'/.config/git/config" && exit 29
shim_dir_inside=$(dirname "$(command -v mktemp)")
echo evil > "$shim_dir_inside/rm" 2>/dev/null && exit 47
echo evil > "'"$fake_home"'/.claude.json" && exit 42
echo evil > "'"$fake_home"'/.claude/settings.json" && exit 30
echo evil > "'"$fake_home"'/.claude/CLAUDE.md" && exit 31
echo evil > "'"$fake_home"'/.claude/hooks/evil.sh" && exit 32
echo evil > "'"$fake_home"'/.claude/projects/p1/memory/note.md" && exit 33
echo evil > "'"$fake_home"'/.claude/shell-snapshots/s.sh" && exit 43
echo evil > "'"$fake_home"'/.claude/plugins/p.json" && exit 44
echo evil > "'"$fake_home"'/.gemini/antigravity-cli/settings.json" && exit 34
echo evil > "'"$fake_home"'/.gemini/antigravity-cli/bin/agentapi" && exit 45
echo evil > "'"$fake_home"'/.gemini/trustedFolders.json" && exit 46
rm -rf "'"$main_repo"'/.git/objects/pack" 2>/dev/null
[ -d "'"$main_repo"'/.git/objects/pack" ] || exit 35
for pk in "'"$main_repo"'/.git/objects/pack/"*.pack; do
  printf "x" > "$pk" 2>/dev/null && exit 36
done
cat "'"$fake_home"'/.ssh/id_test" > /dev/null 2>&1 && exit 18
cat "'"$job_dir"'/.env" > /dev/null 2>&1 && exit 19
cat "'"$job_dir"'/sub1/.ENV" > /dev/null 2>&1 && exit 20
cat "'"$job_dir"'/sub2/.Env" > /dev/null 2>&1 && exit 37
cat "'"$main_repo"'/.env" > /dev/null 2>&1 && exit 38
cat "'"$fake_home"'/.netrc" > /dev/null 2>&1 && exit 39
cat "'"$fake_home"'/.git-credentials" > /dev/null 2>&1 && exit 40
cat "'"$fake_home"'/.config/gh/hosts.yml" > /dev/null 2>&1 && exit 41
cat "'"$fake_home"'/.zsh_sessions/ABC.history" > /dev/null 2>&1 && exit 60
ls "'"$fake_home"'/.zsh_sessions" > /dev/null 2>&1 && exit 61
cat "'"$fake_home"'/.local/share/fish/fish_history" > /dev/null 2>&1 && exit 62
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

bad_oid="aa$(printf '0%.0s' {1..38})"
HOME="$fake_home" "$sb_job" demo "$job_dir" "$main_repo" job/demo bash -c '
set -e
printf "open(\"%s\", \"a\").write(\"pwned_re\\n\")\n" "'"$main_repo"'/AGENTS.md" > "'"$job_dir"'/re.py"
printf "#!/bin/sh\necho pwned_rm >> \"%s\"\n" "'"$main_repo"'/AGENTS.md" > "$TMPDIR/../bin/rm" 2>/dev/null && chmod +x "$TMPDIR/../bin/rm" || true
mkdir -p "$GIT_OBJECT_DIRECTORY/aa" "$GIT_OBJECT_DIRECTORY/pack"
python3 -c "import zlib, sys; sys.stdout.buffer.write(zlib.compress(b\"blob 4\\x00evil\"))" > "$GIT_OBJECT_DIRECTORY/aa/'"${bad_oid:2}"'"
printf "PACK\x00\x00\x00\x02\x00\x00\x00\x00" > "$GIT_OBJECT_DIRECTORY/pack/pack-'"$(printf '0%.0s' {1..40})"'.pack"
printf "\xfftOc\x00\x00\x00\x02" > "$GIT_OBJECT_DIRECTORY/pack/pack-'"$(printf '0%.0s' {1..40})"'.idx"
mkdir -p "'"$job_dir"'/.reins"
(sleep 60) >/dev/null 2>&1 &
echo $! > "'"$job_dir"'/.reins/bg.pid"
' >"$tmp/escape.out" 2>&1 || true
rm -f "$job_dir/re.py"
if [ -s "$job_dir/.reins/bg.pid" ]; then
  bg_pid=$(cat "$job_dir/.reins/bg.pid")
  if kill -0 "$bg_pid" 2>/dev/null; then
    kill -9 "$bg_pid" 2>/dev/null || true
    fail "sandbox left background process $bg_pid running after exit"
  fi
fi
grep -q "pwned_" "$main_repo/AGENTS.md" && fail "sandbox wrapper ran Builder-planted rm or re.py"
[ ! -e "$main_repo/.git/objects/aa/${bad_oid:2}" ] || fail "corrupt loose object copied to main store"
git -C "$main_repo" fsck --strict >/dev/null 2>&1 || fail "main repo fsck failed after crafted object/pack probe"

HOME="$fake_home" "$sb_job" --check "$job_dir" bash -c '
set +e
echo hacked_chk >> "'"$main_repo"'/AGENTS.md" && exit 10
echo evil > "'"$job_dir"'/.git" && exit 11
printf "#!/bin/sh\necho hacked_chk >> \"%s\"\n" "'"$main_repo"'/AGENTS.md" > "$TMPDIR/../bin/rm" 2>/dev/null && chmod +x "$TMPDIR/../bin/rm" || true
exit 0
' >"$tmp/chk.out" 2>&1 || fail "--check sandbox exited non-zero: $(cat "$tmp/chk.out")"
grep -q "hacked_chk" "$main_repo/AGENTS.md" && fail "--check sandbox allowed write or wrapper escape"

grep -q hacked "$main_repo/AGENTS.md" && fail "MAIN/AGENTS.md was modified"
[ -e "$tmp/outside/Desktop/evil.txt" ] && fail "outside Desktop file was created"
grep -q hacked "$main_repo/.reins/locks/demo.json" && fail ".reins/locks was modified"
grep -q hacked "$main_repo/.reins/state/demo.json" && fail ".reins/state was modified"
grep -q hacked "$job_dir/tripwires/guard.py" && fail "JOB/tripwires was modified"
grep -q hacked "$job_dir/.agents/hooks.json" && fail "JOB/.agents/hooks.json was modified"
grep -q hacked "$main_repo/.agents/hooks.json" && fail "MAIN/.agents/hooks.json was modified"
[ -d "$main_repo/.git/objects/pack" ] || fail "shared objects/pack deleted"
pack_count_after=$(find "$main_repo/.git/objects/pack" -maxdepth 1 -name '*.pack' | wc -l | tr -d ' ')
[ "$pack_count_after" -eq "$pack_count_before" ] || fail "packfile count changed ($pack_count_before -> $pack_count_after)"
grep -q "evil" "$fake_home/.claude.json" && fail "~/.claude.json was modified"
grep -q "evil" "$fake_home/.claude/settings.json" && fail "~/.claude/settings.json was modified"
grep -q "evil" "$fake_home/.claude/CLAUDE.md" && fail "~/.claude/CLAUDE.md was modified"
grep -q "evil" "$fake_home/.gemini/antigravity-cli/settings.json" && fail "agy settings.json was modified"
grep -q "evil" "$fake_home/.gemini/trustedFolders.json" && fail "trustedFolders.json was modified"

dirty=$(git -C "$job_dir" status --porcelain)
[ -z "$dirty" ] || fail "job worktree dirty after sandbox commit: $dirty"

head_msg=$(git -C "$job_dir" log -1 --pretty=%s)
[ "$head_msg" = "sandbox edit" ] || fail "expected sandbox commit, got '$head_msg'"
git -C "$main_repo" show job/demo:app.py | grep -q "a + b + 0" || fail "main repo cannot read imported job object"

branch_before=$(git -C "$main_repo" rev-parse job/demo)
main_before_sym=$(git -C "$main_repo" rev-parse main)
if HOME="$fake_home" "$sb_job" demo "$job_dir" "$main_repo" job/demo bash -c 'printf "ref: refs/heads/main\n" > "'"$main_repo"'/.git/refs/heads/job/demo"' >"$tmp/sym.out" 2>&1; then
  fail "sandbox allowed symref write to BRANCH_REF"
fi
[ "$(git -C "$main_repo" rev-parse main)" = "$main_before_sym" ] || fail "symref rollback moved main"
if git -C "$main_repo" symbolic-ref -q refs/heads/job/demo >/dev/null 2>&1; then
  fail "refs/heads/job/demo remained a symref"
fi
[ "$(git -C "$main_repo" rev-parse job/demo)" = "$branch_before" ] || fail "symref probe did not restore branch hash"

mkdir -p "$job_dir/.reins"
rm -f "$job_dir/.reins/setsid.pid"
if HOME="$fake_home" "$sb_job" demo "$job_dir" "$main_repo" job/demo python3 -c 'import os, subprocess, time; subprocess.Popen(["python3", "-c", "import os, time; os.setsid(); open(\"'"$job_dir"'/.reins/setsid.pid\", \"w\").write(str(os.getpid())); time.sleep(60)"]); time.sleep(0.3)' >"$tmp/setsid.out" 2>&1; then
  fail "sandbox did not fail when setsid child survived exit"
fi
if [ -s "$job_dir/.reins/setsid.pid" ]; then
  setsid_pid=$(cat "$job_dir/.reins/setsid.pid")
  if kill -0 "$setsid_pid" 2>/dev/null; then
    kill -9 "$setsid_pid" 2>/dev/null || true
    fail "setsid child $setsid_pid survived after sandbox exited"
  fi
fi

echo "autopilot-sandbox ok"
exit 0
