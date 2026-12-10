#!/usr/bin/env bash
# Proves release-watch flags new or growing errors after a ship, and undoes one only when allowed.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT

cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build reins-board failed"
board=$root/core/target/debug/reins-board
watch="$root/.agents/skills/after-ship/release-watch"
main="$tmp/main"
t0=1800000000

mkdir -p "$main" && git -C "$main" init -q -b main
printf '.reins/\n' > "$main/.gitignore"
echo base > "$main/app.txt"
git -C "$main" add -A && git -C "$main" -c user.name=T -c user.email=t@example.invalid commit -qm init || fail "fixture commit failed"
ship() {
  git -C "$main" checkout -q -b "job/$1" main
  echo "$1" > "$main/$1.txt"
  git -C "$main" add -A && git -C "$main" -c user.name=T -c user.email=t@example.invalid commit -qm "$1"
  git -C "$main" checkout -q main
  GIT_COMMITTER_DATE="@$2 +0000" git -C "$main" -c user.name=T -c user.email=t@example.invalid merge -q --no-ff -m "merge $1" "job/$1"
  "$board" --repo "$main" add "$1" >/dev/null || fail "board add $1"
  python3 - "$main/.reins/board/board.json" "$1" "$(git -C "$main" rev-parse HEAD)" "$3" <<'PY'
import json, sys
path, job, sha, status = sys.argv[1:]
data = json.load(open(path))
for j in data["jobs"]:
    if j["id"] == job:
        j["status"], j["merge_commit"] = status, sha
json.dump(data, open(path, "w"), indent=2)
PY
}
events() {
  python3 - "$tmp/errors.json" "$t0" "$@" <<'PY'
import json, sys
path, t0, *spec = sys.argv[1:]
out = []
for item in spec:
    offset, count, text = item.split(":", 2)
    for i in range(int(count)):
        out.append({"time": int(t0) + int(offset) + i, "title": text.replace("N", str(i * 7))})
json.dump(out, open(path, "w"))
PY
}
settings() { printf '%s\n' "$1" > "$main/.reins/settings.json"; }
run() { "$watch" --repo "$main" --now $((t0 + 1800)) --errors-file "$tmp/errors.json" "$@" > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }
code() { cat "$tmp/code"; }
fresh() { rm -rf "$main/.reins/runtime/release-watch"; }

"$board" --repo "$main" init >/dev/null || fail "board init failed"
events "-1800:3:timeout after N ms" "300:3:timeout after N ms"
run
[ "$(code)" = 0 ] && grep -q "nothing shipped" "$tmp/out" || fail "an empty board wasn't a quiet pass: $(cat "$tmp/out")"

ship one "$t0" done
run
[ "$(code)" = 0 ] && grep -q "one PASS" "$tmp/out" || fail "steady errors didn't pass: $(cat "$tmp/out")"

events "-1800:3:timeout after N ms" "300:3:timeout after N ms" "600:6:TypeError: x is undefined at line N"
run
[ "$(code)" = 1 ] && grep -q "one FAIL: a new error, 6 times: typeerror: x is undefined at line #" "$tmp/out" || fail "a new error wasn't flagged: $(cat "$tmp/out")"
grep -q "needs your yes: reins-board undo one" "$tmp/out" || fail "auto-undo off didn't ask: $(cat "$tmp/out")"
run
grep -q "cooling down" "$tmp/out" || fail "the cool-down didn't hold: $(cat "$tmp/out")"
[ "$(git -C "$main" log -1 --format=%s)" = "merge one" ] || fail "release-watch changed main with auto-undo off"

fresh
settings '{"release_watch": {"new_signatures": false, "growth": 10}}'
run
[ "$(code)" = 0 ] || fail "new signatures stayed on after turning them off: $(cat "$tmp/out")"
events "-1800:2:db slow" "60:30:db slow"
run
[ "$(code)" = 1 ] && grep -q "errors grew" "$tmp/out" || fail "growth wasn't flagged: $(cat "$tmp/out")"

fresh
events "-1800:1:ok" "600:6:boom N"
settings '{"release_watch": {"auto_undo": true}}'
run
grep -q "needs your yes: no plan lock" "$tmp/out" || fail "auto-undo ran without a plan lock: $(cat "$tmp/out")"
mkdir -p "$main/.reins/locks"
printf '{"job": "one", "allowed_always_ask": ["database"]}\n' > "$main/.reins/locks/one.json"
fresh
run
grep -q "needs your yes: the plan allowed a database change" "$tmp/out" || fail "auto-undo ran on a database job: $(cat "$tmp/out")"

printf '{"job": "one", "allowed_always_ask": []}\n' > "$main/.reins/locks/one.json"
ship two $((t0 + 600)) done
fresh
run --job one
grep -q "shipped close by" "$tmp/out" || fail "auto-undo picked a job when two shipped together: $(cat "$tmp/out")"
python3 - "$main/.reins/board/board.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
for j in data["jobs"]:
    if j["id"] == "two":
        j["status"] = "parked"
json.dump(data, open(sys.argv[1], "w"), indent=2)
PY

printf '{"job": "one", "allowed_always_ask": []}\n' > "$main/.reins/locks/one.json"
python3 - "$tmp/one-user.json" "$t0" <<'PY'
import json, sys
json.dump([{"time": int(sys.argv[2]) + 600 + i, "title": "boom", "user": {"id": "u1"}} for i in range(9)], open(sys.argv[1], "w"))
PY
fresh
"$watch" --repo "$main" --now $((t0 + 1800)) --errors-file "$tmp/one-user.json" > "$tmp/out" 2>&1
grep -q "needs your yes: the errors came from only 1 of the 3" "$tmp/out" || fail "one user's errors could undo a ship: $(cat "$tmp/out")"

fresh
run
grep -q "one FAIL.*watching: undo if it still fails" "$tmp/out" || fail "auto-undo didn't wait to see the errors last: $(cat "$tmp/out")"
[ -e "$main/one.txt" ] || fail "auto-undo undid at the first sign of errors"
"$watch" --repo "$main" --now $((t0 + 2760)) --errors-file "$tmp/errors.json" > "$tmp/out" 2>&1
grep -q "one FAIL.*undone and parked" "$tmp/out" || fail "auto-undo didn't undo an allowed job: $(cat "$tmp/out")"
[ ! -e "$main/one.txt" ] || fail "the undo didn't revert the ship"
python3 -c 'import json,sys; s={j["id"]: j["status"] for j in json.load(open(sys.argv[1]))["jobs"]}; sys.exit(s["one"] != "parked")' "$main/.reins/board/board.json" || fail "the undone job wasn't parked"
run
[ "$(code)" = 0 ] && grep -q "nothing shipped" "$tmp/out" || fail "a parked job was watched again: $(cat "$tmp/out")"

ship three "$t0" done
fresh
printf 'not json' > "$tmp/errors.json"
run
[ "$(code)" = 2 ] && grep -q "isn't JSON" "$tmp/out" || fail "a bad error list wasn't refused: $(cat "$tmp/out")"
settings '{"release_watch": {"errors_command": ["/bin/sh", "-c", "exit 3"]}}'
"$watch" --repo "$main" --now $((t0 + 1800)) > "$tmp/out" 2>&1
[ $? = 2 ] && grep -q "errors_command failed (3)" "$tmp/out" || fail "a failing errors_command wasn't reported: $(cat "$tmp/out")"
settings '{"release_watch": {"errors_command": ["/bin/echo", "[{\"time\": 1800000700, \"message\": \"steady\"}]"]}}'
"$watch" --repo "$main" --now $((t0 + 1800)) > "$tmp/out" 2>&1
[ $? = 0 ] && grep -q "three PASS" "$tmp/out" || fail "errors_command output wasn't read: $(cat "$tmp/out")"

settings '{"release_watch": {"every_minutes": 15}}'
"$watch" --repo "$main" --render-plist > "$tmp/plist" || fail "render-plist failed"
plutil -lint "$tmp/plist" >/dev/null || fail "the timer file isn't a valid plist"
grep -q "<integer>900</integer>" "$tmp/plist" || fail "the timer didn't use every_minutes"
exit 0
