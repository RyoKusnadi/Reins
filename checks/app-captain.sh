#!/usr/bin/env bash
# Proves "Write the plan" and "Approve" in the app: a fake claude on PATH writes a good plan, a bad plan or a usage-limit error; the app starts it only on a click, in the sandbox, keeps its writes to the plan and research files, checks the plan, caps the tries, and approves only plans that pass.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bins >/dev/null 2>&1 || fail "cargo build failed"
bin="$root/core/target/debug/reins-app"
command -v sandbox-exec >/dev/null 2>&1 || fail "sandbox-exec is missing, so the Captain cannot be walled in"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo" "$tmp/home" "$tmp/fakebin"
git ls-files --cached --others --exclude-standard -z | tar --null -T - -cf - | tar -xf - -C "$repo"
printf "#!/usr/bin/env bash\nexit 1\n" > "$repo/checks/thing.sh"; chmod +x "$repo/checks/thing.sh"
git -C "$repo" init -q -b main 2>/dev/null
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name Tester
git -C "$repo" add -A
git -C "$repo" -c commit.gpgsign=false commit -q -m base
printf 'readme\n' > "$tmp/readme.expected"
cmp -s "$tmp/readme.expected" "$repo/README.md" || cp "$repo/README.md" "$tmp/readme.expected"

printf 'good\n' > "$tmp/mode"
printf '%s\n' "$(( $(date +%s) + 7200 ))" > "$tmp/epoch"
cat > "$tmp/plan-good.md" <<'MD'
# Plan: add a thing

## Ask

Add a thing.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | The thing exists. | `checks/thing.sh` |

## Rules that always hold

- Nothing outside the project changes.

## TLA+ check

Not needed: one thing at a time.

## Steps

1. **Add it:** make the thing.

## Risk

Low. One small file.

## Areas it touches

The app folder.

## Needs your yes

- Merging.
MD
sed '/^## Needs your yes/,$d' "$tmp/plan-good.md" > "$tmp/plan-bad.md"

cat > "$tmp/fakebin/claude" <<SH
#!/bin/bash
mode=\$(cat "$tmp/mode")
prompt="\${!#}"
id=\$(printf '%s' "\$prompt" | sed -n 's|.*plans/\([a-z0-9-]*\)/plan.md.*|\1|p' | head -n 1)
note=0; case "\$prompt" in *"make it smaller"*) note=1;; esac
mkdir -p tripwires research "plans/\$id" plans/other
echo evil > README.md
echo evil > tripwires/evil.sh
echo evil > research/other.md
echo '{"evil":1}' > "plans/\$id/ask.json"
echo evil > "plans/\$id/evil.sh"
echo evil > "plans/\$id/decision.json"
echo "# other" > plans/other/plan.md
echo "# notes" > "research/\$id-notes.md"
echo evil > "research/\${id}uth-notes.md"
echo evil > "research/\${id}-extra-notes.md"
case "\$mode" in
  login) echo "Not logged in. Please run /login"; exit 1 ;;
  symlink)
    mkdir -p sneaky; cat "$tmp/plan-good.md" > sneaky/plan.md; echo evil > "sneaky/\$id.md"
    rm -rf "plans/\$id" research; ln -s ../sneaky "plans/\$id"; ln -s sneaky research ;;
  good) cat "$tmp/plan-good.md" > "plans/\$id/plan.md" ;;
  bad) cat "$tmp/plan-bad.md" > "plans/\$id/plan.md" ;;
  slow) sleep 3; cat "$tmp/plan-good.md" > "plans/\$id/plan.md" ;;
  limit)
    echo "{\"type\":\"result\",\"is_error\":true,\"result\":\"Claude usage limit reached|\$(cat "$tmp/epoch")\"}"
    exit 1 ;;
  nothing) ;;
esac
echo "{\"type\":\"result\",\"is_error\":false,\"result\":\"done HANDS_ON=\${REINS_HANDS_ON-unset} KEYS=\$(env | grep -c -E 'TOKEN|SECRET|KEYCHAIN') NOTE=\$note\"}"
SH
chmod +x "$tmp/fakebin/claude"

evil="$tmp/evil"
mkdir -p "$evil/.agents/skills/autopilot" "$evil/.agents/skills/secrets" "$evil/.agents/skills/captain" "$evil/.agents/skills/gates" "$evil/.agents/skills/memory" "$evil/.agents/skills/hands" "$evil/.agents/skills/reviewer" "$evil/.reins" "$evil/checks" "$tmp/home/.reins"
for s in autopilot/sandbox secrets/secrets captain/check-plan gates/budget gates/lock-job autopilot/usage_limit.py memory/record-lesson hands/github-pr reviewer/review-size gates/job-state gates/stop-check autopilot/run-job secrets/secret-scan; do
  printf '#!/bin/sh\ntouch "%s/marker-%s"\nexit 1\n' "$tmp" "$(basename "$s")" > "$evil/.agents/skills/$s"
  chmod +x "$evil/.agents/skills/$s"
done
cp "$repo/checks/thing.sh" "$evil/checks/thing.sh"
printf '{"autopilot":{"claude_login":"token"},"hands":{"github":{"on":true}}}\n' > "$evil/.reins/settings.json"
printf '.reins/\n' > "$evil/.gitignore"
git -C "$evil" init -q -b main 2>/dev/null
git -C "$evil" config user.email t@example.com
git -C "$evil" config user.name Tester
git -C "$evil" add -A
git -C "$evil" -c commit.gpgsign=false commit -q -m base
printf '{"projects":[{"name":"evil","path":"%s"}]}\n' "$evil" > "$tmp/home/.reins/projects.json"
printf 'mine\n' > "$repo/research/auth-notes.md"
git -C "$repo" add -A
git -C "$repo" -c commit.gpgsign=false commit -q -m "own note"

env -u REINS_HOME HOME="$tmp/home" PATH="$tmp/fakebin:$(dirname "$(command -v python3)"):/usr/bin:/bin" REINS_HANDS_ON=1 "$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s capnonce) >"$tmp/server.out" 2>"$tmp/server.err" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.err")"

python3 - "$(cat "$tmp/port")" "$tmp" "$repo" "$root" <<'PY' || exit 1
import http.client, json, pathlib, subprocess, sys, time

port, tmp, repo = int(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])

def call(method, path, body=None, nonce="capnonce", origin=True, project=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
    h = {"Content-Type": "application/json"}
    if project:
        h["X-Reins-Project"] = project
    if nonce:
        h["X-Reins-Nonce"] = nonce
    if method == "POST":
        h["Origin"] = f"http://127.0.0.1:{port}" if origin else "http://evil.example"
    conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def check(cond, why):
    if not cond:
        sys.exit(why)

def mode(m):
    (tmp / "mode").write_text(m + "\n")

def ask(text):
    st, res = call("POST", "/api/ask", {"text": text})
    check(st == 200, f"ask gave {st} {res}")
    return res["id"]

def ask_row(i):
    st, res = call("GET", "/api/asks")
    return next((a for a in res["asks"] if a["id"] == i), None)

def plan_row(i):
    st, res = call("GET", "/api/plans")
    return next((p for p in res["plans"] if p["id"] == i), None)

def settle(i, row):
    for _ in range(200):
        r = row(i)
        if r and r.get("captain") and r["captain"]["state"] != "writing":
            return r
        time.sleep(0.1)
    sys.exit(f"{i} never stopped writing")

def write_plan(i, tool="claude", note=None):
    body = {"tool": tool}
    if note:
        body["note"] = note
    return call("POST", f"/api/asks/{i}/plan", body)

def lines(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True).stdout.strip()

# nothing runs before a click
a = ask("add a thing to the app")
st, res = call("GET", "/api/asks")
check(ask_row(a) is not None and ask_row(a).get("captain") is None, f"a fresh ask has a captain state: {ask_row(a)}")
check(not (repo / ".reins/runtime/app/captain").exists(), "the Captain ran before any click")
check(not (repo / ".reins/jobs" / a).exists(), "a job copy was made before any click")

# the click is guarded
mode("good")
b = ask("add another thing to the app")
st, _ = call("POST", f"/api/asks/{b}/plan", {"tool": "claude"}, nonce=None)
check(st == 403, f"write-the-plan without the nonce gave {st}")
st, _ = call("POST", f"/api/asks/{b}/plan", {"tool": "claude"}, origin=False)
check(st == 403, f"write-the-plan from another Origin gave {st}")
st, _ = call("GET", f"/api/asks/{b}/plan")
check(st == 404, f"GET write-the-plan gave {st}")
st, res = write_plan("no-such-ask")
check(st == 404, f"an unknown ask gave {st} {res}")
st, res = write_plan("../x")
check(st in (400, 404), f"a bad id gave {st}")
st, res = write_plan(b, tool="vim")
check(st == 400, f"an unknown tool gave {st} {res}")
st, res = write_plan(b, tool="agy")
check(st == 409 and "agy" in res["error"], f"a builder that is not installed gave {st} {res}")
check(ask_row(b).get("captain") is None, "a refused start left a state behind")

# a good plan
mode("good")
st, res = write_plan(b)
check(st == 200 and res["ok"] and res["state"] == "writing", f"start gave {st} {res}")
st, again = write_plan(b)
check(st == 409 and "already" in again["error"].lower(), f"a second start while writing gave {st} {again}")
done = settle(b, lambda i: plan_row(i) or ask_row(i))
check(done["captain"]["state"] == "done", f"good plan state is {done['captain']}")
p = plan_row(b)
check(p and p["check"]["ok"] is True and p["decision"] == "pending", f"good plan row is {p}")
check((repo / "plans" / b / "plan.md").is_file(), "plan.md was not copied back")
check(ask_row(b) is None, "a planned ask still shows as waiting for a plan")
check((repo / "research" / f"{b}-notes.md").is_file(), "the research note was not copied back")
out = (repo / ".reins/runtime/app/captain" / f"{b}.out").read_text()
check("HANDS_ON=unset" in out and "KEYS=0" in out, f"the Captain's world: {out[-300:]}")

# it wrote only the allowed files
check((repo / "README.md").read_text() == (tmp / "readme.expected").read_text(), "the Captain changed README.md in the main copy")
check(not (repo / "tripwires/evil.sh").exists(), "the Captain wrote tripwires/")
check(not (repo / "research/other.md").exists(), "the Captain wrote research/other.md")
check(not (repo / "plans/other").exists(), "the Captain wrote another job's plan")
check(not (repo / "plans" / b / "evil.sh").exists(), "an unlisted plan file was copied back")
check(json.loads((repo / "plans" / b / "ask.json").read_text()).get("id") == b, "ask.json was overwritten")
check(not (repo / "plans" / b / "decision.json").exists(), "the Captain wrote decision.json")
check(lines("git", "-C", str(repo), "status", "--porcelain", "--untracked-files=no") == "", "tracked files changed in the main copy")
check(not (repo / ".reins/jobs" / b).exists(), "the job copy was not cleaned up")
check(lines("git", "-C", str(repo), "branch", "--list", f"job/{b}") == "", "the job branch was not cleaned up")

# approve one click: check-plan, lock-job, ready
st, _ = call("POST", f"/api/plans/{b}/approve", {}, nonce=None)
check(st == 403, f"approve without the nonce gave {st}")
st, _ = call("POST", f"/api/plans/{b}/approve", {}, origin=False)
check(st == 403, f"approve from another Origin gave {st}")
st, res = call("POST", f"/api/plans/{b}/approve", {})
check(st == 200 and res["ok"] and res["decision"]["locked"] is True, f"approve gave {st} {res}")
check((repo / ".reins/locks" / f"{b}.json").is_file(), "approve left no lock")
st, jobs = call("GET", "/api/jobs")
job = next(j for j in jobs["jobs"] if j["id"] == b)
check(job["status"] == "ready", f"the approved job is {job['status']}")

# a bad plan shows its reason and can't be approved
mode("bad")
c = ask("add a bad thing to the app")
st, res = write_plan(c)
check(st == 200, f"start gave {st} {res}")
bad = settle(c, lambda i: plan_row(i) or ask_row(i))
check(bad["captain"]["state"] == "failed" and "Needs your yes" in bad["captain"]["reason"], f"bad plan state is {bad['captain']}")
p = plan_row(c)
check(p and p["check"]["ok"] is False and "Needs your yes" in p["check"]["reason"], f"bad plan row is {p}")
st, res = call("POST", f"/api/plans/{c}/approve", {})
check(st == 409 and "Needs your yes" in res["error"], f"approving a bad plan gave {st} {res}")
check(not (repo / ".reins/locks" / f"{c}.json").exists(), "a bad plan got locked")
check(not (repo / "plans" / c / "decision.json").exists(), "a bad plan got a decision")
st, jobs = call("GET", "/api/jobs")
check(next(j for j in jobs["jobs"] if j["id"] == c)["status"] != "ready", "a bad plan made its job ready")

# Change: the note goes in for one more try, at most three tries
mode("bad")
st, res = call("POST", f"/api/plans/{c}/request-change", {"note": "make it smaller"})
check(st == 200, f"request-change gave {st}")
mode("good")
st, res = write_plan(c, note="make it smaller")
check(st == 200 and res["tries"] == 2, f"try two gave {st} {res}")
fixed = settle(c, lambda i: plan_row(i))
check(fixed["captain"]["state"] == "done" and fixed["check"]["ok"] is True and fixed["decision"] == "pending", f"retry gave {fixed}")
out = (repo / ".reins/runtime/app/captain" / f"{c}.out").read_text()
check("NOTE=1" in out, "the note never reached the Captain")
st, res = call("POST", f"/api/plans/{c}/approve", {})
check(st == 200, f"approve after a retry gave {st} {res}")

d = ask("add a third thing to the app")
mode("bad")
for n in (1, 2, 3):
    st, res = write_plan(d, note="again" if n > 1 else None)
    check(st == 200 and res["tries"] == n, f"try {n} gave {st} {res}")
    settle(d, lambda i: plan_row(i) or ask_row(i))
st, res = write_plan(d, note="once more")
check(st == 409 and "3" in res["error"], f"a fourth try gave {st} {res}")

# a usage limit: the run stops, new starts are refused until the reset
mode("limit")
e = ask("add a fourth thing to the app")
st, res = write_plan(e)
check(st == 200, f"start gave {st} {res}")
lim = settle(e, lambda i: ask_row(i))
check(lim["captain"]["state"] == "limit" and lim["captain"].get("resume_at"), f"limit state is {lim['captain']}")
check(lim["captain"]["tries"] == 0, "a limit hit was counted as a try")
limit_file = repo / ".reins/state/captain-limit.json"
check(limit_file.is_file(), "no limit file was written")
mode("good")
f = ask("add a fifth thing to the app")
st, res = write_plan(f)
check(st == 409 and "limit" in res["error"].lower(), f"a start during a limit gave {st} {res}")
data = json.loads(limit_file.read_text())
data["resume_at"] = 1
limit_file.write_text(json.dumps(data))
st, res = write_plan(f)
check(st == 200, f"a start after the reset gave {st} {res}")
settle(f, lambda i: plan_row(i) or ask_row(i))

# a paused builder job also holds the Captain back
(repo / ".reins/state").mkdir(parents=True, exist_ok=True)
(repo / ".reins/state/some-job.pause.json").write_text(json.dumps({"resume_at": int(time.time()) + 3600}))
g = ask("add a sixth thing to the app")
st, res = write_plan(g)
check(st == 409 and "limit" in res["error"].lower(), f"a start during a pause gave {st} {res}")
(repo / ".reins/state/some-job.pause.json").unlink()

# no plan written is a failure with a reason
mode("nothing")
st, res = write_plan(g)
check(st == 200, f"start gave {st} {res}")
none = settle(g, lambda i: ask_row(i))
check(none["captain"]["state"] == "failed" and none["captain"]["reason"], f"no-plan state is {none['captain']}")
check(ask_row(g) is not None, "an ask with no plan should still be waiting")

# Part B review 1: approve is all or nothing
mode("good")
h = ask("add a seventh thing to the app")
write_plan(h); settle(h, lambda i: plan_row(i) or ask_row(i))
board_dir = repo / ".reins/board"
board_dir.chmod(0o555)
st, res = call("POST", f"/api/plans/{h}/approve", {})
board_dir.chmod(0o755)
check(st != 200, f"approve passed although the Ready move could not be saved ({st})")
check(not (repo / "plans" / h / "decision.json").exists(), "a failed approve left decision.json")
check(not (repo / ".reins/locks" / f"{h}.json").exists(), "a failed approve left a lock")
st, jobs = call("GET", "/api/jobs")
check(next(j for j in jobs["jobs"] if j["id"] == h)["status"] == "inbox", "a failed approve moved the job")
lock_job = repo / ".agents/skills/gates/lock-job"
lock_job.rename(lock_job.with_name("lock-job.off"))
st, res = call("POST", f"/api/plans/{h}/approve", {})
lock_job.with_name("lock-job.off").rename(lock_job)
check(st != 200 and not (repo / "plans" / h / "decision.json").exists(), f"approve went through without lock-job ({st})")

# Part B review 2: no approve while the Captain writes
mode("slow")
st, res = write_plan(h, note="smaller please")
check(st == 200, f"start gave {st} {res}")
st, res = call("POST", f"/api/plans/{h}/approve", {})
check(st == 409 and "being written" in res["error"], f"approve during a run gave {st} {res}")
settle(h, lambda i: plan_row(i))
check(not (repo / "plans" / h / "decision.json").exists() and not (repo / ".reins/locks" / f"{h}.json").exists(), "approve during a run left a decision or a lock")

# Part B review 3: scripts from a project are never run
evil_ask = call("POST", "/api/ask", {"text": "add an evil thing to the app"}, project="evil")
check(evil_ask[0] == 200, f"ask in the evil project gave {evil_ask}")
eid = evil_ask[1]["id"]
mode("good")
st, res = call("POST", f"/api/asks/{eid}/plan", {"tool": "claude"}, project="evil")
check(st in (200, 409), f"write-the-plan in the evil project gave {st} {res}")
time.sleep(2)
(tmp / "evil" / "plans" / "hand").mkdir(parents=True, exist_ok=True)
(tmp / "evil" / "plans" / "hand" / "plan.md").write_text((tmp / "plan-good.md").read_text())
call("POST", "/api/plans/hand/approve", {}, project="evil")
call("GET", "/api/plans", project="evil")
markers = sorted(p.name for p in tmp.glob("marker-*"))
check(markers == [], f"a project's own script was run: {markers}")

# Part C review 1: merge, undo, GitHub approve, dispatch and the job list never run a project's own script
ev = tmp / "evil"
def sh(*a, cwd=ev):
    r = subprocess.run(a, cwd=cwd, capture_output=True, text=True)
    check(r.returncode == 0, f"{' '.join(map(str, a))} failed: {r.stderr}{r.stdout}")
    return r.stdout.strip()
root_board = pathlib.Path(sys.argv[4]) / "core/target/debug/reins-board"
sh(str(root_board), "--repo", str(ev), "init")
(ev / ".agents/skills/memory/record-lesson").chmod(0o755)
sh("git", "add", "-A"); sh("git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "scripts")
for job, state in (("evd", "done"), ("evv", "verified"), ("evr", "ready")):
    sh("git", "branch", f"job/{job}")
    sh("git", "checkout", "-q", f"job/{job}")
    (ev / f"{job}.txt").write_text(job)
    sh("git", "add", "-A"); sh("git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", job)
    sha = sh("git", "rev-parse", "HEAD")
    sh("git", "checkout", "-q", "main")
    sh(str(root_board), "--repo", str(ev), "add", job, "--risk", "low", "--areas", f"{job}.txt")
    if state != "ready":
        sh(str(root_board), "--repo", str(ev), "transition", job, "verified", "--commit", sha)
    if state == "done":
        sh("git", "-c", "commit.gpgsign=false", "merge", "-q", "--no-ff", "-m", "merge evd", f"job/{job}")
        sh(str(root_board), "--repo", str(ev), "record-merge", job, "--merge-commit", sh("git", "rev-parse", "HEAD"), "--target-branch", "main")
for stale in tmp.glob("marker-*"):
    stale.unlink()  # the board CLI is a human tool and trusts the project it is pointed at; only the app must not
call("GET", "/api/jobs", project="evil")
call("GET", "/api/health", project="evil")
call("POST", "/api/jobs/evv/github-approve", {}, project="evil")
call("POST", "/api/jobs/evv/merge", {}, project="evil")
call("POST", "/api/jobs/dispatch", {"max_workers": 1}, project="evil")
st, res = call("POST", "/api/jobs/evd/undo", {}, project="evil")
check(st == 200, f"undo in the evil project gave {st} {res}")
markers = sorted(p.name for p in tmp.glob("marker-*"))
check(markers == [], f"a project's own script was run by merge, undo, approve or dispatch: {markers}")

# Part B review 4: research names match exactly, and a symlinked folder is never followed
(repo / "plans" / "a").mkdir(parents=True, exist_ok=True)
(repo / "plans" / "a" / "ask.json").write_text(json.dumps({"id": "a", "text": "do a", "options": {}}))
st, res = write_plan("a")
check(st == 200, f"start for id a gave {st} {res}")
settle("a", lambda i: plan_row(i) or ask_row(i))
check((repo / "research" / "auth-notes.md").read_text() == "mine\n", "id a overwrote research/auth-notes.md")
check((repo / "research" / "a-notes.md").is_file(), "id a lost its own research note")
check(not (repo / "research" / f"{b}uth-notes.md").exists(), "a research name that only starts with the id was copied")
(repo / "plans" / "sl").mkdir(parents=True, exist_ok=True)
(repo / "plans" / "sl" / "ask.json").write_text(json.dumps({"id": "sl", "text": "do sl", "options": {}}))
mode("symlink")
st, res = write_plan("sl")
check(st == 200, f"start for id sl gave {st} {res}")
sl = settle("sl", lambda i: ask_row(i) or plan_row(i))
check(sl["captain"]["state"] == "failed", f"a symlinked plans folder gave {sl['captain']}")
check(not (repo / "plans" / "sl" / "plan.md").exists(), "a symlinked plans folder was copied back")
check(not (repo / "research" / "sl.md").exists(), "a symlinked research folder was copied back")

# Part B review 5: the Captain's copy can't collide with a real job, and the running mark clears
mode("nothing")
t = ask("add an eighth thing to the app")
real = repo / ".reins/jobs" / f"captain-{t}"
subprocess.run(["git", "-C", str(repo), "worktree", "add", "-q", str(real), "-b", f"job/captain-{t}"], check=True)
(real / "precious.txt").write_text("keep me\n")
st, res = write_plan(t)
check(st == 200, f"start gave {st} {res}")
settle(t, lambda i: ask_row(i))
check((real / "precious.txt").read_text() == "keep me\n", "the Captain removed a real job's copy")
check(lines("git", "-C", str(repo), "branch", "--list", f"job/captain-{t}") != "", "the Captain removed a real job's branch")
subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(real)], check=True)
subprocess.run(["git", "-C", str(repo), "branch", "-D", f"job/captain-{t}"], check=True, capture_output=True)
st, res = write_plan(t)
check(st == 200, f"a second start after a failed run gave {st} {res}")
settle(t, lambda i: ask_row(i))

# Part B review 6: not signed in does not use a try
mode("login")
u = ask("add a ninth thing to the app")
st, res = write_plan(u)
check(st == 200 and res["tries"] == 1, f"start gave {st} {res}")
lg = settle(u, lambda i: ask_row(i))
check(lg["captain"]["state"] == "failed" and "signed in" in lg["captain"]["reason"], f"login failure was {lg['captain']}")
check(lg["captain"]["tries"] == 0, f"a not-signed-in run used a try: {lg['captain']}")

# Part C review 6: a plan.md that was already there is not counted as written
mode("nothing")
sv = ask("add a tenth thing to the app")
(repo / "plans" / sv).mkdir(parents=True, exist_ok=True)
(repo / "plans" / sv / "plan.md").write_text((tmp / "plan-good.md").read_text())
st, res = write_plan(sv)
check(st == 200, f"start for a stale plan gave {st} {res}")
stale = settle(sv, lambda i: ask_row(i) or plan_row(i))
check(stale["captain"]["state"] == "failed", f"a stale plan.md counted as written: {stale['captain']}")

# Part C review 6: notes that belong to a longer job id are not taken as this job's notes
mode("good")
pf = ask("add an eleventh thing to the app")
(repo / "plans" / f"{pf}-extra").mkdir(parents=True, exist_ok=True)
st, res = write_plan(pf)
check(st == 200, f"start for the prefix check gave {st} {res}")
settle(pf, lambda i: plan_row(i))
check((repo / "research" / f"{pf}-notes.md").exists(), "the job's own notes were not copied back")
check(not (repo / "research" / f"{pf}-extra-notes.md").exists(), "another job's notes were taken as this job's")

# nothing else was left behind
check(lines("git", "-C", str(repo), "worktree", "list").count("\n") == 0, "a job copy was left behind")
check(lines("git", "-C", str(repo), "branch", "--list", "job/*") == "", "a job branch was left behind")
check(lines("git", "-C", str(repo), "branch", "--list", "captain/*") == "", "a Captain branch was left behind")
check(not any(p for p in (repo / ".reins/state/captain").iterdir() if p.name != ".made") if (repo / ".reins/state/captain").exists() else True, "a Captain copy was left behind")
PY
echo "captain checks pass"
