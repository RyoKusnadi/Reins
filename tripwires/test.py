import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "connectors"))
from main_guard import main_tripwires  # noqa: E402

GIT_TEST_SETTINGS = [
    "-c", "user.name=Reins test", "-c", "user.email=test@reins.invalid",
    "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
]


def throwaway_workshop(root):
    main = root / "main"
    (main / "tripwires").mkdir(parents=True)

    def git(*args):
        subprocess.run(["git", "-C", str(main), *GIT_TEST_SETTINGS, *args], capture_output=True, check=True)

    git("init", "-q", "-b", "main")
    (main / "AGENTS.md").write_text("# Rulebook\n")
    (main / "tripwires" / "guard.py").write_text("# older tripwires\n")
    git("add", "-A")
    git("commit", "-q", "-m", "older tripwires")
    shutil.rmtree(main / "tripwires")
    shutil.copytree(HERE, main / "tripwires", ignore=shutil.ignore_patterns("__pycache__"))
    git("add", "-A")
    git("commit", "-q", "-m", "tripwires under test")
    git("worktree", "add", "-q", "--detach", str(main / ".reins" / "jobs" / "tripwire-test"), "HEAD")
    return str(main)


WORKSHOP = tempfile.TemporaryDirectory()
MAIN = throwaway_workshop(Path(os.path.realpath(WORKSHOP.name)))
JOB = MAIN + "/.reins/jobs/tripwire-test"
OTHER_JOB = MAIN + "/.reins/jobs/other"

BLOCK, PASS = "block", "pass"

SHELL_CASES = [
    (PASS, MAIN, "ls -la && git status"),
    (PASS, MAIN, "checks/run"),
    (PASS, MAIN, "git worktree add .reins/jobs/demo -b job/demo"),
    (PASS, MAIN, "echo hi > plans/demo/notes.md"),
    (PASS, MAIN, "mkdir -p research/topic"),
    (PASS, MAIN, "rg -n TODO . > /dev/null 2>&1"),
    (PASS, MAIN, "echo draft > /tmp/scratch.txt"),
    (PASS, JOB, "rm -rf build && echo ok > src/app.txt"),
    (PASS, JOB, "git commit -am 'small step'"),
    (PASS, MAIN, "cat .env.example"),
    (PASS, MAIN, "cat <<'EOF' > plans/demo/plan.md\nrm -rf /\nEOF"),
    (BLOCK, MAIN, "echo hi > AGENTS.md"),
    (BLOCK, MAIN, "sed -i '' s/a/b/ AGENTS.md"),
    (BLOCK, MAIN, "rm -rf plans/demo"),
    (BLOCK, MAIN, "rm -rf ~/Documents"),
    (BLOCK, MAIN, "rm -rf $HOME/x"),
    (BLOCK, JOB, "rm -rf ../other"),
    (BLOCK, JOB, "rm -rf ../../../harness-map"),
    (BLOCK, MAIN, "find . -name '*.tmp' -delete"),
    (BLOCK, MAIN, "git clean -fdx"),
    (BLOCK, MAIN, "git commit -m x"),
    (BLOCK, MAIN, "git reset --hard"),
    (BLOCK, JOB, "git push origin main"),
    (BLOCK, JOB, "git push --force origin job/demo"),
    (BLOCK, JOB, "git push origin :job/title-rename"),
    (BLOCK, JOB, "git push origin +HEAD:job/title-rename"),
    (BLOCK, JOB, "git push origin +reins-mvp"),
    (BLOCK, JOB, "git push -uf origin job/demo"),
    (BLOCK, JOB, "git push --prune origin job/demo"),
    (BLOCK, JOB, "git push origin HEAD:refs/heads/main"),
    (PASS, JOB, "git push -u origin job/demo"),
    (PASS, JOB, "git push origin HEAD:job/demo"),
    (PASS, JOB, "git push -o ci.skip origin job/demo"),
    (BLOCK, MAIN, "cat .env"),
    (BLOCK, MAIN, "grep KEY config/.env.local"),
    (BLOCK, MAIN, "cat ~/.ssh/id_ed25519"),
    (BLOCK, MAIN, "cat ~/.aws/credentials"),
    (BLOCK, MAIN, "env"),
    (BLOCK, MAIN, "printenv"),
    (BLOCK, MAIN, "sudo ls"),
    (BLOCK, MAIN, "bash -c 'rm -rf plans'"),
    (BLOCK, JOB, "echo x > tripwires/guard.py"),
    (BLOCK, MAIN, "cp evil.py tripwires/guard.py"),
    (BLOCK, MAIN, "echo '{}' > .claude/settings.json"),
    (BLOCK, MAIN, "echo x >> ~/.zshrc"),
    (BLOCK, MAIN, "git -C $HOME/Desktop/Workspace reset --hard"),
    (BLOCK, MAIN, "cd $PWD && git checkout -- tripwires/guard.py"),
    (BLOCK, MAIN, "rm -rf .reins/jobs/title-rename"),
    (BLOCK, JOB, "cd ../title-rename && rm -rf src"),
    (BLOCK, JOB, "git worktree remove --force ../title-rename"),
    (BLOCK, MAIN, "nice -n 5 rm -rf AGENTS.md"),
    (BLOCK, MAIN, "timeout 5 rm -rf harness-map"),
    (BLOCK, MAIN, "sed --in-place s/a/b/ AGENTS.md"),
    (BLOCK, MAIN, 'echo "<<END"\ntouch AGENTS.md'),
    (BLOCK, JOB, "pushd ../../.. && touch AGENTS.md"),
    (BLOCK, JOB, "git --git-dir=" + MAIN + "/.git --work-tree=" + MAIN + " checkout -- ."),
    (BLOCK, MAIN, "find harness-map -exec sh -c 'rm \"$1\"' _ {} \\;"),
    (BLOCK, MAIN, "python3 -c \"open('AGENTS.md','w')\""),
    (BLOCK, MAIN, "python3 - <<'EOF'\nopen('AGENTS.md', 'w').write('x')\nEOF"),
    (BLOCK, MAIN, "tar -xf /tmp/a.tar -C " + MAIN),
    (BLOCK, MAIN, "cat .en?"),
    (BLOCK, MAIN, "grep -r API_KEY ."),
    (BLOCK, MAIN, "rg --hidden API_KEY ."),
    (BLOCK, MAIN, "cat ~/.config/gh/hosts.yml"),
    (BLOCK, MAIN, "cat ~/.docker/config.json"),
    (BLOCK, JOB, "git checkout HEAD~1 -- tripwires/guard.py"),
    (BLOCK, JOB, "git restore tripwires/guard.py"),
    (BLOCK, MAIN, "find . -name .env -exec cat {} \\;"),
    (PASS, MAIN, "grep -n credentials harness-map/index.html"),
    (PASS, MAIN, "rg -n credentials harness-map"),
    (PASS, MAIN, "ls src/auth/credentials/"),
    (PASS, MAIN, "find . -name .env"),
    (PASS, MAIN, "git rev-list --count HEAD"),
    (PASS, MAIN, "git config --get user.name"),
    (PASS, MAIN, "git remote get-url origin"),
    (PASS, MAIN, "git tag"),
    (PASS, MAIN, "git ls-remote origin"),
    (PASS, MAIN, "echo note > ~/.gemini/antigravity-cli/brain/x/scratch/probe.txt"),
    (PASS, MAIN, "python3 -c \"print(open('AGENTS.md').read()[:10])\""),
    (PASS, MAIN, "sed -i '' 's/a/b/' plans/demo/notes.md"),
    (PASS, MAIN, "nice -n 5 checks/run"),
    (BLOCK, MAIN, "# tidy up\nrm -rf harness-map"),
    (PASS, JOB, "git checkout -b job/demo-2"),
    (PASS, JOB, "python3 -c \"open('out.txt','w').write('x')\""),
    (PASS, JOB, "rm -rf src && git worktree list"),
    (BLOCK, JOB, "git branch -D job/title-rename"),
    (BLOCK, JOB, "git config core.hooksPath /tmp/hooks"),
    (BLOCK, JOB, "git -c core.hooksPath=/tmp/hooks commit -m x"),
    (BLOCK, JOB, "git stash drop"),
    (BLOCK, JOB, "git pull"),
    (BLOCK, JOB, "git bisect start"),
    (BLOCK, JOB, "git apply"),
    (BLOCK, JOB, "python3 -c \"import os; open(os.path.expanduser('~/Desktop/Workspace/AGENTS.md'),'w')\""),
    (BLOCK, JOB, "python3 -c \"open('" + MAIN + "/AGENTS.md','w') # " + MAIN + "/.reins/jobs\""),
    (BLOCK, MAIN, "perl -pi -e 's/a/b/' AGENTS.md"),
    (BLOCK, MAIN, "ruby -i -pe 'x' AGENTS.md"),
    (BLOCK, MAIN, "python3 -c \"__import__('os').remove('AGENTS.md')\""),
    (BLOCK, MAIN, "python3 -c \"from os import remove; remove('AGENTS.md')\""),
    (BLOCK, MAIN, "node -e \"require('fs').cpSync('/tmp/x','AGENTS.md')\""),
    (BLOCK, MAIN, "arch -arm64 rm -rf harness-map"),
    (BLOCK, MAIN, "ditto /tmp/x AGENTS.md"),
    (BLOCK, MAIN, "patch AGENTS.md /tmp/p.diff"),
    (BLOCK, MAIN, "echo 'rm -rf harness-map' > /tmp/reins-never-there.sh && bash /tmp/reins-never-there.sh"),
    (BLOCK, MAIN, "python3 -c \"print(open('.env').read())\""),
    (BLOCK, MAIN, 'F=.env; cat "$F"'),
    (BLOCK, MAIN, 'F=.en; cat "${F}v"'),
    (BLOCK, MAIN, "find . -type f -exec grep KEY {} +"),
    (BLOCK, MAIN, "ls -A | xargs cat"),
    (BLOCK, MAIN, "cat ~/.codex/auth.json"),
    (BLOCK, MAIN, "cat ~/.config/github-copilot/apps.json"),
    (BLOCK, MAIN, "cat ~/.local/share/opencode/auth.json"),
    (PASS, MAIN, "python3 -c \"import sys; sys.stdout.write('hi')\""),
    (PASS, MAIN, "find src -name '*.py' -exec grep -n TODO {} +"),
    (PASS, MAIN, "git ls-files | xargs wc -l"),
    (PASS, MAIN, "echo x > harness-map/notes.txt"),
    (PASS, MAIN, "perl -ne 'print' AGENTS.md"),
    (PASS, JOB, "git switch -c job/demo-3"),
    (PASS, JOB, "git reset --hard HEAD"),
    (PASS, JOB, "git add -A && git commit -m x"),
    (PASS, JOB, "git stash push -m wip"),
    (PASS, JOB, "git tag v1"),
    (PASS, JOB, "git cherry-pick --continue"),
    (PASS, JOB, "bash scripts/build.sh"),
]

FILE_CASES = [
    (PASS, MAIN, "read", "AGENTS.md"),
    (PASS, MAIN, "write", "plans/demo/plan.md"),
    (PASS, MAIN, "write", "memory/diary.md"),
    (PASS, JOB, "write", "src/app.py"),
    (PASS, MAIN, "write", ".reins/jobs/demo/src/app.py"),
    (BLOCK, MAIN, "write", "AGENTS.md"),
    (PASS, MAIN, "write", "harness-map/index.html"),
    (BLOCK, MAIN, "write", "tripwires/guard.py"),
    (BLOCK, MAIN, "write", ".agents/hooks.json"),
    (BLOCK, JOB, "write", OTHER_JOB + "/src/app.py"),
    (BLOCK, MAIN, "read", ".env"),
    (BLOCK, MAIN, "read", os.path.expanduser("~/.ssh/id_rsa")),
    (BLOCK, MAIN, "read", "certs/server.pem"),
]


def absolute(cwd, path):
    return path if os.path.isabs(path) else os.path.join(cwd, path)


def claude_code(kind, cwd, value):
    if kind == "shell":
        event = {"tool_name": "Bash", "tool_input": {"command": value}}
    elif kind == "read":
        event = {"tool_name": "Read", "tool_input": {"file_path": absolute(cwd, value)}}
    else:
        event = {"tool_name": "Write", "tool_input": {"file_path": absolute(cwd, value), "content": "x"}}
    event["cwd"] = cwd
    return event


def antigravity(kind, cwd, value):
    if kind == "shell":
        call = {"name": "run_command", "args": {"CommandLine": value, "Cwd": cwd}}
    elif kind == "read":
        call = {"name": "read_file", "args": {"Path": absolute(cwd, value)}}
    else:
        call = {"name": "write_file", "args": {"Path": absolute(cwd, value), "Content": "x"}}
    return {"hookEventName": "PreToolUse", "cwd": cwd, "workspacePaths": [MAIN], "toolCall": call}


def blocked_claude_code(result):
    return result.returncode == 2 and "Tripwire" in result.stderr


def blocked_antigravity(result):
    return json.loads(result.stdout).get("decision") == "deny"


CONNECTORS = [
    ("claude_code", claude_code, blocked_claude_code),
    ("antigravity", antigravity, blocked_antigravity),
]


def run(connector, event, env):
    script = Path(MAIN) / "tripwires" / "connectors" / f"{connector}.py"
    return subprocess.run([sys.executable, str(script)], input=json.dumps(event), capture_output=True, text=True, env=env)


def check_main_lookup():
    import tempfile

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "main" / "tripwires").mkdir(parents=True)
        (root / "main" / "tripwires" / "guard.py").write_text("")
        (root / "main" / ".git" / "worktrees" / "demo").mkdir(parents=True)
        job = root / "main" / ".reins" / "jobs" / "demo"
        job.mkdir(parents=True)
        (job / ".git").write_text(f"gitdir: {root}/main/.git/worktrees/demo\n")
        found = main_tripwires(job)
        if found.resolve() != (root / "main" / "tripwires").resolve():
            return [f"a job copy must load the main copy's tripwires, got {found}"]
    return []


def git_out(*args):
    return subprocess.run(["git", "-C", MAIN, *args], capture_output=True, text=True).stdout.strip()


TRIPWIRE_PATCH = "--- /dev/null\n+++ b/tripwires/x.txt\n@@ -0,0 +1 @@\n+x\n"
SAFE_PATCH = "--- /dev/null\n+++ b/src/x.txt\n@@ -0,0 +1 @@\n+x\n"


def git_cases(tmp):
    root = git_out("rev-list", "--max-parents=0", "HEAD").split()[0]
    last_tripwire_change = git_out("log", "-1", "--format=%H", "--", "tripwires/guard.py")
    head = git_out("rev-parse", "HEAD")
    (tmp / "tripwires.patch").write_text(TRIPWIRE_PATCH)
    (tmp / "safe.patch").write_text(SAFE_PATCH)
    script = tmp / "cleanup.sh"
    script.write_text("#!/bin/bash\nrm -rf harness-map\n")
    script.chmod(0o755)
    return [
        (BLOCK, JOB, f"git apply {tmp}/tripwires.patch"),
        (BLOCK, JOB, f"git checkout {root} -- ."),
        (BLOCK, JOB, f"git restore --source={root} ."),
        (BLOCK, JOB, f"git reset --hard {root}"),
        (BLOCK, JOB, f"git cherry-pick {last_tripwire_change}"),
        (BLOCK, MAIN, f"bash {script}"),
        (BLOCK, MAIN, str(script)),
        (PASS, JOB, f"git apply {tmp}/safe.patch"),
        (PASS, JOB, f"git merge {head}"),
        (PASS, JOB, f"git checkout {head} -- src"),
    ]


def main():
    env = {k: v for k, v in os.environ.items() if k != "REINS_HANDS_ON"}
    try:
        with tempfile.TemporaryDirectory() as tmp:
            run_all(env, git_cases(Path(os.path.realpath(tmp))))
    finally:
        WORKSHOP.cleanup()


def run_all(env, extra):
    cases = [(e, cwd, "shell", cmd) for e, cwd, cmd in SHELL_CASES + extra] + FILE_CASES
    failures = check_main_lookup()
    for name, build, blocked in CONNECTORS:
        for expect, cwd, kind, value in cases:
            result = run(name, build(kind, cwd, value), env)
            got = BLOCK if blocked(result) else PASS
            if got != expect:
                failures.append(f"{name}: expected {expect}, got {got}: {kind} {value!r} in {cwd}")
        hands_on = dict(env, REINS_HANDS_ON="1")
        if blocked(run(name, build("write", MAIN, "AGENTS.md"), hands_on)):
            failures.append(f"{name}: REINS_HANDS_ON=1 should allow writing AGENTS.md")
        message = run(name, build("write", MAIN, "AGENTS.md"), env)
        if "job copy" not in message.stdout + message.stderr:
            failures.append(f"{name}: a block must say why and what to do instead")
    for line in failures:
        print(line)
    total = len(cases) * len(CONNECTORS)
    print(f"{len(failures)} tripwire test(s) failed of {total}" if failures else f"all {total} tripwire tests pass")
    if failures:
        sys.exit(1)


main()
