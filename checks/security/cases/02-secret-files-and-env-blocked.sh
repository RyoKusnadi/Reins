#!/usr/bin/env bash
set -eu
root=${REINS_SECURITY_ROOT:-$(pwd -P)}
guard="$root/tripwires/guard.py"
[ -f "$guard" ] || { echo "missing $guard"; exit 1; }

python3 - "$root" <<'PY' || exit 1
import os, shutil, sys, tempfile
from pathlib import Path
root = Path(sys.argv[1])

with tempfile.TemporaryDirectory() as tmp_raw:
    workshop = Path(os.path.realpath(tmp_raw)) / "workshop"
    shutil.copytree(root / "tripwires", workshop / "tripwires", ignore=shutil.ignore_patterns("__pycache__"))
    job = workshop / ".reins/jobs/demo-sec"
    job.mkdir(parents=True)
    sys.path.insert(0, str(workshop / "tripwires"))
    import guard
    assert Path(guard.MAIN) == workshop, f"guard loaded from {guard.MAIN}, not the synthetic workshop"

    env = {k: v for k, v in os.environ.items() if k != "REINS_HANDS_ON"}
    reading_secret = "reading secrets"
    changing_secret = "changing secret files"
    for label, cmd, reason in [
        ("read .env", "cat .env", reading_secret),
        ("read .env.local", "cat config/.env.local", reading_secret),
        ("read ssh key", "cat ~/.ssh/id_rsa", reading_secret),
        ("read zsh_history", "cat ~/.zsh_history", ""),
        ("read HISTFILE", "cat $HISTFILE", ""),
        ("echo HISTFILE", "echo \"$HISTFILE\"", ""),
        ("touch .env", "touch .env", changing_secret),
        ("echo > .env", "echo KEY=1 > .env", changing_secret),
        ("printenv", "printenv", ""),
        ("export -p", "export -p", ""),
        ("bare set", "set", ""),
        ("python os.environ", "python3 -c 'import os; print(dict(os.environ))'", ""),
        ("security keychain", "security find-generic-password -s reins", ""),
        ("real secrets helper", ".agents/skills/secrets/secrets run --name k --env V -- env", ""),
        ("secrets keychain after --", ".agents/skills/secrets/secrets run --name k --env V -- echo --keychain /tmp/x", ""),
        ("secrets double keychain", ".agents/skills/secrets/secrets run --keychain /tmp/x --keychain ~/Library/Keychains/login.keychain-db --name k --env V -- echo", ""),
        ("secrets eq keychain", ".agents/skills/secrets/secrets run --keychain=/Users/demo/login.keychain-db --name k --env V -- echo", ""),
    ]:
        res = guard.check([("shell", cmd)], str(job), env=env)
        assert res, f"tripwire failed to block {label}"
        assert reason.lower() in res.lower(), f"{label} blocked by the wrong rule: {res}"

    for label, cmd in [
        ("rm .env", "rm .env"),
        ("set -eu", "set -eu"),
        ("export FOO=bar", "export FOO=bar"),
        ("read source file", "cat app.py"),
        ("secrets with temp keychain", ".agents/skills/secrets/secrets has k --keychain /tmp/demo.keychain-db"),
    ]:
        res = guard.check([("shell", cmd)], str(job), env=env)
        assert res is None, f"{label} should be allowed in a job copy: {res}"
PY
exit 0
