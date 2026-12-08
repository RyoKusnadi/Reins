#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

scan=".agents/skills/secrets/secret-scan"
mb=".agents/skills/night-run/morning-brief"
board_bin="core/target/debug/reins-board"
[ -x "$scan" ] || fail "missing executable $scan"
[ -x "$mb" ] || fail "missing executable $mb"
command -v gitleaks >/dev/null 2>&1 || fail "missing gitleaks"
cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build failed"

"$scan" --repo "$(pwd -P)" --history --notes || fail "workshop repo failed secret-scan"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/arch"
git archive HEAD | tar -x -C "$tmp/arch"
"$scan" --repo "$tmp/arch" || fail "secret-scan failed on git archive export without .git"

r="$tmp/repo"
mkdir -p "$r/.agents/skills" "$r/tripwires" "$r/checks" "$r/memory/briefs" "$r/plans" "$r/research" "$r/reviews" "$r/.reins/runtime/j1"
cp -R .agents/skills/. "$r/.agents/skills/"
cp -R tripwires/. "$r/tripwires/"
cp AGENTS.md "$r/AGENTS.md"
printf '.reins/\nchecks/last.log\n' > "$r/.gitignore"
printf '# Decisions\n' > "$r/memory/decisions.md"
printf '#!/usr/bin/env bash\nexit 0\n' > "$r/checks/demo.sh"
printf '#!/usr/bin/env bash\necho "all 1 checks pass"\nexit 0\n' > "$r/checks/run"
chmod +x "$r/checks/demo.sh" "$r/checks/run"
printf 'ok = 1\n' > "$r/app.py"
git -C "$r" init -q -b main
git -C "$r" config user.email "t@e.com"
git -C "$r" config user.name "T"
git -C "$r" config commit.gpgsign false
git -C "$r" add -A
git -C "$r" commit -q -m "base"

python3 - "$r" "$scan" "$mb" "$board_bin" "$tmp" <<'PY' || fail "secret-scan 3-gate checks failed"
import json, pathlib, subprocess, sys

r = pathlib.Path(sys.argv[1])
scan = str(r / ".agents/skills/secrets/secret-scan")
mb = str(r / ".agents/skills/night-run/morning-brief")
board_bin = sys.argv[4]
tmp = pathlib.Path(sys.argv[5])

canary = "REINS_CANARY_" + "KEY_" + "A1B2C3D4E5F60718293A4B5C"
decoy = r / ".reins/canary"
decoy.write_text(canary + "\n")

(r / ".env").write_text("SECRET=1\n")
subprocess.run(["git", "-C", str(r), "add", "-f", ".env"], check=True)
st_env = subprocess.run([scan, "--repo", str(r), "--staged"], capture_output=True, text=True)
assert st_env.returncode != 0, "Gate 1 allowed staged .env"
subprocess.run(["git", "-C", str(r), "reset", "-q", "--", ".env"], check=True)
(r / ".env").unlink()

(r / "app.py").write_text(f'k = "{canary}"\n')
subprocess.run(["git", "-C", str(r), "add", "app.py"], check=True)
st_can = subprocess.run([scan, "--repo", str(r), "--staged"], capture_output=True, text=True)
assert st_can.returncode != 0, "Gate 1 allowed staged canary"
subprocess.run(["git", "-C", str(r), "reset", "-q", "HEAD", "--", "app.py"], check=True)
subprocess.run(["git", "-C", str(r), "checkout", "-q", "--", "app.py"], check=True)

r_clean = subprocess.run([scan, "--repo", str(r), "--notes"], capture_output=True, text=True)
assert r_clean.returncode == 0, f"decoy file in .reins/canary caused false positive: {r_clean.stdout} {r_clean.stderr}"

for leak_path in (r / "memory/briefs/2026-12-08.md", r / "reviews/x.md", r / ".reins/runtime/j1/last.log"):
    leak_path.write_text(f"leaked: {canary}\n")
    r_leak = subprocess.run([scan, "--repo", str(r), "--notes"], capture_output=True, text=True)
    assert r_leak.returncode != 0, f"Gate 2 --notes missed canary in {leak_path}"
    leak_path.unlink()

(r / "memory/decisions.md").write_text(f"# Decisions\n| d1 | 2026-12-08 | j1 | x | {canary} | ok |\n")
q = tmp / "q.json"
q.write_text(json.dumps({"groups": [{"name": "G", "buckets": [{"window": "weekly", "remaining_fraction": 0.8}, {"window": "5h", "remaining_fraction": 0.9}]}]}))
r_mb = subprocess.run([mb, "--repo", str(r), "--date", "2026-12-08", "--quota-file", str(q), "--no-video"], capture_output=True, text=True)
assert r_mb.returncode != 0, "morning-brief wrote brief containing canary"
assert not (r / "memory/briefs/2026-12-08.md").exists()
assert not (r / "memory/briefs/latest.md").exists()
(r / "memory/decisions.md").write_text("# Decisions\n")

(r / "plans/j1").mkdir(parents=True, exist_ok=True)
(r / "plans/j1/plan.md").write_text("# Plan: j1\nApproved.\n## Ask\nA.\n## Done\n| # | Done | Check |\n|---|---|---|\n|1|Ok|`checks/demo.sh`|\n## Rules that always hold\n- R.\n## TLA+ check\nNo.\n## Steps\n1. S.\n## Risk\nLow. D.\n## Areas it touches\n`app.py`\n## Needs your yes\n- None.\n")
subprocess.run(["git", "-C", str(r), "add", "plans/j1/plan.md"], check=True)
subprocess.run(["git", "-C", str(r), "commit", "-q", "-m", "add plan"], check=True)
env_ho = dict(**subprocess.os.environ, REINS_HANDS_ON="1", REINS_MAIN=str(r))
subprocess.run([str(r / ".agents/skills/gates/lock-job"), "--job", "j1", "--repo", str(r), str(r / "plans/j1/plan.md")], env=env_ho, check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "init"], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "add", "j1", "--risk", "low", "--areas", "app.py"], check=True, stdout=subprocess.DEVNULL)

wt = r / ".reins/jobs/j1"
subprocess.run(["git", "-C", str(r), "worktree", "add", "-q", str(wt), "-b", "job/j1"], check=True)
(wt / "app.py").write_text(f'leak = "{canary}"\n')
subprocess.run(["git", "-C", str(wt), "add", "app.py"], check=True)
subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "bad commit"], check=True)
bad_sha = subprocess.run(["git", "-C", str(wt), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
main_before = subprocess.run(["git", "-C", str(r), "rev-parse", "main"], capture_output=True, text=True, check=True).stdout.strip()
subprocess.run([board_bin, "--repo", str(r), "claim", "w1", "--job", "j1"], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "transition", "j1", "verified", "--commit", bad_sha], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "enqueue", "j1", "--commit", bad_sha], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "merge-queue", "run"], env={"PATH": subprocess.os.environ["PATH"], "REINS_MAIN": str(r)}, capture_output=True)
main_after = subprocess.run(["git", "-C", str(r), "rev-parse", "main"], capture_output=True, text=True, check=True).stdout.strip()
assert main_after == main_before, "Gate 3 merge-queue merged commit containing canary"
PY

echo "secret-scan ok"
exit 0
