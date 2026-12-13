#!/usr/bin/env bash
# Proves the app's Merge button: only verified, locked, reviewed jobs merge; every refusal leaves main alone; two clicks merge once; the queue can't take a merged job; Undo works.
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

HOME="$tmp/home" "$app" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s mergenonce) >"$tmp/out" 2>"$tmp/err" &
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

def call(method, path, body=None, nonce="mergenonce", origin=None):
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

def make_job(job, status="verified", lock=True, review="pass", file=None, content=None):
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
    if lock:
        r = run(str(skills / "gates" / "lock-job"), "--repo", str(repo), "--job", job, str(plan / "plan.md"), env={**os.environ, "REINS_HANDS_ON": "1", "REINS_MAIN": str(repo)})
        check(r.returncode == 0, f"lock-job {job} failed: {r.stdout}{r.stderr}")
    git("add", "-A")
    git("commit", "-q", "-m", f"plan {job}")
    wt = repo / ".reins" / "jobs" / job
    git("worktree", "add", "-q", str(wt), "-b", f"job/{job}")
    (wt / file).write_text(content or f"{job} work\n")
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

def merge(job):
    return call("POST", f"/api/jobs/{job}/merge")

def refused(job, why, expect_status="verified"):
    head = git("rev-parse", "main")
    st, res = merge(job)
    check(st == 409, f"{why}: merge got {st} {res}")
    check(res.get("ok") is False and res.get("error"), f"{why}: no reason given: {res}")
    check(git("rev-parse", "main") == head, f"{why}: main moved")
    check(not (repo / ".git" / "MERGE_HEAD").exists(), f"{why}: a half merge was left behind")
    check(board_job(job)["status"] == expect_status, f"{why}: status is now {board_job(job)['status']}")
    return res

def can_merge(job):
    st, res = call("GET", "/api/jobs", nonce=None)
    check(st == 200, f"GET /api/jobs got {st}")
    return next(j for j in res["jobs"] if j["id"] == job).get("can_merge")

# the button is guarded like every other POST
make_job("good")
st, _ = call("POST", "/api/jobs/good/merge", nonce=None)
check(st == 403, f"a merge without the nonce got {st}")
st, _ = call("POST", "/api/jobs/good/merge", origin="http://evil.example")
check(st == 403, f"a merge from another Origin got {st}")
st, _ = call("GET", "/api/jobs/good/merge", nonce=None)
check(st == 404, f"GET on the merge route got {st}")
st, _ = call("POST", "/api/jobs/..%2Fetc/merge")
check(st == 400, f"a bad job id got {st}")
st, _ = call("POST", "/api/jobs/no-such-job/merge")
check(st == 404, f"an unknown job got {st}")
check(board_job("good")["status"] == "verified", "a guarded request changed the job")

# Merge shows only when everything holds
make_job("nolock", lock=False)
make_job("norev", review="")
make_job("failrev", review="fail")
make_job("building", status="building")
make_job("queued")
r = run(board, "--repo", str(repo), "enqueue", "queued", "--commit", git("rev-parse", "job/queued"))
check(r.returncode == 0, f"enqueue failed: {r.stderr}")
check(can_merge("good") is True, "a verified, locked, reviewed job has no Merge")
for j, why in [("nolock", "no lock"), ("norev", "no review"), ("failrev", "a failing review"), ("building", "not verified"), ("queued", "held by the queue")]:
    check(can_merge(j) is False, f"{why}: Merge is offered")
st, listing = call("GET", "/api/jobs", nonce=None)
for j in ("nolock", "norev", "failrev"):
    row = next(x for x in listing["jobs"] if x["id"] == j)
    check(row.get("merge_why"), f"{j}: Merge is off but gives no reason: {row.get('merge_why')!r}")
check(next(x for x in listing["jobs"] if x["id"] == "good").get("merge_why") == "", "a mergeable job has a merge_why")
st, res = call("POST", "/api/jobs/dispatch", {"max_workers": 1, "job": "../etc"})
check(st == 400, f"dispatch of a bad job id got {st} {res}")
st, page = call("GET", "/api/jobs/good/page", nonce=None)
check(page["merge"]["ready"] is True and page["merge"]["undo"] is False, f"the job page merge block is {page.get('merge')}")
st, page = call("GET", "/api/jobs/nolock/page", nonce=None)
check(page["merge"]["ready"] is False and page["merge"]["why"], f"a refused job page merge block is {page.get('merge')}")

# refusals leave main alone
refused("nolock", "no lock")
refused("norev", "no review")
refused("failrev", "a failing review")
refused("building", "a job that isn't verified", "building")
refused("queued", "a job the queue holds", "merge_queue")

make_job("confl", file="shared.txt", content="job version\n")
(repo / "shared.txt").write_text("main version\n")
git("add", "-A")
git("commit", "-q", "-m", "main moves on")
refused("confl", "a conflict")
check((repo / "shared.txt").read_text() == "main version\n", "a conflict changed the main file")

(repo / "shared.txt").write_text("not committed\n")
check(can_merge("good") is True, "a dirty main hides Merge (it should refuse on click)")
res = refused("good", "a dirty main")
check("uncommitted" in res["error"], f"dirty main reason: {res['error']}")
git("checkout", "--", "shared.txt")

# notes the app itself writes in the main copy (a plan decision) never block Merge
(repo / "plans" / "good" / "progress.md").write_text("# Progress: good\n\nEdited by hand after the plan was approved.\n")

# a good merge
head = git("rev-parse", "main")
st, res = merge("good")
check(st == 200 and res.get("ok") is True, f"merge good got {st} {res}")
check(git("rev-list", "--parents", "-n", "1", "main").split()[1:] == [head, git("rev-parse", "job/good")], "the merge is not a --no-ff merge of the job branch into main")
check((repo / "good.txt").read_text() == "good work\n", "the job's file is not on main")
job = board_job("good")
check(job["status"] == "done" and job["merge_commit"] == git("rev-parse", "main"), f"record-merge did not run: {job}")
st, page = call("GET", "/api/jobs/good/page", nonce=None)
check(page["merge"]["undo"] is True and page["merge"]["ready"] is False, f"after merge the page says {page.get('merge')}")
check(can_merge("good") is False, "Merge is still offered after a merge")

# once only
merges = git("rev-list", "--merges", "--count", "main")
refused("good", "an already merged job", "done")
r = run(board, "--repo", str(repo), "enqueue", "good", "--commit", git("rev-parse", "job/good"))
check(r.returncode != 0, "the queue accepted a job that is already merged")
r = run(board, "--repo", str(repo), "merge-queue", "run", env={**os.environ, "REINS_MAIN": str(repo), "HOME": str(repo.parent / "home")})
check(git("rev-list", "--merges", "--count", "main") == merges, "the queue merged an already merged job")

# two clicks at once merge once
make_job("race")
before = int(git("rev-list", "--merges", "--count", "main"))
results = []
def click():
    results.append(merge("race"))
threads = [threading.Thread(target=click) for _ in range(2)]
[t.start() for t in threads]
[t.join() for t in threads]
codes = sorted(st for st, _ in results)
check(codes == [200, 409], f"two clicks got {codes}")
check(int(git("rev-list", "--merges", "--count", "main")) == before + 1, "two clicks merged the job twice")
check(board_job("race")["status"] == "done", "the raced job is not done")

# Undo stays available
head = git("rev-parse", "main")
st, res = call("POST", "/api/jobs/good/undo")
check(st == 200 and res.get("ok") is True, f"undo got {st} {res}")
check(not (repo / "good.txt").exists(), "undo left the job's file on main")
check(board_job("good")["status"] == "parked", "undo didn't park the job")
st, res = call("POST", "/api/jobs/good/undo")
check(st == 409, f"undoing twice got {st}")
st, res = call("POST", "/api/jobs/building/undo")
check(st == 409, f"undoing a job that was never merged got {st}")
st, _ = call("POST", "/api/jobs/race/undo", nonce=None)
check(st == 403, f"undo without the nonce got {st}")

# Part C review 2: a merge that cannot be recorded is taken back without wiping uncommitted notes.
make_job("rbk")
speeds = repo / ".reins" / "board" / "speeds.json"
speeds.write_text("not json at all")
notes = repo / "memory" / "lessons.md"
notes.write_text(notes.read_text() + "unsaved lesson\n")
head_before = git("rev-parse", "main")
st, res = merge("rbk")
check(st == 500, f"a merge that cannot be recorded got {st} {res}")
check(git("rev-parse", "main") == head_before, "the failed merge was not taken back")
check("unsaved lesson" in notes.read_text(), "the rollback wiped uncommitted notes")
check(not (repo / "rbk.txt").exists(), "the failed merge left the job's file on main")
speeds.unlink()
git("checkout", "--", "memory/lessons.md")

# Part C review 3: a job parked by Undo cannot be queued, so it cannot be marked done with nothing merged.
r = run(board, "--repo", str(repo), "enqueue", "good", "--commit", git("rev-parse", "job/good"))
check(r.returncode != 0, "the queue took a job that Undo parked")
check(board_job("good")["status"] == "parked", "a refused enqueue changed the parked job")

# Part C review 4: Undo only reverts a merge that is still in main's history, with main clean, and takes back the streak entry.
def low_streak():
    return json.loads(speeds.read_text())["low"]["streak"] if speeds.exists() else 0

make_job("und1")
streak_before = low_streak()
st, res = merge("und1")
check(st == 200, f"und1 merge got {st} {res}")
merged_sha = git("rev-parse", "main")
check(low_streak() == streak_before + 1, "the clean merge did not add a streak entry")
(repo / "shared.txt").write_text("edited by hand\n")
head_dirty = git("rev-parse", "main")
st, res = call("POST", "/api/jobs/und1/undo")
check(st == 409, f"undo with code edits on main got {st} {res}")
check(git("rev-parse", "main") == head_dirty and (repo / "shared.txt").read_text() == "edited by hand\n", "a refused undo touched main")
git("checkout", "--", "shared.txt")
git("reset", "-q", "--hard", "HEAD~1")
st, res = call("POST", "/api/jobs/und1/undo")
check(st == 409, f"undo of a merge that is no longer in main got {st} {res}")
check(board_job("und1")["status"] == "done", "a refused undo changed the job")
git("reset", "-q", "--hard", merged_sha)
st, res = call("POST", "/api/jobs/und1/undo")
check(st == 200, f"undo got {st} {res}")
check(low_streak() == streak_before, f"undo left the streak at {low_streak()}, not {streak_before}")

# Part C review 6: reading the job list never waits for the board lock, even while a merge holds it.
import fcntl, time
make_job("lockread")
with open(repo / ".reins" / "board" / "board.lock", "a") as held:
    fcntl.flock(held, fcntl.LOCK_EX)
    t0 = time.time()
    st, _ = call("GET", "/api/jobs", nonce=None)
    took = time.time() - t0
    fcntl.flock(held, fcntl.LOCK_UN)
check(st == 200 and took < 3, f"the job list waited {took:.1f}s for the board lock")

# Part C review 6: Merge and Undo only work on the project's main branch, never on another branch it happens to be on.
make_job("side1")
git("checkout", "-q", "-b", "feature-x")
side_head = git("rev-parse", "HEAD")
st, res = merge("side1")
check(st == 409 and git("rev-parse", "HEAD") == side_head, f"a merge while on another branch got {st} {res}")
check(board_job("side1")["status"] == "verified", "a refused merge changed the job")
st, res = call("POST", "/api/jobs/und1/undo")
check(st == 409, f"undo while on another branch got {st} {res}")
git("checkout", "-q", "main")
PY

# Undo in another project runs the workshop's record-lesson, never the project's own.
shop="$tmp/shop"
mkdir -p "$shop/.agents/skills" "$tmp/home2/.reins"
cp -R "$root/.agents/skills/." "$shop/.agents/skills/"
git -C "$shop" init -q -b main
printf '{"projects":[{"name":"proj","path":"%s"}]}\n' "$repo" > "$tmp/home2/.reins/projects.json"
printf '#!/usr/bin/env bash\ntouch "%s/project-script-ran"\n' "$tmp" > "$repo/.agents/skills/memory/record-lesson"
chmod +x "$repo/.agents/skills/memory/record-lesson"
git -C "$repo" commit -aqm "project's own record-lesson"
env -u REINS_HANDS_ON HOME="$tmp/home2" "$app" --repo "$shop" --host 127.0.0.1 --port 0 --port-file "$tmp/port2" --nonce-file <(printf %s undononce) >"$tmp/out2" 2>"$tmp/err2" &
pid2=$!
trap '[ -n "$pid2" ] && { kill "$pid2" 2>/dev/null || true; }; cleanup' EXIT
for _ in $(seq 50); do [ -s "$tmp/port2" ] && break; sleep 0.1; done
[ -s "$tmp/port2" ] || fail "second reins-app didn't start: $(tail -n 1 "$tmp/err2")"
port2=$(cat "$tmp/port2")
code=$(curl -s -o "$tmp/undo.json" -w '%{http_code}' -X POST -H "X-Reins-Nonce: undononce" -H "Origin: http://127.0.0.1:$port2" "http://127.0.0.1:$port2/api/jobs/race/undo?project=proj")
[ "$code" = 200 ] || fail "undo in another project got $code $(cat "$tmp/undo.json")"
[ ! -e "$tmp/project-script-ran" ] || fail "undo ran the project's own record-lesson"
exit 0
