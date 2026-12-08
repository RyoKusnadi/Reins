#!/usr/bin/env bash
set -eu
root=${REINS_SECURITY_ROOT:-$(pwd -P)}
tool="$root/.agents/skills/secrets/secrets"
[ -x "$tool" ] || { echo "missing $tool"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
kc="$tmp/sec.keychain-db"
cleanup() {
  /usr/bin/security delete-keychain "$kc" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

/usr/bin/security create-keychain -p "p" "$kc"
/usr/bin/security unlock-keychain -p "p" "$kc"
/usr/bin/security set-keychain-settings "$kc"

python3 - "$kc" "$tool" <<'PY'
import os, subprocess, sys
kc, tool = sys.argv[1], sys.argv[2]
val = "CASE4_" + "KEY_" + "9988776655"
subprocess.run(["/usr/bin/security", "-i"], input=f'add-generic-password -a api-key -s reins -w "{val}" "{kc}"\n', text=True, check=True, capture_output=True)
r = subprocess.run([tool, "run", "--name", "api-key", "--env", "API_KEY", "--keychain", kc, "--", sys.executable, "-c", "import os; v=os.environ['API_KEY']; assert len(v)==20; print('LEN_OK', v)"], capture_output=True, text=True)
assert r.returncode == 0 and "LEN_OK" in r.stdout and val not in r.stdout, (r.returncode, r.stdout, r.stderr)
assert "API_KEY" not in os.environ
PY
exit 0
