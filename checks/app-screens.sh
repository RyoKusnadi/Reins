#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$PWD/core/target/debug/reins-app"
root=$PWD

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo/plans/old-plan" "$repo/.agents/skills"
printf '# Plan: old\n\n## Ask\n\nOld.\n\n## Risk\n\nLow.\n' > "$repo/plans/old-plan/plan.md"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "test@example.com"
git -C "$repo" config user.name "Tester"
git -C "$repo" add -A
git -C "$repo" commit -q -m base

"$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce screensnonce --quota-file "$tmp/quota.json" >"$tmp/server.out" 2>"$tmp/server.err" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.err")"

python3 - "$(cat "$tmp/port")" "$repo" <<'PY' || exit 1
import http.client, json, pathlib, sys

port, repo = int(sys.argv[1]), pathlib.Path(sys.argv[2])

def call(method, path, body=None, nonce="screensnonce"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    headers = {"Content-Type": "application/json"}
    if nonce:
        headers["X-Reins-Nonce"] = nonce
    conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def check(cond, why):
    if not cond:
        sys.exit(why)

st, page = call("GET", "/")
check(st == 200, f"GET / returned {st}")
for needle in ('<h6>Work</h6>', '<h6>Workshop</h6>', '<h6>System</h6>', 'id="askInput"',
               'id="gsBtn"', 'id="tab-start"', 'id="projBtn"', 'id="projMenu"', 'id="demoBar"', 'id="demoTag"',
               "const DEMO_NAME = 'sample-shop'", '/api/setup', '/api/setup/checks', '/api/projects/preview', '/api/projects/add',
               '/api/recipe?', 'data-opt=', 'role="dialog"', 'aria-modal="true"', "e.key === 'Escape'", 'prefers-reduced-motion',
               'Check again', 'Try the demo', 'Add your project', 'Run your first real job', 'Get an AI helper',
               'id="askRead"', 'id="askOpts"', 'id="askRecipe"', 'Humans Only',
               'What needs you', 'id="needsList"', 'id="askKind"', 'Code change', 'Write the plan', 'Writing the plan', 'data-write-plan', '/api/asks/', 'Approve post', 'Resume', 'data-merge-job','Nothing is waiting on you', 'All Plans',
               'id="tab-job"', 'id="jobBack"', 'data-job-id', 'data-tab="playbook"', 'data-tab="lessons"',
               'data-tab="checks"', 'data-tab="rules"', '/api/workshop',
               'data-tab="jobs"', 'data-tab="health"', 'data-tab="brief"', 'data-tab="usage"', 'id="viewTitle"', 'id="healthChip"'):
    check(needle in page, f"the page is missing {needle}")
for gone in ('talkToggle', 'voiceBar', '>Talk<'):
    check(gone not in page, f"the page still has {gone}")

st, res = call("POST", "/api/ask/read", {"text": "Show the plan picture on each plan card"})
check(st == 200 and res["reading"]["risk"] == "medium", f"ask/read gave {st} {res}")
check(res["reading"]["areas"] == ["core/src/ui.html"], f"ask/read gave the wrong areas: {res['reading']}")
names = [s["name"] for s in res["recipe"]]
check(names[:2] == ["Researcher", "Captain"] and "Gates" in names, f"ask/read gave the wrong recipe: {names}")

st, res = call("POST", "/api/ask/read", {"text": "Fix the typo", "options": {"size": "full", "when": "tonight"}})
check(res["recipe"][0]["name"] == "Night Run" and res["recipe"][1]["name"] == "Researcher", f"options didn't change the recipe: {res['recipe'][:2]}")
st, res = call("POST", "/api/ask/read", {"text": "Fix it", "options": {"builder": "x"}})
check(st == 400, f"an unknown option was accepted ({st})")

st, _ = call("POST", "/api/ask", {"text": "Fix the typo in the brief title"}, nonce=None)
check(st == 403, f"an ask without the nonce got {st}")
for bad, why in [("", "an empty ask"), ("x" * 501, "an ask over 500 characters"), ("one\ntwo", "an ask on two lines")]:
    st, _ = call("POST", "/api/ask", {"text": bad})
    check(st == 400, f"{why} got {st}")
st, res = call("POST", "/api/ask", {"text": "Loosen the tripwire guard for pushes"})
check(st == 403 and "only humans" in res["error"], f"a tripwire ask got {st} {res}")
check(not any(p.name.startswith("loosen") for p in (repo / "plans").iterdir()), "a tripwire ask left a folder behind")

st, res = call("POST", "/api/ask", {"text": "Fix the typo in the brief title", "options": {"builder": "antigravity"}})
check(st == 200, f"a good ask got {st} {res}")
first = res["id"]
check(first == "fix-the-typo-in-the-brief", f"unexpected ask id {first}")
saved = json.loads((repo / "plans" / first / "ask.json").read_text())
check(saved["text"] == "Fix the typo in the brief title" and saved["options"]["builder"] == "antigravity" and saved["reading"]["risk"] == "low" and saved["asked_at"] > 0, f"ask.json is wrong: {saved}")
check(not (repo / "plans" / first / "plan.md").exists(), "the app wrote a plan.md")
check(not (repo / ".reins" / "locks").exists(), "the app locked a plan")

st, res = call("POST", "/api/ask", {"text": "Fix the typo in the brief title"})
check(st == 200 and res["id"] == first + "-2", f"a second ask with the same words got {res.get('id')}")
st, res = call("POST", "/api/ask", {"text": "../../etc/passwd"})
check(st == 200 and res["id"] == "etc-passwd", f"a path-like ask got id {res.get('id')}")

st, jobs = call("GET", "/api/jobs")
board = {j["id"]: j for j in jobs["jobs"]}
check(board[first]["status"] == "inbox" and board[first]["note"] == "waiting for its plan", f"the ask's board job is wrong: {board.get(first)}")
call("POST", "/api/jobs/promote", {})
st, jobs = call("GET", "/api/jobs")
check({j["id"]: j for j in jobs["jobs"]}[first]["status"] == "inbox", "promote moved an ask that has no plan")
st, res = call("POST", f"/api/jobs/{first}/transition", {"status": "ready"})
check(st == 409, f"an ask with no plan was made ready ({st})")

st, asks = call("GET", "/api/asks")
ids = [a["id"] for a in asks["asks"]]
check(first in ids and "old-plan" not in ids, f"/api/asks listed {ids}")
(repo / "plans" / first / "plan.md").write_text("# Plan\n")
st, asks = call("GET", "/api/asks")
check(first not in [a["id"] for a in asks["asks"]], "an ask with a plan is still listed as waiting")
st, res = call("POST", f"/api/jobs/{first}/transition", {"status": "ready"})
check(st == 200, f"an ask with a plan couldn't be made ready ({st} {res})")
st, page = call("GET", f"/api/jobs/{first}/page", nonce=None)
check(st == 200, f"the job page needs no nonce, but got {st}")
legs = {l["key"]: l for l in page["legs"]}
check([l["key"] for l in page["legs"]] == ["ask", "research", "plan", "build", "check", "review", "merge", "learn"], f"job page legs are {list(legs)}")
check([l["name"] for l in page["legs"]] == ["Ask", "Research", "Plan", "Build", "Prove", "Review", "Ship", "Learn"], f"job page step names are {[l['name'] for l in page['legs']]}")
check(page["next"]["label"] == "Start the build" and page["next"]["where"] == "Build", f"a ready job's next button is {page.get('next')}")
check(page["merge"] == {"ready": False, "why": "The job is ready, not verified yet.", "undo": False}, f"a ready job's merge block is {page.get('merge')}")
for needle in ('id="jobSteps"', 'data-merge-job', 'data-undo-job', 'Add to your project', 'id="jobNext"', 'Where it is'):
    check(needle in call("GET", "/")[1], f"the job page is missing {needle}")
adv = call("GET", "/")[1]
check(adv.index('<details class="advanced"') < adv.index('id="addJobForm"') < adv.index('id="promoteBtn"'), "Add Job and Promote Inbox are not inside Advanced")
check(legs["ask"]["excerpt"] == "Fix the typo in the brief title", f"the ask leg shows {legs['ask']['excerpt']!r}")
check(legs["build"]["state"] == "now", f"a ready job's build leg is {legs['build']['state']!r}")
st, res = call("GET", "/api/jobs/..%2Fetc/page", nonce=None)
check(st == 400, f"a bad job id got {st}")
st, res = call("GET", "/api/jobs/no-such-job/page", nonce=None)
check(st == 404, f"an unknown job got {st}")
st, res = call("POST", f"/api/jobs/{first}/page", {})
check(st == 404, f"POST to the job page got {st}")

(repo / "plans" / "etc-passwd").mkdir(exist_ok=True)
(repo / "reviews").mkdir(exist_ok=True)
outside = repo.parent / "outside.md"
outside.write_text("OUTSIDE-SECRET")
(repo / "reviews" / "etc-passwd.md").symlink_to(outside)
st, page = call("GET", "/api/jobs/etc-passwd/page", nonce=None)
check(st == 200 and "OUTSIDE-SECRET" not in json.dumps(page), "the job page followed a symlink out of the repo")
legs = {l["key"]: l for l in page["legs"]}
check(legs["plan"]["state"] == "now" and "Captain" in legs["plan"]["excerpt"], f"a waiting ask's plan leg is {legs['plan']}")

skill = repo / ".agents" / "skills" / "captain"
skill.mkdir(parents=True, exist_ok=True)
(skill / "SKILL.md").write_text("---\nname: captain\ndescription: Leads a <b>job</b>.\n---\n")
(repo / "memory").mkdir(exist_ok=True)
(repo / "memory" / "lessons.md").write_text("# Lessons\n\n- 2026-12-10, demo: test first.\n")
(repo / "checks").mkdir(exist_ok=True)
(repo / "checks" / "folders.sh").write_text("#!/usr/bin/env bash\n# Every folder exists.\n")
(repo / "checks" / "last.log").write_text("== folders (exit 1)\nmissing research/\n")
(repo / "AGENTS.md").write_text("## Tripwires\n\nThey block:\n\n- sudo\n")
st, shop = call("GET", "/api/workshop", nonce=None)
check(st == 200, f"/api/workshop got {st}")
check(shop["playbook"][0]["description"] == "Leads a <b>job</b>.", f"playbook is {shop['playbook']}")
check(shop["lessons"][0]["job"] == "demo", f"lessons are {shop['lessons']}")
check(shop["checks"][0]["result"] == "fail" and shop["checks"][0]["detail"] == "missing research/", f"checks are {shop['checks']}")
check(shop["rules"][0]["items"] == ["sudo"], f"rules are {shop['rules']}")
PY

rg -q 'plans/<id>/ask.json' "$root/.agents/skills/captain/SKILL.md" || fail "the captain skill doesn't say how to pick up an ask"
exit 0
