#!/usr/bin/env bash
# Proves GET /api/recipe is read-only, reads the ask, resolves the pickers, lists the recipe steps with role, tool, model and effort, and rejects bad input.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$root/core/target/debug/reins-app"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
pid=""
cleanup() {
  [ -n "$pid" ] && { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; }
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name Tester
printf 'x\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" -c commit.gpgsign=false commit -q -m base

( env -u REINS_HOME -u REINS_MODEL_STANDARD_AGY -u REINS_MODEL_TOP_AGY -u REINS_MODEL_STANDARD_CLAUDE -u REINS_MODEL_TOP_CLAUDE \
    HOME="$tmp/home" "$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s recipenonce) >"$tmp/out" 2>"$tmp/err" ) &
pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/err")"
before=$(git -C "$repo" status --porcelain | wc -l | tr -d ' ')

python3 - "$(cat "$tmp/port")" <<'PY' || exit 1
import http.client, json, sys, urllib.parse

port = int(sys.argv[1])

def get(**params):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    conn.request("GET", "/api/recipe?" + urllib.parse.urlencode(params))
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def check(cond, why):
    if not cond:
        sys.exit(why)

def ai(steps):
    return [s for s in steps if s.get("role")]

st, r = get(ask="Fix the typo in the title")
check(st == 200 and r.get("ok") is True, f"typo ask returned {st}: {r}")
check(r["reading"]["tiny"] is True and r["resolved"]["tiny"] is True, "a typo ask should read as tiny")
check(r["options"] == {"size": "auto", "when": "now", "formal": "auto", "builder": "claude-code", "effort": "auto", "kind": "code"}, f"defaults wrong: {r['options']}")
names = [s["name"] for s in r["recipe"]]
check("Researcher" not in names and "Captain" not in names, f"tiny skips research and plan: {names}")
roles = [s["role"] for s in ai(r["recipe"])]
check(roles == ["builder", "reviewer"], f"tiny AI roles wrong: {roles}")

st, r = get(ask="Add a retry to the merge queue so a job is never merged twice", builder="claude-code")
check(st == 200, f"retry ask returned {st}")
check(r["reading"]["formal_word"] and r["resolved"]["formal"] is True, "a retry ask should need the formal check")
steps = ai(r["recipe"])
check([s["role"] for s in steps] == ["researcher", "captain", "builder", "reviewer"], f"roles: {[s['role'] for s in steps]}")
for s in steps:
    for key in ("tool", "model", "effort"):
        check(s.get(key), f"step {s['role']} lacks {key}")
by = {s["role"]: s for s in steps}
check(by["builder"]["tool"] == "claude" and by["builder"]["model"].lower().startswith("sonnet"), f"claude builder: {by['builder']}")
check(by["reviewer"]["tool"] == "agy", "the reviewer must be the other tool")
check(by["builder"]["model_top"].lower().startswith("opus"), "top model for claude is Opus")
check(by["builder"]["effort"] == "medium" and by["reviewer"]["effort"] == "low", f"medium dial: builder {by['builder']['effort']}, reviewer {by['reviewer']['effort']}")

st, r = get(ask="Add a retry to the merge queue", builder="antigravity", effort="large", size="full", formal="skip", when="tonight")
check(st == 200, f"options ask returned {st}: {r}")
check(r["options"]["builder"] == "antigravity" and r["options"]["when"] == "tonight", "options not echoed")
by = {s["role"]: s for s in ai(r["recipe"])}
check(by["builder"]["tool"] == "agy" and by["reviewer"]["tool"] == "claude", "antigravity builds, Claude reviews")
check(by["builder"]["model"] == "Gemini 4 Neon" and by["builder"]["model_top"] == "Gemini 4 Hydrogen", f"agy models: {by['builder']}")
check(by["builder"]["effort"] == "high" and by["reviewer"]["effort"] == "medium", "large dial: builder high, reviewer medium")
check(r["resolved"]["formal"] is False, "formal=skip must skip the formal check")
check(r["recipe"][0]["name"] == "Night Run", "tonight starts with the Night Run step")

st, r = get(ask="Change the database schema and delete old rows")
check(st == 200 and r["reading"]["risk"] == "high" and r["reading"]["asks"], f"always-ask not read: {r.get('reading')}")
check("Database Change" in r["reading"]["asks"], "database label missing")

for bad in ({}, {"ask": "   "}, {"ask": "x", "size": "huge"}, {"ask": "x", "when": "later"}, {"ask": "x", "formal": "maybe"},
            {"ask": "x", "builder": "codex"}, {"ask": "x", "effort": "max"}, {"ask": "a\nb"}, {"ask": "y" * 501}):
    st, r = get(**bad)
    check(st == 400, f"bad params {str(bad)[:40]} should be 400, got {st}")

conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
conn.request("POST", "/api/recipe", body="{}", headers={"X-Reins-Nonce": "recipenonce", "Origin": f"http://127.0.0.1:{port}"})
resp = conn.getresponse(); resp.read()
check(resp.status == 404, f"POST /api/recipe should not exist, got {resp.status}")
PY
status=$?
[ $status -eq 0 ] || exit $status

after=$(git -C "$repo" status --porcelain | wc -l | tr -d ' ')
[ "$before" = "$after" ] || fail "GET /api/recipe changed the repo"
[ ! -e "$repo/plans" ] && [ ! -e "$repo/.reins" ] || fail "GET /api/recipe wrote into the repo"
echo "recipe route ok"
