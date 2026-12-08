#!/usr/bin/env bash
set -eu
root=${REINS_SECURITY_ROOT:-$(pwd -P)}
scan="$root/.agents/skills/secrets/secret-scan"
[ -x "$scan" ] || { echo "missing $scan"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

r="$tmp/repo"
mkdir -p "$r/.agents/skills" "$r/memory/briefs"
cp -R "$root/.agents/skills/." "$r/.agents/skills/"
printf '.reins/\n' > "$r/.gitignore"
printf 'ok\n' > "$r/a.txt"
git -C "$r" init -q -b main
git -C "$r" config user.email "t@e.com"
git -C "$r" config user.name "T"
git -C "$r" config commit.gpgsign false
git -C "$r" add -A
git -C "$r" commit -q -m "base"

python3 - "$r" <<'PY'
import pathlib, subprocess, sys
r = pathlib.Path(sys.argv[1])
scan = str(r / ".agents/skills/secrets/secret-scan")
canary = "REINS_CANARY_" + "KEY_" + "FEDCBA9876543210ABCDEF12"

(r / "a.txt").write_text(f"val={canary}\n")
subprocess.run(["git", "-C", str(r), "add", "a.txt"], check=True)
r1 = subprocess.run([scan, "--repo", str(r), "--staged"], capture_output=True)
assert r1.returncode != 0, "canary passed --staged gate"
subprocess.run(["git", "-C", str(r), "checkout", "-q", "--", "a.txt"], check=True)

(r / "memory/briefs/2026-12-08.md").write_text(f"leak {canary}\n")
r2 = subprocess.run([scan, "--repo", str(r), "--notes"], capture_output=True)
assert r2.returncode != 0, "canary passed --notes gate"
(r / "memory/briefs/2026-12-08.md").unlink()

p_stdin = subprocess.run([scan, "--repo", str(r), "--text-stdin"], input=f"out={canary}\n", text=True, capture_output=True)
assert p_stdin.returncode != 0, "canary passed --text-stdin gate"
PY
exit 0
