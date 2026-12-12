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

def make_job(job, status="verified", review="pass"):
    file = f"{job}.txt"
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

def park_with_stop(job, sign="2"):
    make_job(job, status="ready", review=None)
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

# Drop: only parked, paused, ready or inbox jobs. Never verified, queued or merged.
park_with_stop("stuck2", sign="1")
st, res = call("POST", "/api/jobs/stuck2/drop")
check(st == 200 and board_job("stuck2")["status"] == "dropped", f"drop of a parked job got {st} {res}")
st, res = call("POST", "/api/jobs/stuck2/reset")
check(st == 409 and board_job("stuck2")["status"] == "dropped", f"reset of a dropped job got {st}")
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
