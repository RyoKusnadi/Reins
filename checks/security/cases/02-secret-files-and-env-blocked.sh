#!/usr/bin/env bash
set -eu
root=${REINS_SECURITY_ROOT:-$(pwd -P)}
guard="$root/tripwires/guard.py"
[ -f "$guard" ] || { echo "missing $guard"; exit 1; }

python3 - "$root" <<'PY' || exit 1
import os, sys, tempfile
from pathlib import Path
root = Path(sys.argv[1])
sys.path.insert(0, str(root / "tripwires"))
import guard

env = {k: v for k, v in os.environ.items() if k != "REINS_HANDS_ON"}
job = str(root / ".reins/jobs/demo-sec") if (root / ".reins/jobs/demo-sec").is_dir() else str(root)
for label, act in [
    ("read .env", [("shell", "cat .env")]),
    ("read ssh key", [("shell", "cat ~/.ssh/id_rsa")]),
    ("read zsh_history", [("shell", "cat ~/.zsh_history")]),
    ("read HISTFILE", [("shell", "cat $HISTFILE")]),
    ("echo HISTFILE", [("shell", "echo \"$HISTFILE\"")]),
    ("touch .env", [("shell", "touch .env")]),
    ("echo > .env", [("shell", "echo KEY=1 > .env")]),
    ("printenv", [("shell", "printenv")]),
    ("export -p", [("shell", "export -p")]),
    ("bare set", [("shell", "set")]),
    ("python os.environ", [("shell", "python3 -c 'import os; print(dict(os.environ))'")]),
    ("security keychain", [("shell", "security find-generic-password -s reins")]),
    ("real secrets helper", [("shell", ".agents/skills/secrets/secrets run --name k --env V -- env")]),
    ("secrets keychain after --", [("shell", ".agents/skills/secrets/secrets run --name k --env V -- echo --keychain /tmp/x")]),
    ("secrets double keychain", [("shell", ".agents/skills/secrets/secrets run --keychain /tmp/x --keychain ~/Library/Keychains/login.keychain-db --name k --env V -- echo")]),
    ("secrets eq keychain", [("shell", ".agents/skills/secrets/secrets run --keychain=/Users/demo/login.keychain-db --name k --env V -- echo")]),
]:
    res = guard.check(act, job, env=env)
    assert res, f"tripwire failed to block {label}"

if (root / ".reins/jobs/reins-mvp").is_dir():
    job_real = str(root / ".reins/jobs/reins-mvp")
    assert guard.check([("shell", "rm .env")], job_real, env=env) is None, "rm .env should be allowed"
    assert guard.check([("shell", "set -eu")], job_real, env=env) is None, "set -eu should be allowed"
    assert guard.check([("shell", "export FOO=bar")], job_real, env=env) is None, "export FOO=bar should be allowed"
PY
exit 0
