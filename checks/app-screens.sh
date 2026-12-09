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
for needle in ('<small>Work</small>', '<small>Workshop</small>', '<small>System</small>', 'id="askInput"',
               'id="askRead"', 'id="askOpts"', 'id="askRecipe"', 'Humans Only',
               'Asks waiting for a plan', 'Needs your yes', 'All plans',
               'data-tab="jobs"', 'data-tab="health"', 'data-tab="brief"', 'data-tab="usage"', 'Talk'):
    check(needle in page, f"the page is missing {needle}")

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
PY

rg -q 'plans/<id>/ask.json' "$root/.agents/skills/captain/SKILL.md" || fail "the captain skill doesn't say how to pick up an ask"
exit 0
