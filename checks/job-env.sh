#!/usr/bin/env bash
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

gate=.agents/skills/gates/job-env
[ -x "$gate" ] || fail "missing $gate"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

main="$tmp/main"
mkdir -p "$main/app"
cat > "$main/.gitignore" <<'EOF'
.reins/
EOF
cat > "$main/app/server.py" <<'EOF'
import http.server
import os
import sys

port = int(os.environ["PORT"])

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        print(f"GET {self.path}", flush=True)
        body = b"<html><body><h1>Reins Job Env</h1></body></html>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, fmt, *args):
        print(fmt % args, flush=True)

http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
EOF
git -C "$main" init -q -b main
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false add -A
git -C "$main" -c user.name=demo -c user.email=demo@example.com -c commit.gpgsign=false commit -qm base

job_a="$main/.reins/jobs/job-a"
job_b="$main/.reins/jobs/job-b"
git -C "$main" worktree add -q -b job/job-a "$job_a"
git -C "$main" worktree add -q -b job/job-b "$job_b"

p1=$(REINS_MAIN="$main" "$gate" port job-a) || fail "job-env port failed for job-a"
p2=$(REINS_MAIN="$main" "$gate" port job-b) || fail "job-env port failed for job-b"
[ "$p1" != "$p2" ] || fail "job-env assigned colliding ports ($p1)"

REINS_MAIN="$main" "$gate" start job-a --cwd "$job_a" --cmd "python3 app/server.py" >/dev/null 2>&1 || fail "job-env start failed"
trap 'REINS_MAIN="$main" "$gate" stop job-a >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

status_out=$(REINS_MAIN="$main" "$gate" status job-a 2>&1) || fail "job-env status failed: $status_out"
printf '%s\n' "$status_out" | grep -q 'running' || fail "job-env status not running: $status_out"

port_a=$(printf '%s\n' "$status_out" | sed -n 's/.*port=\([0-9]*\).*/\1/p')
[ -n "$port_a" ] || fail "missing port in status: $status_out"

body=$(curl -fsS "http://127.0.0.1:$port_a/") || fail "could not reach isolated app on port $port_a"
printf '%s\n' "$body" | grep -q 'Reins Job Env' || fail "unexpected app response: $body"

sleep 0.2
[ -s "$main/.reins/runtime/job-a/app.log" ] || fail "missing app.log"
grep -q 'GET /' "$main/.reins/runtime/job-a/app.log" || fail "app.log did not capture request log"

shot=$(REINS_MAIN="$main" "$gate" screenshot job-a 2>&1) || fail "job-env screenshot failed: $shot"
[ -s "$shot" ] || fail "screenshot file missing: $shot"
python3 - "$shot" <<'PY' || fail "screenshot is not a valid PNG"
import sys
data = open(sys.argv[1], "rb").read(8)
assert data.startswith(b"\x89PNG\r\n\x1a\n")
PY

[ -z "$(git -C "$job_a" status --porcelain)" ] || fail "job-env dirtied job_a git status"

REINS_MAIN="$main" "$gate" stop job-a >/dev/null 2>&1 || fail "job-env stop failed"
REINS_MAIN="$main" "$gate" status job-a >/dev/null 2>&1 && fail "job-a still running after stop"
exit 0
