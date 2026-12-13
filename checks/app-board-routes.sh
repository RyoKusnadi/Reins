#!/usr/bin/env bash
# Proves the board-changing routes from Part E1: Enqueue, Try again (reset) and Drop. Each needs the nonce and a matching Origin, takes the board lock, and refuses a job that is merging, queued or merged.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bins >/dev/null 2>&1 || fail "cargo build failed"
app="$root/core/target/debug/reins-app"
board="$root/core/target/debug/reins-board"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
pid=""
cleanup() {
  [ -n "$pid" ] && { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo/.agents/skills" "$repo/checks" "$repo/memory" "$tmp/home"
cp -R "$root/.agents/skills/." "$repo/.agents/skills/"
printf '.reins/\nreviews/\nchecks/last.log\n__pycache__/\n' > "$repo/.gitignore"
printf 'base\n' > "$repo/shared.txt"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/demo.sh"
chmod +x "$repo/checks/demo.sh"
printf '# Lessons\n' > "$repo/memory/lessons.md"
git -C "$repo" init -q -b main
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name Tester
git -C "$repo" config commit.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m base
"$board" --repo "$repo" init >/dev/null || fail "board init failed"

HOME="$tmp/home" "$app" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s routenonce) >"$tmp/out" 2>"$tmp/err" &
pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/err")"

python3 - "$(cat "$tmp/port")" "$repo" "$board" <<'PY' || exit 1
import http.client, json, os, pathlib, subprocess, sys, threading

port, repo, board = int(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
skills = repo / ".agents" / "skills"

def check(cond, why):
    if not cond:
        sys.exit(why)

def run(*args, cwd=repo, env=None):
    return subprocess.run(args, cwd=cwd, capture_output=True, text=True, env=env)

def git(*args, cwd=repo):
    r = run("git", *args, cwd=cwd)
    check(r.returncode == 0, f"git {' '.join(args)} failed: {r.stderr}")
    return r.stdout.strip()

def call(method, path, body=None, nonce="routenonce", origin=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    headers = {"Content-Type": "application/json"}
    if nonce:
        headers["X-Reins-Nonce"] = nonce
    if origin:
        headers["Origin"] = origin
    conn.request(method, path, body=json.dumps(body if body is not None else {}) if method == "POST" else None, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def board_job(job):
    data = json.loads((repo / ".reins" / "board" / "board.json").read_text())
    return next(j for j in data["jobs"] if j["id"] == job)

def state_file(job):
    return repo / ".reins" / "state" / f"{job}.json"

def make_job(job, status="verified", review="pass", file=None):
    file = file or f"{job}.txt"
    plan = repo / "plans" / job
    plan.mkdir(parents=True, exist_ok=True)
    (plan / "plan.md").write_text(f"""# Plan: {job}
Approved.
## Ask
Change {job}.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Passes | `checks/demo.sh` |
## Rules that always hold
- Scope.
## TLA+ check
Not needed.
## Steps
1. Change.
## Risk
Low. Demo.
## Areas it touches
`{file}`
## Needs your yes
- Zero add-ons.
""")
    (plan / "progress.md").write_text(f"# Progress: {job}\n\n## Done so far\n- Locked.\n\n## Next step\nImplement.\n")
    r = run(str(skills / "gates" / "lock-job"), "--repo", str(repo), "--job", job, str(plan / "plan.md"), env={**os.environ, "REINS_HANDS_ON": "1", "REINS_MAIN": str(repo)})
    check(r.returncode == 0, f"lock-job {job} failed: {r.stdout}{r.stderr}")
    git("add", "-A")
    git("commit", "-q", "-m", f"plan {job}")
    wt = repo / ".reins" / "jobs" / job
    git("worktree", "add", "-q", str(wt), "-b", f"job/{job}")
    (wt / file).parent.mkdir(parents=True, exist_ok=True)
    (wt / file).write_text(f"{job} work\n")
    git("add", "-A", cwd=wt)
    git("commit", "-q", "-m", f"work {job}", cwd=wt)
    sha = git("rev-parse", "HEAD", cwd=wt)
    (repo / "reviews").mkdir(exist_ok=True)
    if review:
        (repo / "reviews" / f"{job}.rounds").write_text(review + "\n")
    r = run(board, "--repo", str(repo), "add", job, "--risk", "low", "--areas", file)
    check(r.returncode == 0, f"board add {job}: {r.stderr}")
    r = run(board, "--repo", str(repo), "transition", job, status, "--commit", sha)
    check(r.returncode == 0, f"board transition {job}: {r.stderr}")
    return sha

def park_with_stop(job, sign="2", file=None, builder=None):
    make_job(job, status="ready", review=None, file=file)
    if builder:
        (repo / "plans" / job / "ask.json").write_text(json.dumps({"text": "x", "options": {"builder": builder}}))
    env = {**os.environ, "REINS_MAIN": str(repo), "REINS_HANDS_ON": "1"}
    r = run(str(skills / "gates" / "job-state"), "init", job, env=env)
    check(r.returncode == 0, f"job-state init {job}: {r.stderr}")
    run(str(skills / "gates" / "job-state"), "round", job, env=env)
    run(str(skills / "gates" / "job-state"), "round", job, env=env)
    r = run(str(skills / "gates" / "job-state"), "stop", job, "--sign", sign, "--reason", "Stuck: reached round cap", env=env)
    check(r.returncode == 0, f"job-state stop {job}: {r.stderr}")
    r = run(board, "--repo", str(repo), "transition", job, "parked")
    check(r.returncode == 0, f"board park {job}: {r.stderr}")

# Nonce and Origin: every board-changing route needs both.
make_job("guarded")
for route in ("enqueue", "reset", "drop"):
    st, _ = call("POST", f"/api/jobs/guarded/{route}", nonce=None)
    check(st == 403, f"{route} without the nonce got {st}")
    st, _ = call("POST", f"/api/jobs/guarded/{route}", origin="http://evil.example")
    check(st == 403, f"{route} with a foreign Origin got {st}")
check(board_job("guarded")["status"] == "verified", "a refused route changed the job")

# Enqueue: only a verified job that passes the Merge guard.
make_job("notyet", status="ready", review=None)
st, res = call("POST", "/api/jobs/notyet/enqueue")
check(st == 409 and board_job("notyet")["status"] == "ready", f"enqueue of a ready job got {st} {res}")
make_job("noreview", review=None)
st, res = call("POST", "/api/jobs/noreview/enqueue")
check(st == 409 and board_job("noreview")["status"] == "verified", f"enqueue with no review got {st} {res}")
st, res = call("POST", "/api/jobs/guarded/enqueue")
check(st == 200 and board_job("guarded")["status"] == "merge_queue", f"enqueue of a verified job got {st} {res}")
st, res = call("POST", "/api/jobs/guarded/enqueue")
check(st == 409, f"a second enqueue got {st} {res}")
st, res = call("POST", "/api/jobs/guarded/merge")
check(st == 409 and board_job("guarded")["status"] == "merge_queue", f"Merge on a queued job got {st} {res}")
st, res = call("POST", "/api/jobs/nosuchjob/enqueue")
check(st == 404, f"enqueue of a missing job got {st}")

# Try again: only a parked job. It resets the job state and sets the job ready.
park_with_stop("stuck1")
before = json.loads(state_file("stuck1").read_text())
check(before["status"].startswith("stopped") and before["rounds"] == 2, f"setup: the state is {before}")
(repo / "plans" / "stuck1").mkdir(parents=True, exist_ok=True)
(repo / "plans" / "stuck1" / "report.md").write_text("# Report\n\nThe build stopped at round 2.\n")
st, res = call("GET", "/api/jobs")
stop = {j["id"]: j for j in res["jobs"]}["stuck1"].get("stop") or {}
check(stop.get("sign") == "2" and "round cap" in stop.get("reason", "") and not stop.get("humans_only"), f"the job list has no stop info: {stop}")
st, res = call("GET", "/api/jobs/stuck1/page")
stop = res.get("stop") or {}
check("stopped at round 2" in stop.get("report", ""), f"the job page has no stop report: {stop}")
st, res = call("POST", "/api/jobs/stuck1/reset")
check(st == 200, f"reset got {st} {res}")
after = json.loads(state_file("stuck1").read_text())
check(after["status"] == "active" and after["rounds"] == 0, f"reset left the state at {after}")
check(board_job("stuck1")["status"] == "ready", "reset did not set the job ready")
for job, status in (("rv", "verified"), ("rq", "merge_queue")):
    make_job(job)
    if status == "merge_queue":
        st, _ = call("POST", f"/api/jobs/{job}/enqueue")
        check(st == 200, "setup: enqueue")
    st, res = call("POST", f"/api/jobs/{job}/reset")
    check(st == 409 and board_job(job)["status"] == status, f"reset of a {status} job got {st} {res}")
st, res = call("POST", "/api/jobs/stuck1/reset")
check(st == 409, f"reset of a ready job got {st}")

# Try again never resets a sign 3 job or a humans-only job. The autopilot writes stop_kind and humans_only; the app reads them.
park_with_stop("sign3", sign="3", builder="antigravity")
s3 = json.loads(state_file("sign3").read_text())
check(s3.get("stop_kind") == 3 and s3.get("humans_only") is False, f"job-state stop wrote stop_kind/humans_only wrong: {s3}")
park_with_stop("trip2", sign="2", file="tripwires/gate.py", builder="antigravity")
t2 = json.loads(state_file("trip2").read_text())
check(t2.get("stop_kind") == 2 and t2.get("humans_only") is True, f"a job that touches tripwires/ is not humans_only: {t2}")
park_with_stop("claude3", sign="3", file="CLAUDE.md")
check(json.loads(state_file("claude3").read_text()).get("humans_only") is True, "a sign 3 stop on a plan naming CLAUDE.md is not humans_only")
park_with_stop("calm2", sign="2", file="docs.txt")
check(json.loads(state_file("calm2").read_text()).get("humans_only") is False, "a plain job is humans_only")
park_with_stop("wordy", sign="2", file="note.txt")
st_w = json.loads(state_file("wordy").read_text())
st_w["reason"] = "mentions tripwires and settings.json in words only"
state_file("wordy").write_text(json.dumps(st_w))
st, res = call("GET", "/api/jobs")
jobs_by = {j["id"]: j for j in res["jobs"]}
check(jobs_by["wordy"]["stop"]["humans_only"] is False, "the app guessed humans_only from the reason words")
check(jobs_by["sign3"]["stop"]["sign"] == "3" and jobs_by["sign3"]["stop"]["can_retry"] is False, f"sign 3 can be retried: {jobs_by['sign3']['stop']}")
check(jobs_by["trip2"]["stop"]["humans_only"] is True and jobs_by["trip2"]["stop"]["can_retry"] is False, f"trip2 stop is {jobs_by['trip2']['stop']}")
check(jobs_by["calm2"]["stop"]["can_retry"] is True, "a plain sign 2 cannot be retried")
check(jobs_by["trip2"].get("shown_risk") == "high", f"a tripwire job shows risk {jobs_by['trip2'].get('shown_risk')}, not high")
check(jobs_by["sign3"].get("shown_risk") == jobs_by["sign3"]["risk"], "a plain job must keep its own risk")
cmd = jobs_by["trip2"]["stop"]["command"]
check(cmd.startswith("cd ") and str(repo) in cmd and cmd.endswith("REINS_HANDS_ON=1 agy"), f"the humans-only command is {cmd!r}")
for job in ("sign3", "trip2"):
    before = state_file(job).read_text()
    st, res = call("POST", f"/api/jobs/{job}/reset")
    check(st == 409, f"reset of {job} got {st} {res}")
    check(state_file(job).read_text() == before and board_job(job)["status"] == "parked", f"reset of {job} changed something")
st, res = call("POST", "/api/jobs/calm2/reset")
check(st == 200, f"reset of a plain sign 2 got {st} {res}")
park_with_stop("sign1", sign="1")
st, res = call("POST", "/api/jobs/sign1/reset")
check(st == 200, f"reset of sign 1 got {st} {res}")

# Fail closed: an old state with no stop_kind, a sign 3 in the text, and a missing state file are all refused.
env_log = repo.parent / "hands-on.log"
for name in ("job-state", "lock-job"):
    real = skills / "gates" / name
    real.rename(skills / "gates" / f"{name}.real")
    real.write_text(
        "#!/usr/bin/env python3\n"
        "import os, sys\n"
        f"open({str(env_log)!r}, 'a').write('{name} ' + ' '.join(sys.argv[1:3]) + ' HANDS_ON=' + os.environ.get('REINS_HANDS_ON', 'unset') + '\\n')\n"
        f"real = os.path.join(os.path.dirname(os.path.abspath(__file__)), '{name}.real')\n"
        "os.execv(sys.executable, [sys.executable, real] + sys.argv[1:])\n"
    )
    real.chmod(0o755)

def hands_on_log():
    return env_log.read_text() if env_log.exists() else ""

for job, state in (
    ("legacy3", {"status": "stopped (sign 3)", "rounds": 2}),
    ("legacy2", {"status": "stopped (sign 2)", "rounds": 2}),
    ("textsign3", {"status": "stopped (sign 3)", "stop_kind": 2, "humans_only": False}),
    ("nokind", {"status": "stopped", "humans_only": False}),
):
    park_with_stop(job, sign="2")
    state_file(job).write_text(json.dumps(state))
    env_log.write_text("")
    st, res = call("POST", f"/api/jobs/{job}/reset")
    check(st == 409 and board_job(job)["status"] == "parked", f"reset of {job} got {st} {res}")
    check(json.loads(state_file(job).read_text()) == state and hands_on_log() == "", f"reset of {job} ran something: {hands_on_log()}")
park_with_stop("nostate", sign="2")
state_file("nostate").unlink()
st, res = call("POST", "/api/jobs/nostate/reset")
check(st == 409 and board_job("nostate")["status"] == "parked", f"reset with no state file got {st} {res}")
st, res = call("GET", "/api/jobs")
check({j["id"]: j for j in res["jobs"]}["legacy2"]["stop"]["can_retry"] is False, "the page offers Try again for a state with no stop_kind")

# No app route can make a sign 3 (or any unreadable) parked job ready.
for job in ("sign3", "legacy3", "legacy2", "nostate"):
    st, res = call("POST", f"/api/jobs/{job}/transition", {"status": "ready"})
    check(st == 409 and board_job(job)["status"] == "parked", f"transition of parked {job} to ready got {st} {res}")
    st, res = call("POST", "/api/voice", {"text": f"ready job {job}"})
    check(board_job(job)["status"] == "parked", f"voice made parked {job} ready: {st} {res}")

# REINS_HANDS_ON: only reset of sign 1/2 and approve of a plan outside the safety files see "1".
park_with_stop("env2", sign="2")
env_log.write_text("")
st, res = call("POST", "/api/jobs/env2/reset")
check(st == 200, f"reset of env2 got {st} {res}")
check("job-state reset env2 HANDS_ON=1" in hands_on_log(), f"reset did not run with the human's yes: {hands_on_log()}")
check(all(l.endswith("HANDS_ON=1") for l in hands_on_log().splitlines() if l.startswith("job-state reset")), "a reset ran without it")

def plan_text(job, area):
    return f"""# Plan: {job}
Approved.
## Ask
Change {job}.
## Done
| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | Passes | `checks/demo.sh` |
## Rules that always hold
- Scope.
## TLA+ check
Not needed.
## Steps
1. Change.
## Risk
Low. Demo.
## Areas it touches
`{area}`
## Needs your yes
- Zero add-ons.
"""

for job, area, allowed in (("ap-plain", "docs.txt", True), ("ap-trip", "tripwires/gate.py", False), ("ap-settings", ".reins/settings.json", False)):
    (repo / "plans" / job).mkdir(parents=True, exist_ok=True)
    (repo / "plans" / job / "plan.md").write_text(plan_text(job, area))
    r = run(board, "--repo", str(repo), "add", job, "--risk", "low", "--areas", area)
    check(r.returncode == 0, f"board add {job}: {r.stderr}")
    env_log.write_text("")
    st, res = call("POST", f"/api/plans/{job}/approve", {})
    log = hands_on_log()
    if allowed:
        check(st == 200, f"approve of {job} got {st} {res}")
        check("lock-job" in log and "lock-job --job ap-plain HANDS_ON=1" in log, f"approve did not lock with the human's yes: {log}")
    else:
        check(st == 409, f"approve of {job} got {st} {res}")
        check(res.get("humans_only") is True and res.get("command", "").startswith("cd ") and "REINS_HANDS_ON=1" in res.get("command", ""), f"no Only-you card data for {job}: {res}")
        check("HANDS_ON=1" not in "".join(l for l in log.splitlines() if l.startswith("lock-job")), f"lock-job saw the switch for {job}: {log}")
        check(not (repo / ".reins" / "locks" / f"{job}.json").exists(), f"{job} was locked")
# Every call that ran without the human's own click must not see the switch.
for line in hands_on_log().splitlines():
    check(line.endswith("HANDS_ON=unset") or line.startswith("job-state reset") or line.startswith("lock-job"), f"unexpected hands-on line: {line}")
# Approve fails closed when the plan is unreadable by the safety check.
(repo / "plans" / "ap-plain" / "plan.md").unlink()
st, res = call("POST", "/api/plans/ap-plain/approve", {})
check(st != 200, "approve with a missing plan passed")

# Approve of a parked job needs a readable state file that says sign 1 or 2. All checks run before lock-job.
def approve_refused(job, why):
    env_log.write_text("")
    st, res = call("POST", f"/api/plans/{job}/approve", {})
    check(st == 409, f"approve of parked {job} ({why}) got {st} {res}")
    check(board_job(job)["status"] == "parked", f"approve of parked {job} ({why}) moved it")
    check(hands_on_log() == "", f"approve of parked {job} ({why}) ran something first: {hands_on_log()}")

# The review's scenario: sign 3 raised before job-state init, the runner parks "run-job failed", no state file.
make_job("early3", status="ready", review=None)
r = run(board, "--repo", str(repo), "transition", "early3", "parked", "--note", "run-job failed")
check(r.returncode == 0, f"board park early3: {r.stderr}")
check(not state_file("early3").exists(), "early3 has a state file")
approve_refused("early3", "no state file")
park_with_stop("dang2", sign="2")
state_file("dang2").unlink()
state_file("dang2").symlink_to(repo / "nowhere.json")
approve_refused("dang2", "dangling state symlink")
park_with_stop("unread2", sign="2")
state_file("unread2").chmod(0)
approve_refused("unread2", "unreadable state file")
state_file("unread2").chmod(0o600)
park_with_stop("sign3b", sign="3")
approve_refused("sign3b", "sign 3")
park_with_stop("ok2", sign="2")
env_log.write_text("")
st, res = call("POST", "/api/plans/ok2/approve", {})
check(st == 200 and board_job("ok2")["status"] == "ready", f"approve of a parked sign 2 job got {st} {res}")
ok2_log = hands_on_log()
check(ok2_log != "" and "lock-job --job ok2 HANDS_ON=1" in ok2_log, f"the ok2 approve left no lock log with HANDS_ON=1 (the log may be unwired): {ok2_log!r}")

# Add job: waits-for names must be real jobs, not the job itself, not a circle.
for body, word in (({"depends_on": ["no-such-job"]}, "not on the board"), ({"depends_on": ["dep-self"]}, "itself")):
    st, res = call("POST", "/api/jobs", {"id": "dep-self", "risk": "low", "areas": ["dep.txt"], **body})
    check(st == 400 and word in res.get("error", ""), f"add job with {body} got {st} {res}")
check(not any(j["id"] == "dep-self" for j in call("GET", "/api/jobs")[1]["jobs"]), "a refused job is on the board")

# Drop: only parked, paused, ready or inbox jobs. Never verified, queued or merged.
park_with_stop("stuck2", sign="1")
st, res = call("POST", "/api/jobs/stuck2/drop")
check(st == 200 and board_job("stuck2")["status"] == "dropped", f"drop of a parked job got {st} {res}")
st, res = call("POST", "/api/jobs/stuck2/reset")
check(st == 409 and board_job("stuck2")["status"] == "dropped", f"reset of a dropped job got {st}")
r = run(board, "--repo", str(repo), "add", "after-dropped", "--risk", "low", "--areas", "zzz.txt", "--depends-on", "stuck2")
check(r.returncode == 0, f"board add after-dropped: {r.stderr}")
st, res = call("GET", "/api/jobs")
child = {j["id"]: j for j in res["jobs"]}["after-dropped"]
check(child.get("waiting") == ["Waiting for stuck2, which was dropped"], f"a job after a dropped job says {child.get('waiting')}")
for job in ("rv", "rq"):
    before = board_job(job)["status"]
    st, res = call("POST", f"/api/jobs/{job}/drop")
    check(st == 409 and board_job(job)["status"] == before, f"drop of a {before} job got {st} {res}")
make_job("merged1")
st, res = call("POST", "/api/jobs/merged1/merge")
check(st == 200, f"setup: merge {st} {res}")
st, res = call("POST", "/api/jobs/merged1/drop")
check(st == 409 and board_job("merged1")["status"] == "done", f"drop of a merged job got {st} {res}")
st, res = call("POST", "/api/jobs/merged1/reset")
check(st == 409 and board_job("merged1")["status"] == "done", f"reset of a merged job got {st} {res}")

# Enqueue and Merge on the same job at the same moment: one wins, never both.
make_job("race1")
out = {}
def hit(name, path):
    out[name] = call("POST", path)[0]
threads = [threading.Thread(target=hit, args=("enq", "/api/jobs/race1/enqueue")), threading.Thread(target=hit, args=("mer", "/api/jobs/race1/merge"))]
[t.start() for t in threads]
[t.join() for t in threads]
check(not (out["enq"] == 200 and out["mer"] == 200), f"enqueue and merge both won: {out}")
check(board_job("race1")["status"] in ("merge_queue", "done"), f"the race left the job {board_job('race1')['status']}")
merges = git("log", "--merges", "--oneline", "--grep=race1").splitlines()
check(len(merges) <= 1, f"main holds the job {len(merges)} times")
PY
exit $?
