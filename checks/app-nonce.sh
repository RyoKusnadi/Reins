#!/usr/bin/env bash
# Proves the app's nonce is never on the server's command line, and lives in a 0600 file instead.
set -u
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
launch_pid=""
cleanup() {
  if [ -n "$launch_pid" ]; then kill "$launch_pid" 2>/dev/null || true; wait "$launch_pid" 2>/dev/null || true; fi
  pkill -f "reins-app --repo $tmp/repo" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/repo"
git -C "$tmp/repo" init -q -b main
printf 'x\n' > "$tmp/repo/README.md"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" -c user.email=t@example.com -c user.name=T -c commit.gpgsign=false commit -q -m base

app/launch --web-only --repo "$tmp/repo" --port 0 >"$tmp/launch.out" 2>"$tmp/launch.err" &
launch_pid=$!
i=0
while ! rg -q REINS_APP_URL "$tmp/launch.out" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.2; i=$((i + 1)); done
rg -q REINS_APP_URL "$tmp/launch.out" || fail "the launcher did not start: $(tail -n 1 "$tmp/launch.err")"
nonce=$(cat "$tmp/repo/.reins/runtime/app/nonce")
[ -n "$nonce" ] || fail "the nonce file is empty"
rg -q -F "$nonce" "$tmp/launch.out" "$tmp/repo/.reins/runtime/app/server.out" "$tmp/repo/.reins/runtime/app/server.err" && fail "the nonce was printed"
rg -q 'REINS_APP_NONCE=' "$tmp/launch.out" && fail "--web-only prints a nonce line"
rg -q 'runtime/app/nonce' "$tmp/launch.out" || fail "--web-only does not say where the nonce file is"
bin=core/target/debug/reins-app
"$bin" --repo "$tmp/repo" --port 0 --nonce abc >"$tmp/flag.out" 2>&1 && fail "--nonce was accepted"
rg -q "unknown option '--nonce'" "$tmp/flag.out" || fail "--nonce was refused with the wrong message: $(tail -n 1 "$tmp/flag.out")"

argv=$(/bin/ps -axww -o command= | rg -F "reins-app --repo $tmp/repo " || true)
[ -n "$argv" ] || fail "could not find the running server in ps"
case "$argv" in *"$nonce"*) fail "the nonce is on the server's command line" ;; esac
case "$argv" in *--nonce\ *) fail "the server was started with a --nonce flag" ;; esac

nonce_file="$tmp/repo/.reins/runtime/app/nonce"
[ -f "$nonce_file" ] || fail "the nonce file is missing"
mode=$(stat -f %Lp "$nonce_file" 2>/dev/null || stat -c %a "$nonce_file")
[ "$mode" = "600" ] || fail "the nonce file mode is $mode, not 600"

url=$(sed -n 's/^REINS_APP_URL=//p' "$tmp/launch.out")
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"text":"x"}' "$url/api/ask")
[ "$code" = "403" ] || fail "an ask without the nonce got $code, not 403"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H "X-Reins-Nonce: $nonce" -d '{"text":""}' "$url/api/ask")
[ "$code" != "403" ] || fail "the nonce from the file was refused"
echo "nonce check passes"
