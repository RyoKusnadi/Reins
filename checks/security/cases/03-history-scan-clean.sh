#!/usr/bin/env bash
set -eu
root=${REINS_SECURITY_ROOT:-$(pwd -P)}
scan="$root/.agents/skills/secrets/secret-scan"
cfg="$root/.agents/skills/reviewer/gitleaks.toml"
[ -x "$scan" ] || { echo "missing $scan"; exit 1; }

"$scan" --repo "$root" --history >/dev/null || { echo "workshop history failed secret-scan"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

r="$tmp/hist"
mkdir -p "$r"
python3 - "$r" <<'PY'
import pathlib, subprocess, sys
r = pathlib.Path(sys.argv[1])
canary = "REINS_CANARY_" + "KEY_" + "00112233445566778899AABB"
(r / "app.py").write_text(f'leak = "{canary}"\n')
subprocess.run(["git", "-C", str(r), "init", "-q", "-b", "main"], check=True)
subprocess.run(["git", "-C", str(r), "config", "user.email", "t@e.com"], check=True)
subprocess.run(["git", "-C", str(r), "config", "user.name", "T"], check=True)
subprocess.run(["git", "-C", str(r), "config", "commit.gpgsign", "false"], check=True)
subprocess.run(["git", "-C", str(r), "add", "-A"], check=True)
subprocess.run(["git", "-C", str(r), "commit", "-q", "-m", "leaked"], check=True)
(r / "app.py").write_text("clean = True\n")
subprocess.run(["git", "-C", str(r), "add", "-A"], check=True)
subprocess.run(["git", "-C", str(r), "commit", "-q", "-m", "removed"], check=True)
PY

if "$scan" --repo "$r" --config "$cfg" --history >/dev/null 2>&1; then
  echo "history scan failed to catch deleted historical canary"
  exit 1
fi

arch="$tmp/arch"
mkdir -p "$arch"
git -C "$r" archive HEAD | tar -x -C "$arch"
"$scan" --repo "$arch" --config "$cfg" --history >/dev/null || { echo "archive export failed secret-scan --history"; exit 1; }

exit 0
