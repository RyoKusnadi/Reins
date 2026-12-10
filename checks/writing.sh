#!/usr/bin/env bash
# Proves writing/check passes a good document and fails each kind of bad one, using a loopback web server.
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }
check=.agents/skills/writing/check
[ -x "$check" ] || fail "missing writing/check"
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
server=""
trap '[ -n "$server" ] && kill "$server" 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/web" "$tmp/proj"
echo ok > "$tmp/web/up.html"
python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$tmp/web" > "$tmp/server.log" 2>&1 &
server=$!
disown
for _ in $(seq 50); do port=$(sed -n 's/.*port \([0-9]*\).*/\1/p' "$tmp/server.log" | head -1); [ -n "$port" ] && break; sleep 0.1; done
[ -n "${port:-}" ] || fail "loopback server did not start"
export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
base=http://127.0.0.1:$port
printf 'one\ntwo\n' > "$tmp/proj/code.txt"

doc() { printf '%s\n' "$2" > "$tmp/proj/$1.md"; }
run() { "$check" "$tmp/proj/$1.md" --root "$tmp/proj" --allow-local > "$tmp/out" 2>&1; }

doc good "# Good

See [the code](code.txt), \`code.txt:2\` and [the web]($base/up.html).

\`\`\`sh
test -f code.txt && echo hi > made.txt
\`\`\`

\`\`\`sh not run
exit 9
\`\`\`"
run good || fail "the good document failed: $(tail -1 "$tmp/out")"
grep -q "not run" "$tmp/out" || fail "the skipped block was not listed"
[ ! -e "$tmp/proj/made.txt" ] || fail "a shell block changed the real project"

"$check" "$tmp/proj/good.md" --root "$tmp/proj" > "$tmp/out" 2>&1 && fail "a loopback link passed without --allow-local"
grep -q "private" "$tmp/out" || fail "loopback link refused for the wrong reason: $(tail -1 "$tmp/out")"

doc locallink "See [gone](missing.md)."
doc fileline "See \`code.txt:9\`."
doc weblink "See [gone]($base/missing.html)."
doc todo "Write more. TODO later."
doc long "$(printf 'word %.0s' $(seq 31))."
doc shell "$(printf '\n```sh\nexit 4\n```')"
for bad in locallink:"local link" fileline:"has no line" weblink:"answered 404" todo:"placeholder" long:"31 words" shell:"shell block failed"; do
  name=${bad%%:*}; want=${bad#*:}
  run "$name" && fail "the $name document passed"
  grep -q "$want" "$tmp/out" || fail "the $name document failed for the wrong reason: $(tail -1 "$tmp/out")"
done
python3 - "$check" "$(dirname "$check")/../research-report/verify" <<'PY' || fail "a non-public address was not refused"
import importlib.machinery, importlib.util, sys
for path in sys.argv[1:]:
    loader = importlib.machinery.SourceFileLoader("tool", path)
    spec = importlib.util.spec_from_loader("tool", loader)
    tool = importlib.util.module_from_spec(spec)
    loader.exec_module(tool)
    for url in ["http://100.64.0.1/", "http://0.0.0.0/", "http://[::1]/", "http://[fe80::1]/", "http://[fc00::1]/", "http://169.254.169.254/", "http://2130706433/"]:
        assert tool.private_host(url), f"{path} let {url} through"
PY
echo "writing ok"
