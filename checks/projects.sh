#!/usr/bin/env bash
# Proves the night goes to the project with the fewest tokens this week, one ledger counts them, and projects stay walled apart.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
. "$root/checks/helpers/limit-fixture.sh"
server_pid=""
stop_server() { [ -n "$server_pid" ] && { kill "$server_pid"; wait "$server_pid"; } 2>/dev/null; server_pid=""; }
trap 'stop_server; rm -rf "$tmp"' EXIT

cargo build --offline --manifest-path core/Cargo.toml --bin reins-board --bin reins-app >/dev/null 2>&1 || fail "cargo build failed"
board=$root/core/target/debug/reins-board
projects="$root/.agents/skills/places/projects"
home="$tmp/reins-home"

make_project() {
  setup_repo "$1" demo
  "$board" --repo "$1" init >/dev/null && "$board" --repo "$1" add demo >/dev/null && "$board" --repo "$1" promote >/dev/null \
    || fail "board fixture failed for $1"
}
a="$tmp/alpha"
b="$tmp/beta"
make_project "$a"
make_project "$b"

"$projects" --home "$home" add alpha "$a" >/dev/null || fail "projects add failed"
"$projects" --home "$home" add beta "$b" >/dev/null || fail "projects add failed"
"$projects" --home "$home" add alpha2 "$a" >/dev/null 2>&1 && fail "the same folder was listed twice"
"$projects" --home "$home" add "../x" "$b" >/dev/null 2>&1 && fail "a bad project name was taken"
[ "$(stat -f %Lp "$home/projects.json")" = 600 ] || fail "projects.json isn't private"

now=$(date +%s)
printf '{"project":"alpha","tokens":5000,"at":%s,"kind":"wave"}\n{"project":"beta","tokens":900000,"at":%s,"kind":"wave"}\n' \
  "$now" "$((now - 8 * 86400))" > "$home/ledger.jsonl"

printf '{"command":{"name":"usage","data":{"groups":[{"name":"Models","buckets":[{"window":"weekly","remaining_fraction":0.80},{"window":"5h","remaining_fraction":0.90}]}]}}}\n' > "$tmp/quota.json"
tdir="$tmp/fake"
mkdir -p "$tdir"
PATH="$fakebin:$PATH" HOME="$fake_home" FAKE_MODE=happy \
  FAKE_BUILDER_LOG="$tdir/claude.log" FAKE_REV_LOG="$tdir/agy.log" FAKE_COUNTER="$tdir/cnt" \
  FAKE_REV_COUNTER="$tdir/rcnt" FAKE_BUILDER_ARGS="$tdir/bargs" FAKE_JOB=demo \
  "$projects" --home "$home" night-run --max-waves 1 --json -- --reins-board "$board" --max-workers 1 --tool claude \
  --quota-file "$tmp/quota.json" --no-video --date 2026-12-12 > "$tmp/out" 2>&1 || fail "projects night-run failed: $(tail -n 2 "$tmp/out")"
grep -q '"waves": \["beta"\]' "$tmp/out" || fail "the wave didn't go to the project with the fewest tokens this week: $(tail -n 1 "$tmp/out")"
grep -q '"status": "ready"' "$a/.reins/board/board.json" || fail "the other project's job moved"
grep -q '"status": "ready"' "$b/.reins/board/board.json" && fail "beta's job didn't run"
python3 - "$home/ledger.jsonl" <<'PY' || fail "the ledger didn't count beta's wave"
import json, sys
last = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert last["project"] == "beta" and last["tokens"] == 150, last
PY
"$projects" --home "$home" add "../x" "$b" --json >/dev/null 2>&1 && fail "add took an unknown flag"

"$projects" --home "$home" list --json > "$tmp/list.json" || fail "projects list failed"
python3 - "$tmp/list.json" <<'PY' || fail "projects list shows the wrong counts"
import json, sys
rows = {r["name"]: r for r in json.load(open(sys.argv[1]))["projects"]}
assert rows["alpha"]["week_tokens"] == 5000 and rows["alpha"]["jobs"] == {"ready": 1}, rows["alpha"]
assert rows["beta"]["week_tokens"] == 150 and "ready" not in rows["beta"]["jobs"], rows["beta"]
PY

REINS_HOME="$home" "$root/core/target/debug/reins-app" --repo "$a" --host 127.0.0.1 --port 0 --port-file "$tmp/port" \
  --nonce-file <(printf %s testnonce123) --quota-file "$tmp/quota.json" --projects >"$tmp/server.out" 2>&1 &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app --projects didn't start: $(tail -n 1 "$tmp/server.out")"
python3 - "$(cat "$tmp/port")" <<'PY' || fail "reins-app --projects didn't show every project"
import http.client, json, sys
conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
conn.request("GET", "/api/projects", headers={"X-Reins-Nonce": "testnonce123"})
view = json.loads(conn.getresponse().read())
assert view["enabled"] is True, view
rows = {r["name"]: r for r in view["projects"]}
assert rows["alpha"]["jobs"] == {"ready": 1} and rows["alpha"]["week_tokens"] == 5000, rows
assert rows["beta"]["week_tokens"] == 150, rows
PY
stop_server
rm -f "$tmp/port"
mkdir -p "$tmp/empty-home"
REINS_HOME="$tmp/empty-home" "$root/core/target/debug/reins-app" --repo "$a" --host 127.0.0.1 --port 0 --port-file "$tmp/port" \
  --nonce-file <(printf %s testnonce123) --quota-file "$tmp/quota.json" >"$tmp/server.out" 2>&1 &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
python3 - "$(cat "$tmp/port")" <<'PY' || fail "reins-app with no listed projects should show only the launch folder"
import http.client, json, sys
conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
conn.request("GET", "/api/projects", headers={"X-Reins-Nonce": "testnonce123"})
view = json.loads(conn.getresponse().read())
assert view["enabled"] is True and len(view["projects"]) == 1 and view["projects"][0]["launch"] is True, view
PY
stop_server

printf '[user]\n\tname = T\n\temail = t@example.invalid\n' > "$fake_home/.gitconfig"
FAKE_MODE=escape FAKE_ESCAPE="$b/escaped.txt $b/.reins/state/escaped.json" run_auto "$a" demo > "$tmp/out" 2>&1 \
  || fail "the job in alpha didn't run: $(tail -n 3 "$tmp/out")"
[ -e "$b/escaped.txt" ] && fail "a builder in alpha wrote into beta"
[ -e "$b/.reins/state/escaped.json" ] && fail "a builder in alpha wrote into beta's state"
grep -q "\"project\": \"$a\"" "$a/.reins/state/demo.json" || fail "run-job didn't record the job's project"

python3 - "$a/.reins/state/demo.json" "$b" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["project"], d["status"] = sys.argv[2], "active"
open(sys.argv[1], "w").write(json.dumps(d))
PY
run_auto "$a" demo > "$tmp/out" 2>&1 && fail "run-job ran a job whose state names another project"
grep -q "belongs to the project at $b" "$tmp/out" || fail "run-job didn't say whose job it is: $(tail -n 1 "$tmp/out")"
echo "projects ok"
