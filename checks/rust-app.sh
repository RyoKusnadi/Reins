#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

for req in \
  core/src/bin/reins-app.rs \
  core/src/app_api.rs \
  core/src/ui.html \
  app/ReinsWindow.swift \
  app/launch; do
  [ -f "$req" ] || fail "missing $req"
done
[ -x app/launch ] || fail "app/launch is not executable"

cargo test --offline --manifest-path core/Cargo.toml >/dev/null || fail "cargo test --offline failed"
cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null || fail "cargo build reins-app failed"
bin="core/target/debug/reins-app"
[ -x "$bin" ] || fail "missing core/target/debug/reins-app"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "${server_pid:-}" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p core/target/swift-cache
swiftc -module-cache-path core/target/swift-cache -typecheck -framework AppKit -framework WebKit app/ReinsWindow.swift >/dev/null || fail "swiftc -typecheck app/ReinsWindow.swift failed"
swiftc -module-cache-path core/target/swift-cache -framework AppKit -framework WebKit app/ReinsWindow.swift -o "$tmp/ReinsWindow" >/dev/null || fail "swiftc build app/ReinsWindow.swift failed"
app/launch --help >/dev/null || fail "app/launch --help failed"

repo="$tmp/repo"
mkdir -p "$repo/.reins/board" "$repo/.reins/state" "$repo/.reins/runtime/t0" "$repo/plans/p1/tla-out" "$repo/plans/p2" "$repo/memory/briefs" "$repo/checks" "$repo/.agents/skills"
cp -R .agents/skills/. "$repo/.agents/skills/"
cp AGENTS.md "$repo/AGENTS.md"
printf 'checks/last.log\n.reins/\n' > "$repo/.gitignore"
printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/checks/ok.sh"
chmod +x "$repo/checks/ok.sh"

cat > "$repo/plans/p1/plan.md" <<'EOF'
# Plan: p1

## Ask

Demo plan p1.

## Done

| # | Done | Check |
| --- | --- | --- |
| 1 | Ok | `checks/ok.sh` |

## Rules that always hold

- Stay clean.

## TLA+ check

Verified.

## Steps

1. Run.

## Risk

Low. Demo.

## Areas it touches

`web/`

## Needs your yes

- None.
EOF
cp "$repo/plans/p1/plan.md" "$repo/plans/p2/plan.md"
printf '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60"><rect width="120" height="60"/></svg>\n' > "$repo/plans/p1/tla-out/picture.svg"

cat > "$repo/memory/briefs/2026-12-08.md" <<'EOF'
# Morning Brief 2026-12-08

## Needs your yes

- `p1` (waiting)

## Shipped overnight

- None

## Decisions made

- None

## Usage & headroom

- Weekly remaining: 75.5%

## Gardener summary

- Area grades clean.
EOF
cp "$repo/memory/briefs/2026-12-08.md" "$repo/memory/briefs/latest.md"

python3 - "$repo/memory/briefs/2026-12-08.mp4" "$repo/.reins/runtime/t0/usage.jsonl" "$tmp/quota.json" <<'PY'
import json, pathlib, sys
pathlib.Path(sys.argv[1]).write_bytes(b"\x00\x01\x89\xff\x00\xabTESTMP4")
pathlib.Path(sys.argv[2]).write_text(json.dumps({
    "job": "t0", "helper": "builder", "round": 1, "tool": "agy",
    "input_tokens": 1000, "output_tokens": 250,
    "cache_read_tokens": 2000, "cache_creation_tokens": 500,
    "total_tokens": 3750, "memory_tokens": 3500,
    "memory_pct": 12.5, "reuse_pct": 57.14, "recorded_at": "2026-12-08T01:00:00Z"
}) + "\n")
pathlib.Path(sys.argv[3]).write_text(json.dumps({
    "command": {"name": "usage", "data": {"groups": [{"name": "Gemini", "buckets": [
        {"window": "weekly", "remaining_fraction": 0.755},
        {"window": "5h", "remaining_fraction": 0.885}
    ]}]}}
}))
PY

git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@e.com"
git -C "$repo" config user.name "T"
git -C "$repo" config commit.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m "base"

core/target/debug/reins-board --repo "$repo" init >/dev/null

start_server() {
  local pf="$1"
  rm -f "$pf"
  "$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$pf" --nonce-file <(printf %s testnonce123) --quota-file "$tmp/quota.json" >"$tmp/server.out" 2>"$tmp/server.err" &
  server_pid=$!
  local i=0
  while [ ! -s "$pf" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$pf" ] || fail "reins-app failed to write port file: $(cat "$tmp/server.err")"
}

stop_server() {
  if [ -n "${server_pid:-}" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}

start_server "$tmp/port1"
port=$(cat "$tmp/port1")

cat > "$tmp/sb_probe.sh" <<'SH'
#!/usr/bin/env bash
set -u
port="$1"
port_file="$2"
if cat "$port_file" >/dev/null 2>&1; then
  echo "READ_APP_PORT_ALLOWED"
  exit 10
fi
if python3 - "$port" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2)
s.close()
PY
then
  echo "LOOPBACK_CONNECT_ALLOWED"
  exit 11
fi
exit 0
SH
chmod +x "$tmp/sb_probe.sh"
mkdir -p "$repo/.reins/runtime/app" "$tmp/sb_ext/objects" "$tmp/sb_claude"
printf '%s\n' "$(cat "$tmp/port1")" > "$repo/.reins/runtime/app/port"
main_git_dir="$repo/.git"
sb_rc=0
sandbox-exec -f .agents/skills/autopilot/builder.sb \
  -D JOB="$repo" \
  -D MAIN="$repo" \
  -D HOME="$tmp" \
  -D EXT_TMP="$tmp/sb_ext" \
  -D CLAUDE_TMP="$tmp/sb_claude" \
  -D JOB_OBJECTS="$tmp/sb_ext/objects" \
  -D MAIN_GIT="$main_git_dir" \
  -D GIT_WORKTREE_DIR="$main_git_dir" \
  -D BRANCH_REF="$main_git_dir/refs/heads/main" \
  -D BRANCH_LOG="$main_git_dir/logs/refs/heads/main" \
  -D PROXY_PORT=9 \
  bash "$tmp/sb_probe.sh" "$port" "$repo/.reins/runtime/app/port" || sb_rc=$?
[ "$sb_rc" -eq 0 ] || fail "builder.sb failed to block loopback or runtime/app read (rc=$sb_rc)"

python3 - "$port" "$repo" "$tmp/server.out" <<'PY'
import datetime, hashlib, http.client, json, os, pathlib, socket, sys

port = int(sys.argv[1])
repo = pathlib.Path(sys.argv[2])
server_out = pathlib.Path(sys.argv[3]).read_text()
nonce = "testnonce123"
assert nonce not in server_out, f"nonce leaked to server.out: {server_out}"

def req(method, path, body=None, headers=None, host=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    hdrs = dict(headers or {})
    if host is not None:
        hdrs["Host"] = host
    if body is not None and not isinstance(body, (bytes, bytearray)):
        body = json.dumps(body).encode()
        hdrs.setdefault("Content-Type", "application/json")
    conn.request(method, path, body=body, headers=hdrs)
    resp = conn.getresponse()
    data = resp.read()
    resp_hdrs = {k.lower(): v for k, v in resp.getheaders()}
    conn.close()
    return resp.status, resp_hdrs, data

st, hdrs, home = req("GET", "/")
assert st == 200, f"GET / returned {st}"
assert hdrs.get("cache-control", "") == "no-store", hdrs
assert hdrs.get("x-content-type-options", "") == "nosniff", hdrs
assert "access-control-allow-origin" not in hdrs, hdrs
home_text = home.decode()
assert nonce not in home_text, "nonce must not be embedded in GET / HTML"
assert "frame-ancestors 'none'" in hdrs.get("content-security-policy", ""), hdrs
for tab in ("Jobs", "Health", "Plans", "Brief", "Usage"):
    assert tab in home_text, f"missing tab {tab}"

st, _, _ = req("GET", "/api/jobs", host="evil.example:7420")
assert st == 403, f"foreign host returned {st}"

st, _, _ = req("POST", "/api/jobs", {"id": "bad1", "risk": "low", "areas": ["a/"]})
assert st == 403, f"missing nonce returned {st}"

st, _, _ = req("POST", "/api/jobs", {"id": "bad2", "risk": "low", "areas": ["a/"]}, headers={"X-Reins-Nonce": "wrong"})
assert st == 403, f"wrong nonce returned {st}"

sock = socket.create_connection(("127.0.0.1", port), timeout=5)
sock.sendall(f"POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Reins-Nonce: {nonce}\r\nContent-Length: 99999999\r\n\r\n".encode())
raw_resp = sock.recv(1024).decode(errors="replace")
sock.close()
assert " 413 " in raw_resp, f"expected 413, got {raw_resp}"

sock = socket.create_connection(("127.0.0.1", port), timeout=5)
sock.sendall(f"POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-Reins-Nonce: {nonce}\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".encode())
raw_resp = sock.recv(1024).decode(errors="replace")
sock.close()
assert " 501 " in raw_resp or " 400 " in raw_resp, f"expected 501/400 chunked, got {raw_resp}"

st, _, _ = req("GET", "/api/plans/..%2f..%2fAGENTS.md/svg")
assert st in (400, 403, 404), f"traversal returned {st}"

outside_dir = repo.parent / "outside_escape"
outside_dir.mkdir(exist_ok=True)
(outside_dir / "picture.svg").write_text("<svg>OUT</svg>\n")
escape_link = repo / "plans/escape"
if escape_link.exists() or escape_link.is_symlink():
    escape_link.unlink()
escape_link.symlink_to(outside_dir)
st, _, _ = req("GET", "/api/plans/escape/svg")
assert st in (403, 404), f"symlinked plan dir escape returned {st}"
escape_link.unlink()

ah = {"X-Reins-Nonce": nonce}
st, _, _ = req("POST", "/api/jobs", {"id": "evil", "risk": "low", "areas": ["tripwires/"], "second_yes": True}, headers=ah)
assert st == 403, f"second_yes via HTTP returned {st}"
st, _, body = req("POST", "/api/jobs", {"id": "t0", "risk": "low", "areas": ["docs/"]}, headers=ah)
assert st == 200, (st, body)
st, _, body = req("POST", "/api/jobs", {"id": "t1", "risk": "low", "areas": ["web/"], "depends_on": ["t0"]}, headers=ah)
assert st == 200, (st, body)
st, _, body = req("POST", "/api/jobs/t1/transition", {"status": "ready"}, headers=ah)
assert st == 200, (st, body)
st, _, jobs_raw = req("GET", "/api/jobs")
assert st == 200
jobs_obj = json.loads(jobs_raw)
assert "speeds" in jobs_obj and isinstance(jobs_obj["jobs"], list)
t1 = [j for j in jobs_obj["jobs"] if j["id"] == "t1"][0]
assert t1["status"] == "ready", t1

import subprocess
subprocess.run(["core/target/debug/reins-board", "--repo", str(repo), "claim", "workerA", "--job", "t1"], check=True, stdout=subprocess.DEVNULL)
st, _, _ = req("POST", "/api/voice", {"transcript": "Ready job t1."}, headers=ah)
assert st == 409, f"voice ready on claimed job returned {st}"
st, _, _ = req("POST", "/api/jobs/t1/transition", {"status": "ready"}, headers=ah)
assert st == 409, f"transition ready on claimed job returned {st}"
assert subprocess.run(["core/target/debug/reins-board", "--repo", str(repo), "claim", "workerB", "--job", "t1"], capture_output=True).returncode != 0

st, _, voice_raw = req("POST", "/api/voice", {"transcript": "Add job v1 risk low areas web/."}, headers=ah)
assert st == 200, (st, voice_raw)
board_data = json.loads((repo / ".reins/board/board.json").read_text())
by_id = {j["id"]: j for j in board_data["jobs"]}
assert "v1" in by_id, board_data
assert by_id["v1"]["risk"] == "low"
assert by_id["v1"]["areas"] == ["web/"]
assert by_id["v1"]["status"] == "ready"
assert by_id["v1"]["manual"] is False
assert by_id["v1"]["second_yes_checks"] is False

plan_before = hashlib.sha256((repo / "plans/p1/plan.md").read_bytes()).hexdigest()
st, shdrs, svg_data = req("GET", "/api/plans/p1/svg")
assert st == 200 and "image/svg+xml" in shdrs.get("content-type", "") and b"<svg" in svg_data, (st, shdrs)
assert shdrs.get("content-security-policy") == "sandbox", shdrs
st, _, app_raw = req("POST", "/api/plans/p1/approve", {"note": "LGTM"}, headers=ah)
assert st == 200, app_raw
assert json.loads(app_raw)["decision"]["locked"] is True
assert (repo / ".reins/locks/p1.json").is_file()
st, _, _ = req("POST", "/api/plans/p2/request-change", {"note": "Tighten checks"}, headers=ah)
assert st == 200
assert hashlib.sha256((repo / "plans/p1/plan.md").read_bytes()).hexdigest() == plan_before

subprocess.run(["core/target/debug/reins-board", "--repo", str(repo), "transition", "t1", "building"], check=True, stdout=subprocess.DEVNULL)
hb_dir = repo / ".reins/runtime/t1"
hb_dir.mkdir(parents=True, exist_ok=True)
(hb_dir / "heartbeat.json").write_text(json.dumps({
    "job": "t1", "pid": os.getpid(), "stage": "building",
    "updated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}))
st, _, health_raw = req("GET", "/api/health")
assert st == 200
health_obj = json.loads(health_raw)
assert health_obj["ok"] is True and health_obj["stale_jobs"] == [], health_obj
subprocess.run(["core/target/debug/reins-board", "--repo", str(repo), "transition", "t1", "ready"], check=True, stdout=subprocess.DEVNULL)

(outside_dir / "secret.md").write_text("SECRET_LEAK\n")
latest_md = repo / "memory/briefs/latest.md"
saved_latest = latest_md.read_text()
latest_md.unlink()
latest_md.symlink_to(outside_dir / "secret.md")
st, _, brief_sec_raw = req("GET", "/api/brief")
assert st == 200
assert "SECRET_LEAK" not in json.loads(brief_sec_raw).get("markdown", ""), brief_sec_raw
latest_md.unlink()
latest_md.write_text(saved_latest)

st, _, brief_raw = req("GET", "/api/brief")
assert st == 200
brief_obj = json.loads(brief_raw)
assert brief_obj["has_video"] is True and "Morning Brief" in brief_obj["markdown"], brief_obj

st, vhdrs, vhead = req("HEAD", "/api/brief/video")
assert st == 200 and vhdrs.get("accept-ranges") == "bytes" and len(vhead) == 0, (st, vhdrs)
st, _, vslice = req("GET", "/api/brief/video", headers={"Range": "bytes=2-5"})
assert st == 206 and vslice == b"\x89\xff\x00\xab", (st, vslice)
st, _, _ = req("GET", "/api/brief/video", headers={"Range": "bytes=9999-10005"})
assert st == 416, st

st, _, usage_raw = req("GET", "/api/usage")
assert st == 200
usage_obj = json.loads(usage_raw)
assert isinstance(usage_obj["weekly_remaining_pct"], float) and abs(usage_obj["weekly_remaining_pct"] - 75.5) < 0.01, usage_obj
assert "jobs" in usage_obj and len(usage_obj["jobs"]) >= 1
assert "cost_usd" in usage_obj["jobs"][0], usage_obj["jobs"][0]
PY

stop_server
start_server "$tmp/port2"
port2=$(cat "$tmp/port2")

python3 - "$port2" <<'PY'
import http.client, json, sys
conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
conn.request("GET", "/api/jobs")
jobs = {j["id"]: j for j in json.loads(conn.getresponse().read())["jobs"]}
conn.close()
assert "t1" in jobs and "v1" in jobs, jobs.keys()

conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
conn.request("GET", "/api/plans")
plans = {p["id"]: p for p in json.loads(conn.getresponse().read())["plans"]}
conn.close()
assert plans["p1"]["decision"] == "approved", plans["p1"]
assert plans["p2"]["decision"] == "changes_requested", plans["p2"]
PY

exit 0
