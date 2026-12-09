#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

scan=".agents/skills/secrets/secret-scan"
init_canary=".agents/skills/secrets/init-canary"
mb=".agents/skills/night-run/morning-brief"
rj=".agents/skills/autopilot/run-job"
board_bin="core/target/debug/reins-board"
[ -x "$scan" ] || fail "missing executable $scan"
[ -x "$init_canary" ] || fail "missing executable $init_canary"
[ -x "$mb" ] || fail "missing executable $mb"
command -v gitleaks >/dev/null 2>&1 || fail "missing gitleaks"
cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build failed"

"$scan" --repo "$(pwd -P)" --history --notes --logs || fail "workshop repo failed secret-scan"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

if [ -e .git ]; then
  mkdir -p "$tmp/arch"
  git archive HEAD | tar -x -C "$tmp/arch"
  "$scan" --repo "$tmp/arch" --history || fail "secret-scan failed on git archive export without .git"
fi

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

mkdir -p "$tmp/r_arch"
git -C "$r" archive HEAD | tar -x -C "$tmp/r_arch"
"$scan" --repo "$tmp/r_arch" --history || fail "secret-scan failed on synthetic git archive export"

python3 - "$r" "$scan" "$init_canary" "$mb" "$rj" "$board_bin" "$tmp" <<'PY' || fail "secret-scan 3-gate checks failed"
import importlib.machinery, importlib.util, json, os, pathlib, stat, subprocess, sys

r = pathlib.Path(sys.argv[1])
scan = str(r / ".agents/skills/secrets/secret-scan")
init_canary = str(r / ".agents/skills/secrets/init-canary")
mb = str(r / ".agents/skills/night-run/morning-brief")
rj_path = str(r / ".agents/skills/autopilot/run-job")
board_bin = sys.argv[6]
tmp = pathlib.Path(sys.argv[7])

ic_res = subprocess.run([init_canary, "--repo", str(r)], capture_output=True, text=True, check=True)
decoy = r / ".reins/canary"
assert decoy.is_file(), "init-canary did not create .reins/canary"
canary = decoy.read_text().strip()
assert canary.startswith("REINS_CANARY_" + "KEY_") and len(canary) == 41, canary
assert canary not in (ic_res.stdout + ic_res.stderr), "init-canary leaked token to output"
assert stat.S_IMODE(decoy.stat().st_mode) == 0o600, oct(decoy.stat().st_mode)

custom_decoy = "CUSTOM_DECOY_" + "TOKEN_998877665544"
decoy.write_text(custom_decoy + "\n")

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

for odd_name, odd_bytes in (
    ("big.txt", b"x" * (11 * 1024 * 1024) + canary.encode()),
    ("wide.txt", b"\xff\xfe" + f"k = {canary}\n".encode("utf-16-le")),
    ("wide-be.txt", f"k = {canary}\n".encode("utf-16-be")),
    ("blob.bin", b"\x00\x01" + canary.encode() + b"\x00"),
    ("docs/target/wide.txt", f"k = {canary}\n".encode("utf-16-le")),
    ("node_modules/pkg/wide.txt", f"k = {canary}\n".encode("utf-16-le")),
):
    (r / odd_name).parent.mkdir(parents=True, exist_ok=True)
    (r / odd_name).write_bytes(odd_bytes)
    subprocess.run(["git", "-C", str(r), "add", odd_name], check=True)
    st_odd = subprocess.run([scan, "--repo", str(r), "--staged"], capture_output=True, text=True)
    assert st_odd.returncode != 0, f"Gate 1 missed canary in {odd_name}"
    subprocess.run(["git", "-C", str(r), "rm", "-q", "--cached", odd_name], check=True)
    (r / odd_name).unlink()

(r / ".ENV").write_text("SECRET=1\n")
subprocess.run(["git", "-C", str(r), "add", "-f", ".ENV"], check=True)
st_upper = subprocess.run([scan, "--repo", str(r), "--staged"], capture_output=True, text=True)
assert st_upper.returncode != 0 and "banned" in st_upper.stderr, "Gate 1 allowed staged .ENV"
subprocess.run(["git", "-C", str(r), "rm", "-q", "--cached", ".ENV"], check=True)
(r / ".ENV").unlink()

r_clean = subprocess.run([scan, "--repo", str(r), "--notes", "--logs"], capture_output=True, text=True)
assert r_clean.returncode == 0, f"decoy file in .reins/canary caused false positive: {r_clean.stdout} {r_clean.stderr}"

for leak_path, flag in (
    (r / "memory/briefs/2026-12-08.md", "--notes"),
    (r / "reviews/x.md", "--notes"),
    (r / ".reins/runtime/j1/last.log", "--logs"),
):
    leak_path.write_text(f"leaked: {canary}\n")
    r_leak = subprocess.run([scan, "--repo", str(r), flag], capture_output=True, text=True)
    assert r_leak.returncode != 0, f"Gate 2 {flag} missed canary in {leak_path}"
    leak_path.unlink()

(r / "memory/decisions.md").write_text(f"# Decisions\n| d1 | 2026-12-08 | j1 | x | {canary} | ok |\n")
q = tmp / "q.json"
q.write_text(json.dumps({"groups": [{"name": "G", "buckets": [{"window": "weekly", "remaining_fraction": 0.8}, {"window": "5h", "remaining_fraction": 0.9}]}]}))
r_mb = subprocess.run([mb, "--repo", str(r), "--date", "2026-12-08", "--quota-file", str(q), "--no-video"], capture_output=True, text=True)
assert r_mb.returncode != 0, "morning-brief wrote brief containing canary"
assert not (r / "memory/briefs/2026-12-08.md").exists()
assert not (r / "memory/briefs/latest.md").exists()
(r / "memory/decisions.md").write_text("# Decisions\n")

rj_spec = importlib.util.spec_from_loader("rj_test", importlib.machinery.SourceFileLoader("rj_test", rj_path))
rj_mod = importlib.util.module_from_spec(rj_spec)
rj_spec.loader.exec_module(rj_mod)
rj_tmp = tmp / "rj_out"
rj_tmp.mkdir()
base_sha = subprocess.run(["git", "-C", str(r), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
raised = False
try:
    rj_mod.build_report(r, r, "j1", r / "AGENTS.md", base_sha, base_sha, base_sha, {}, "job/j1", canary, report_out=rj_tmp / "report.md", review_out=rj_tmp / "rev.md")
except rj_mod.SecretLeakError:
    raised = True
assert raised and not (rj_tmp / "report.md").exists(), "build_report failed to block canary before writing report.md"

raised_ho = False
try:
    rj_mod.record_handoff(r, "j1", r / "AGENTS.md", f"done {canary}", "next")
except rj_mod.SecretLeakError:
    raised_ho = True
assert raised_ho, "record_handoff failed to block canary before persisting handoff"

no_scanner = tmp / "no_scanner"
no_scanner.mkdir()
assert not rj_mod.scan_secret_text(no_scanner, "plain text"), "run-job treated a missing secret-scan as clean"

history = rj_tmp / "history.md"
history.write_text("round 1 findings\n")
before = history.read_bytes()
history.write_text(f"round 2 {canary}\n")
rj_mod.restore_review_report(history, before)
assert history.read_text() == "round 1 findings\n", "leak cleanup lost earlier review rounds"
fresh = rj_tmp / "fresh.md"
fresh.write_text(f"round 1 {canary}\n")
rj_mod.restore_review_report(fresh, None)
assert not fresh.exists(), "leaked first-round review report left on disk"

echoed = rj_tmp / "echoed.md"
echoed.write_text("round 1 findings\n")
echoed_before = echoed.read_bytes()
echoed.write_text(f"round 1 findings\nround 2 BLOCKING: {canary}\n")
echoed_reason = rj_mod.screen_review_leaks(r, echoed, echoed_before, f"BLOCKING: {canary}\n")
assert echoed_reason and echoed.read_text() == "round 1 findings\n", ("review leak in stdout and report left the report leaked", echoed_reason)
clean_reason = rj_mod.screen_review_leaks(r, echoed, echoed_before, "LGTM\n")
assert clean_reason is None and echoed.read_text() == "round 1 findings\n", ("clean review was flagged or changed", clean_reason)
assert rj_mod.screen_review_leaks(r, echoed, echoed_before, f"{canary}\n") == "secret or canary detected in review output", "review stdout leak not caught"

import shutil
mb_copy = tmp / "mb_copy/.agents/skills/night-run"
shutil.copytree(pathlib.Path(mb).parent, mb_copy)
r_mb_noscan = subprocess.run([sys.executable, str(mb_copy / "morning-brief"), "--repo", str(r), "--date", "2026-12-07", "--quota-file", str(q), "--no-video"], capture_output=True, text=True)
assert r_mb_noscan.returncode != 0 and "refusing to write an unscanned brief" in r_mb_noscan.stderr and not (r / "memory/briefs/2026-12-07.md").exists(), ("morning-brief wrote a brief without secret-scan", r_mb_noscan.returncode, r_mb_noscan.stderr[-400:])

(r / "plans/j1").mkdir(parents=True, exist_ok=True)
(r / "plans/j1/plan.md").write_text("# Plan: j1\nApproved.\n## Ask\nA.\n## Done\n| # | Done | Check |\n|---|---|---|\n|1|Ok|`checks/demo.sh`|\n## Rules that always hold\n- R.\n## TLA+ check\nNo.\n## Steps\n1. S.\n## Risk\nLow. D.\n## Areas it touches\n`app.py`\n## Needs your yes\n- None.\n")
subprocess.run(["git", "-C", str(r), "add", "plans/j1/plan.md"], check=True)
subprocess.run(["git", "-C", str(r), "commit", "-q", "-m", "add plan"], check=True)
env_ho = dict(os.environ, REINS_HANDS_ON="1", REINS_MAIN=str(r))
subprocess.run([str(r / ".agents/skills/gates/lock-job"), "--job", "j1", "--repo", str(r), str(r / "plans/j1/plan.md")], env=env_ho, check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "init"], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "add", "j1", "--risk", "low", "--areas", "app.py"], check=True, stdout=subprocess.DEVNULL)

wt = r / ".reins/jobs/j1"
subprocess.run(["git", "-C", str(r), "worktree", "add", "-q", str(wt), "-b", "job/j1"], check=True)
(wt / "app.py").write_text(f'leak = "{custom_decoy}"\n')
subprocess.run(["git", "-C", str(wt), "add", "app.py"], check=True)
subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "intermediate decoy leak"], check=True)
leak_sha = subprocess.run(["git", "-C", str(wt), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
c_scan = subprocess.run([scan, "--repo", str(wt), "--commit", leak_sha], env=dict(os.environ, REINS_MAIN=str(r)), capture_output=True, text=True)
assert c_scan.returncode != 0, "--commit missed custom decoy from REINS_MAIN"

(wt / "app.py").write_text("ok = 2\n")
subprocess.run(["git", "-C", str(wt), "add", "app.py"], check=True)
subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "hide decoy in second commit"], check=True)
bad_sha = subprocess.run(["git", "-C", str(wt), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
main_before = subprocess.run(["git", "-C", str(r), "rev-parse", "main"], capture_output=True, text=True, check=True).stdout.strip()
subprocess.run([board_bin, "--repo", str(r), "claim", "w1", "--job", "j1"], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "transition", "j1", "verified", "--commit", bad_sha], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "enqueue", "j1", "--commit", bad_sha], check=True, stdout=subprocess.DEVNULL)
subprocess.run([board_bin, "--repo", str(r), "merge-queue", "run"], env={"PATH": os.environ["PATH"], "REINS_MAIN": str(r)}, capture_output=True)
main_after = subprocess.run(["git", "-C", str(r), "rev-parse", "main"], capture_output=True, text=True, check=True).stdout.strip()
assert main_after == main_before, "Gate 3 merge-queue merged branch whose intermediate commit leaked REINS_MAIN decoy"
PY

echo "secret-scan ok"
exit 0
