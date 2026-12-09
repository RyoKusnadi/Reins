#!/usr/bin/env bash
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
autopilot="$root/.agents/skills/autopilot"
fail() { echo "$1"; exit 1; }

for file in web-gate sandbox; do
  [ -x "$autopilot/$file" ] || fail "missing executable $autopilot/$file"
done
[ -f "$autopilot/sites.txt" ] || fail "missing $autopilot/sites.txt"
grep -qx 'api.anthropic.com' "$autopilot/sites.txt" || fail "sites.txt doesn't let the Builder reach its model"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
gate_pid=""
trap '[ -n "$server_pid" ] && kill $server_pid 2>/dev/null; [ -n "$gate_pid" ] && kill $gate_pid 2>/dev/null; rm -rf "$tmp"' EXIT

mkdir -p "$tmp/site"
printf 'hello from the allowed site\n' > "$tmp/site/index.html"
server_port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server "$server_port" --bind 127.0.0.1 --directory "$tmp/site" > /dev/null 2>&1 &
server_pid=$!
disown "$server_pid"
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$server_port/" && break; sleep 0.1; done

printf 'localhost\n*.allowed.test\n' > "$tmp/sites"
"$autopilot/web-gate" --sites "$tmp/sites" --log "$tmp/gate.log" --port-file "$tmp/gate.port" --job walls &
gate_pid=$!
for _ in $(seq 50); do [ -s "$tmp/gate.port" ] && break; sleep 0.1; done
[ -s "$tmp/gate.port" ] || fail "web-gate didn't start"
gate="http://127.0.0.1:$(cat "$tmp/gate.port")"

code=$(curl -s -x "$gate" -o /dev/null -w '%{http_code}' http://evil.example/)
[ "$code" = 403 ] || fail "web-gate let an off-list site through (HTTP $code)"
curl -s -x "$gate" -o /dev/null https://evil.example/ && fail "web-gate tunnelled to an off-list site"
code=$(curl -s -x "$gate" -o /dev/null -w '%{http_code}' "http://localhost:$server_port/")
[ "$code" = 403 ] || fail "web-gate let a listed host that resolves to localhost through (HTTP $code)"
code=$(curl -s -x "$gate" -o /dev/null -w '%{http_code}' http://a.allowed.test:8080/)
[ "$code" = 403 ] || fail "web-gate allowed an unusual port (HTTP $code)"
kill $gate_pid; wait $gate_pid 2>/dev/null; gate_pid=""

python3 - "$tmp/gate.log" <<'PY' || exit 1
import json, sys
entries = [json.loads(line) for line in open(sys.argv[1])]
blocked = {(e["method"], e["host"]) for e in entries if e["decision"] == "blocked"}
for want in [("GET", "evil.example"), ("CONNECT", "evil.example"), ("GET", "localhost"), ("GET", "a.allowed.test")]:
    if want not in blocked:
        sys.exit(f"web-gate didn't log the blocked visit {want}")
if not all(e.get("job") == "walls" and e.get("time") for e in entries):
    sys.exit("web-gate log lines miss the job or the time")
PY

plan_repo="$tmp/plans-repo"
mkdir -p "$plan_repo/plans/sitejob" "$plan_repo/checks" "$plan_repo/.reins/locks" "$plan_repo/.agents/skills"
cp -R "$root/.agents/skills/gates" "$root/.agents/skills/captain" "$plan_repo/.agents/skills/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$plan_repo/checks/ok.sh"
git -C "$plan_repo" init -q -b main
plan_file="$plan_repo/plans/sitejob/plan.md"
check_plan="$plan_repo/.agents/skills/captain/check-plan"
lock_job="$plan_repo/.agents/skills/gates/lock-job"
write_plan() {
  printf '# Plan: sitejob\n\n## Ask\n\nFetch a page.\n\n## Done\n\n| Done when | How it is checked |\n| --- | --- |\n| it works | `checks/ok.sh` |\n\n## Rules that always hold\n\n- none\n\n## TLA+ check\n\nNot needed.\n\n## Steps\n\n1. Do it.\n\n## Sites\n\n%s\n\n## Risk\n\nLow.\n\n## Areas it touches\n\n- docs\n\n## Needs your yes\n\n- nothing\n' "$1" > "$plan_file"
}
write_plan "$(printf -- '- docs.example.com\n- *.pkg.example.org')"
"$check_plan" "$plan_file" > /dev/null || fail "check-plan refused good ## Sites: $("$check_plan" "$plan_file" | tail -n 1)"
REINS_HANDS_ON=1 REINS_MAIN="$plan_repo" "$lock_job" --repo "$plan_repo" --job sitejob "$plan_file" > /dev/null || fail "lock-job failed on a plan with ## Sites"
python3 -c 'import json, sys; lock = json.load(open(sys.argv[1])); sys.exit(0 if lock.get("sites") == ["docs.example.com", "*.pkg.example.org"] and lock.get("sites_hash") else 1)' "$plan_repo/.reins/locks/sitejob.json" || fail "lock-job didn't store the plan's sites"
REINS_MAIN="$plan_repo" "$lock_job" --repo "$plan_repo" --job sitejob --verify "$plan_file" > /dev/null || fail "lock-job verify failed on an unchanged plan"
write_plan "$(printf -- '- docs.example.com\n- *.pkg.example.org\n- evil.example')"
out=$(REINS_MAIN="$plan_repo" "$lock_job" --repo "$plan_repo" --job sitejob --verify "$plan_file" 2>&1) && fail "lock-job missed a site added after the lock"
printf '%s\n' "$out" | grep -q "## Sites changed" || fail "lock-job gave the wrong reason for a site added after the lock: $out"
for bad in 'https://docs.example.com/page' 'docs example com' '*' 'localhost:8080'; do
  write_plan "- $bad"
  "$check_plan" "$plan_file" > /dev/null && fail "check-plan accepted '$bad' under ## Sites"
done
grep -q 'REINS_WEB_SITES' "$root/.agents/skills/autopilot/run-job" || fail "run-job doesn't pass the locked sites to the sandbox"
grep -q 'Web visits blocked' "$root/.agents/skills/autopilot/run-job" || fail "run-job's report doesn't list blocked visits"

main_repo="$tmp/repo"
mkdir -p "$main_repo/.agents/skills" "$main_repo/.reins/locks" "$main_repo/.reins/state"
cp -R "$autopilot" "$main_repo/.agents/skills/autopilot"
printf '.reins/\n' > "$main_repo/.gitignore"
printf '# Workshop\n' > "$main_repo/AGENTS.md"
git -C "$main_repo" init -q -b main
git -C "$main_repo" -c user.email=t@example.com -c user.name=T -c commit.gpgsign=false add -A
git -C "$main_repo" -c user.email=t@example.com -c user.name=T -c commit.gpgsign=false commit -q -m init
job_dir="$main_repo/.reins/jobs/demo"
git -C "$main_repo" worktree add -q "$job_dir" -b job/demo

printf 'localhost\n' > "$tmp/job-sites"
REINS_WEB_SITES="$tmp/job-sites" REINS_WEB_LOG="$tmp/job-web.log" REINS_WEB_TEST_LOOPBACK=1 \
  "$main_repo/.agents/skills/autopilot/sandbox" demo "$job_dir" "$main_repo" job/demo bash -c '
curl --noproxy "*" -s -m 5 -o /dev/null "http://127.0.0.1:'"$server_port"'/" && exit 10
[ "$(curl -s -m 5 "http://localhost:'"$server_port"'/")" = "hello from the allowed site" ] || exit 11
[ "$(curl -s -m 5 -o /dev/null -w "%{http_code}" http://evil.example/)" = 403 ] || exit 12
[ "$CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" = 1 ] || exit 13
exit 0
' > "$tmp/sandbox.out" 2>&1
case $? in
  0) ;;
  10) fail "a Builder reached the network without the web gate" ;;
  11) fail "a Builder couldn't reach a listed site through the web gate" ;;
  12) fail "a Builder reached an off-list site" ;;
  13) fail "the sandbox didn't turn off Claude Code's background traffic" ;;
  *) fail "the walled sandbox run failed: $(tail -n 1 "$tmp/sandbox.out")" ;;
esac
grep -q '"host": "evil.example".*"decision": "blocked"' "$tmp/job-web.log" || fail "the Builder's blocked visit wasn't logged"
grep -q '"host": "localhost".*"decision": "allowed"' "$tmp/job-web.log" || fail "the Builder's allowed visit wasn't logged"
pgrep -f "$tmp/job-web.log" > /dev/null && fail "the web gate outlived the sandbox run"
exit 0
