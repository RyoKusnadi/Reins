import json
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAIN = str(HERE.parent)
JOB = MAIN + "/.reins/jobs/demo"
OTHER_JOB = MAIN + "/.reins/jobs/other"

BLOCK, PASS = "block", "pass"

SHELL_CASES = [
    (PASS, MAIN, "ls -la && git status"),
    (PASS, MAIN, "checks/run"),
    (PASS, MAIN, "git worktree add .reins/jobs/demo -b job/demo"),
    (PASS, MAIN, "echo hi > plans/demo/notes.md"),
    (PASS, MAIN, "mkdir -p research/topic"),
    (PASS, MAIN, "grep -rn TODO . > /dev/null 2>&1"),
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
]

FILE_CASES = [
    (PASS, MAIN, "read", "AGENTS.md"),
    (PASS, MAIN, "write", "plans/demo/plan.md"),
    (PASS, MAIN, "write", "memory/diary.md"),
    (PASS, JOB, "write", "src/app.py"),
    (PASS, MAIN, "write", ".reins/jobs/demo/src/app.py"),
    (BLOCK, MAIN, "write", "AGENTS.md"),
    (BLOCK, MAIN, "write", "harness-map/index.html"),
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
    script = HERE / "connectors" / f"{connector}.py"
    return subprocess.run([sys.executable, str(script)], input=json.dumps(event), capture_output=True, text=True, env=env)


def main():
    env = {k: v for k, v in os.environ.items() if k != "REINS_HANDS_ON"}
    cases = [(e, cwd, "shell", cmd) for e, cwd, cmd in SHELL_CASES] + FILE_CASES
    failures = []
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
    sys.exit(1 if failures else 0)


main()
