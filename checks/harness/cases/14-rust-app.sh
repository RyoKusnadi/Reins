#!/usr/bin/env bash
set -eu
root=${REINS_HARNESS_ROOT:-$(pwd -P)}
[ -f "$root/core/Cargo.toml" ] || { echo "missing core/Cargo.toml"; exit 1; }
[ -f "$root/core/src/bin/reins-app.rs" ] || { echo "missing core/src/bin/reins-app.rs"; exit 1; }
[ -f "$root/app/ReinsWindow.swift" ] || { echo "missing app/ReinsWindow.swift"; exit 1; }
[ -x "$root/app/launch" ] || { echo "missing executable app/launch"; exit 1; }

cargo build --offline --manifest-path "$root/core/Cargo.toml" --bin reins-app >/dev/null 2>&1 || { echo "cargo build reins-app failed"; exit 1; }
bin="$root/core/target/debug/reins-app"
board_bin="$root/core/target/debug/reins-board"
[ -x "$bin" ] || { echo "missing reins-app binary"; exit 1; }
[ -x "$board_bin" ] || { echo "missing reins-board binary"; exit 1; }
tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
mkdir -p "$root/core/target/swift-cache"
swiftc -module-cache-path "$root/core/target/swift-cache" -typecheck -framework AppKit -framework WebKit "$root/app/ReinsWindow.swift" >/dev/null 2>&1 || { echo "swiftc typecheck failed"; exit 1; }
server_pid=""
cleanup() {
  if [ -n "${server_pid:-}" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo/.reins/board" "$repo/.reins/state" "$repo/.reins/runtime/j1" "$repo/plans/j1/tla-out" "$repo/memory/briefs" "$repo/checks" "$repo/.agents/skills"
cp -R "$root/.agents/skills/." "$repo/.agents/skills/"
cp "$root/AGENTS.md" "$repo/AGENTS.md"
printf 'checks/last.log\n.reins/\n' > "$repo/.gitignore"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/ok.sh"
chmod +x "$repo/checks/ok.sh"
printf '# Plan: j1\n## Ask\nA.\n## Done\n| # | Done | Check |\n|---|----|---|\n|1|Ok|`checks/ok.sh`|\n## Rules that always hold\n- R.\n## TLA+ check\nNo.\n## Steps\n1. S.\n## Risk\nLow. D.\n## Areas it touches\n`web/`\n## Needs your yes\n- Zero.\n' > "$repo/plans/j1/plan.md"
printf '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40"><circle cx="20" cy="20" r="10"/></svg>\n' > "$repo/plans/j1/tla-out/picture.svg"
printf '# Brief 2026-12-08\n\n## Needs your yes\n\n- `j1`\n' > "$repo/memory/briefs/latest.md"
python3 - "$repo/memory/briefs/2026-12-08.mp4" "$tmp/quota.json" <<'PY'
import json, pathlib, sys
pathlib.Path(sys.argv[1]).write_bytes(b"\x00\xffMP4CASE14")
pathlib.Path(sys.argv[2]).write_text(json.dumps({"command": {"data": {"groups": [{"buckets": [{"window": "weekly", "remaining_fraction": 0.625}, {"window": "5h", "remaining_fraction": 0.75}]}]}}}) + "\n")
PY
git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@e.com"
git -C "$repo" config user.name "T"
git -C "$repo" config commit.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m "base"
"$board_bin" --repo "$repo" init >/dev/null

"$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s hnonce14) --quota-file "$tmp/quota.json" >/dev/null 2>"$tmp/err" &
server_pid=$!
i=0
while [ ! -s "$tmp/port" ] && [ "$i" -lt 50 ]; do
  sleep 0.1
  i=$((i + 1))
done
[ -s "$tmp/port" ] || { echo "reins-app failed to start"; exit 1; }
port=$(cat "$tmp/port")

python3 - "$port" "$repo" <<'PY'
import http.client, json, pathlib, sys
port = int(sys.argv[1])
repo = pathlib.Path(sys.argv[2])

def req(method, path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    h = dict(headers or {})
    if body is not None:
        body = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    c.request(method, path, body=body, headers=h)
    r = c.getresponse()
    d = r.read()
    c.close()
    return r.status, d

st, home_html = req("GET", "/")
assert st == 200 and "hnonce14" not in home_html.decode(), "nonce leaked in GET /"
st, _ = req("POST", "/api/voice", {"transcript": "Add job voice1 risk low areas web/"})
assert st == 403, st
ah = {"X-Reins-Nonce": "hnonce14"}
st, _ = req("POST", "/api/voice", {"transcript": "Add job voice1 risk low areas web/"}, headers=ah)
assert st == 200, st
st, _ = req("POST", "/api/plans/j1/approve", {}, headers=ah)
assert st == 200, st
assert (repo / ".reins/locks/j1.json").is_file(), "plan approval did not write lock"
st, rdata = req("GET", "/api/brief/video", headers={"Range": "bytes=1-4"})
assert st == 206 and rdata == b"\xffMP4", (st, rdata)
st, udata = req("GET", "/api/usage")
assert st == 200 and abs(json.loads(udata)["weekly_remaining_pct"] - 62.5) < 0.01, udata
board = json.loads((repo / ".reins/board/board.json").read_text())
assert any(j["id"] == "voice1" and j["status"] == "ready" for j in board["jobs"]), board
PY

kill "$server_pid" 2>/dev/null || true
wait "$server_pid" 2>/dev/null || true
server_pid=""
exit 0
