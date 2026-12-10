#!/usr/bin/env bash
# Proves a preview runs walled in on this Mac, answers only behind its token, and ends on stop, expiry or a finished job.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
main="$tmp/main"
side=$((900000 + $$))
cleanup() { [ -d "$main" ] && "$root/.agents/skills/after-ship/preview" --repo "$main" stop --job demo >/dev/null 2>&1; [ -n "${out_pid:-}" ] && kill "$out_pid" 2>/dev/null; pkill -f "^/bin/sleep $side$"; rm -rf "$tmp"; }
trap cleanup EXIT

cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build reins-board failed"
board=$root/core/target/debug/reins-board
preview="$root/.agents/skills/after-ship/preview"
mkdir -p "$tmp/fakehome" && echo "private notes" > "$tmp/fakehome/notes.txt"
export HOME="$tmp/fakehome"

mkdir -p "$main" && git -C "$main" init -q -b main
printf '.reins/\n' > "$main/.gitignore"
cat > "$main/serve.py" <<'PY'
import json, os, socket, subprocess, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port = int(sys.argv[1])

def tried(fn):
    try:
        fn()
        return "reached"
    except OSError:
        return "blocked"

def go_out():
    socket.create_connection(("127.0.0.1", int(os.environ["OUT_PORT"])), timeout=1).close()

def read_main():
    open(os.environ["MAIN_BOARD"]).read()

def listen_wide():
    global wide
    wide = socket.socket(); wide.bind(("0.0.0.0", 0)); wide.listen()

if os.environ.get("WIDE") == "start":
    listen_wide()
if os.environ.get("WIDE") == "later":
    import threading
    threading.Timer(1.5, listen_wide).start()

def read_home():
    open(os.environ["HOME_FILE"]).read()

def run_osascript():
    if subprocess.run(["/usr/bin/osascript", "-e", "return 1"], capture_output=True).returncode != 0:
        raise OSError("osascript refused")

subprocess.Popen(["/bin/sleep", os.environ["SIDE_SLEEP"]], start_new_session=True)

def write_data():
    open(os.path.join(os.environ["REINS_PREVIEW_DATA"], "app.db"), "w").write("x")

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def do_GET(self):
        info = {"path": self.path, "cookie": self.headers.get("Cookie", ""), "real_key": os.environ.get("PREVIEW_REAL_KEY", ""),
                "home": os.environ.get("HOME", ""), "fake": os.environ.get("FAKE_KEY", ""), "out": tried(go_out),
                "main": tried(read_main), "data": tried(write_data), "homefile": tried(read_home), "osa": tried(run_osascript)}
        body = json.dumps(info).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
git -C "$main" add -A && git -C "$main" -c user.name=T -c user.email=t@example.invalid commit -qm init || fail "fixture commit failed"
git -C "$main" worktree add -q "$main/.reins/jobs/demo" -b job/demo 2>/dev/null || fail "fixture job copy failed"
"$board" --repo "$main" init >/dev/null && "$board" --repo "$main" add demo >/dev/null || fail "board fixture failed"

python3 -c 'import socket,sys; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])' > "$tmp/outport"
out_port=$(cat "$tmp/outport")
python3 -c 'import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen()
while True:
    c,_=s.accept(); open(sys.argv[2],"a").write("hit\n"); c.close()' "$out_port" "$tmp/out-hits" &
out_pid=$!
disown "$out_pid"

settings() {
  python3 - "$main/.reins/settings.json" "$out_port" "$main/.reins/board/board.json" "$1" "$2" "${3:-no}" "$side" <<'PY'
import json, sys
path, out_port, board, fake, hours, wide = sys.argv[1:7]
json.dump({"preview": {"command": ["/usr/bin/python3", "serve.py", "{port}"], "hours": float(hours), "wait_seconds": 15,
                       "env": {"OUT_PORT": out_port, "MAIN_BOARD": board, "FAKE_KEY": fake, "WIDE": wide, "SIDE_SLEEP": sys.argv[7], "HOME_FILE": board.rsplit("/main/", 1)[0] + "/fakehome/notes.txt"}}}, open(path, "w"))
PY
}

"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 && fail "a preview started with no command set"
grep -q 'set "preview"' "$tmp/out" || fail "the missing command wasn't explained"
settings "sk-live1234567890abcdef" 1
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 && fail "a preview took a real-looking key"
grep -q "fake ones only" "$tmp/out" || fail "the real-looking key wasn't named"

settings "fake-key" 1
PREVIEW_REAL_KEY=real "$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 || fail "the preview didn't start: $(tail -n 2 "$tmp/out")"
url=$(sed -n 's/^preview: demo runs at \(http[^ ]*\)$/\1/p' "$tmp/out")
case "$url" in http://127.0.0.1:*/*/) ;; *) fail "the preview link isn't on this Mac: $url" ;; esac
grep -q "needs your yes: .*tailscale serve" "$tmp/out" || fail "the phone link wasn't left for a yes"
base=${url%/*/}
[ "$(stat -f %Lp "$main/.reins/runtime/preview/demo.json")" = 600 ] || fail "the preview record isn't private"

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
wait_code() { local want=$1 n=0; shift; while [ $n -lt 40 ]; do [ "$(code "$@")" = "$want" ] && return 0; sleep 0.25; n=$((n + 1)); done; return 1; }
[ "$(code "$base/")" = 404 ] || fail "the preview answered without the token"
[ "$(code "$base/wrongtokenwrongtokenwrong/")" = 404 ] || fail "the preview answered a wrong token"
[ "$(code -c "$tmp/jar" "$url")" = 303 ] || fail "the token link didn't open the preview"
curl -s -b "$tmp/jar" "$base/info" > "$tmp/info" || fail "the preview didn't answer with the cookie"
python3 - "$tmp/info" "$main" <<'PY' || fail "the preview isn't walled in: $(cat "$tmp/info")"
import json, sys
i = json.load(open(sys.argv[1]))
assert i["path"] == "/info", i
assert i["real_key"] == "" and i["fake"] == "fake-key", "keys"
assert i["home"].startswith(sys.argv[2] + "/.reins/runtime/preview/demo-data"), "home"
assert i["out"] == "blocked", "network out"
assert i["main"] == "blocked", "main copy"
assert i["data"] == "reached", "throwaway data folder"
assert i["homefile"] == "blocked", "a file in the home folder"
assert i["osa"] == "blocked", "osascript"
assert "reins_preview" not in i["cookie"], "the token reached the app"
PY
[ -s "$tmp/out-hits" ] && fail "the preview reached a port outside"
grep -q "reins_preview_${base##*:}" "$tmp/jar" || fail "the cookie isn't named for its port"
[ "$(code -b "$tmp/jar" -H 'Transfer-Encoding: chunked' --data-binary x "$base/info")" = 411 ] || fail "a chunked body wasn't refused"
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 && grep -q "already running" "$tmp/out" || fail "a second start didn't reuse the running preview"

pgrep -f "^/bin/sleep $side$" >/dev/null || fail "the app's side process never started"
cp "$main/.reins/runtime/preview/demo.json" "$tmp/record.json"
"$preview" --repo "$main" stop --job demo > /dev/null || fail "stop failed"
[ "$(code -b "$tmp/jar" "$base/info")" = 000 ] || fail "the preview still answers after stop"
[ -e "$main/.reins/runtime/preview/demo-data" ] && fail "stop left the throwaway data"
pgrep -f "^/bin/sleep $side$" >/dev/null && fail "stop left a process the app started in its own session"
ps -axo command= | grep -q "[s]erve.py $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["app_port"])' "$tmp/record.json")\$" && fail "stop left the app running"

settings "fake-key" 1 start
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 && fail "a preview listening beyond this Mac started"
grep -q "listened beyond this Mac" "$tmp/out" || fail "the wide listener wasn't named: $(tail -n 1 "$tmp/out")"
[ -e "$main/.reins/runtime/preview/demo.json" ] && fail "a refused preview left a record"

settings "fake-key" 1 later
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 || fail "the later-wide preview didn't start: $(tail -n 2 "$tmp/out")"
url=$(sed -n 's/^preview: demo runs at \(http[^ ]*\)$/\1/p' "$tmp/out")
wait_code 000 -b "$tmp/jar" "${url%/*/}/info" || fail "the gate didn't end a preview that listened beyond this Mac later"
grep -q "listened beyond this Mac" "$main/.reins/runtime/preview/demo.log" || fail "the gate didn't log why it stopped"
"$preview" --repo "$main" sweep > "$tmp/out" 2>&1 && grep -q "demo (not running)" "$tmp/out" || fail "sweep didn't clear the stopped preview"

settings "fake-key" 0.0008
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 || fail "the short preview didn't start: $(tail -n 2 "$tmp/out")"
url=$(sed -n 's/^preview: demo runs at \(http[^ ]*\)$/\1/p' "$tmp/out")
wait_code 410 "$url" || fail "the preview still answers after the link expired"
"$preview" --repo "$main" sweep > "$tmp/out" 2>&1 || fail "sweep failed"
grep -q "demo (expired)" "$tmp/out" || fail "sweep didn't stop the expired preview: $(cat "$tmp/out")"
[ -e "$main/.reins/runtime/preview/demo.json" ] && fail "sweep left the expired record"

settings "fake-key" 1
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 || fail "the preview didn't start after it expired"
app_pid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["app_pid"])' "$main/.reins/runtime/preview/demo.json")
url=$(sed -n 's/^preview: demo runs at \(http[^ ]*\)$/\1/p' "$tmp/out")
kill -9 -- "-$app_pid"
wait_code 000 "$url" || fail "the gate kept running after the app ended"
"$preview" --repo "$main" sweep > "$tmp/out" 2>&1 && grep -q "demo (not running)" "$tmp/out" || fail "sweep didn't clear a preview whose app ended"
pkill -f "^/bin/sleep $side$"

"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 || fail "the preview didn't start again"
python3 - "$main/.reins/board/board.json" <<'PY'
import json, sys
b = json.load(open(sys.argv[1]))
for j in b["jobs"]:
    j["status"] = "parked"
json.dump(b, open(sys.argv[1], "w"))
PY
"$preview" --repo "$main" sweep > "$tmp/out" 2>&1 && grep -q "demo (parked)" "$tmp/out" || fail "sweep didn't stop a parked job's preview"
"$preview" --repo "$main" start --job demo > "$tmp/out" 2>&1 && fail "a parked job got a preview"
echo "preview ok"
