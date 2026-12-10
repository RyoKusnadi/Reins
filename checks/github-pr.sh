#!/usr/bin/env bash
# Proves github-pr pushes and opens one draft PR per job, only when GitHub is on, waits for a listed human approver on the merged commit, and is wired into run-job.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
. "$root/checks/helpers/limit-fixture.sh"

tool="$root/.agents/skills/hands/github-pr"
main="$tmp/main"
mkdir -p "$main/.reins/state" && git -C "$main" init -q -b main
git -C "$main" -c user.email=t@e.com -c user.name=T commit -q --allow-empty -m base
git -C "$main" branch job/demo
git init -q --bare "$tmp/remote.git"
git -C "$main" remote add origin "$tmp/remote.git"
head=$(git -C "$main" rev-parse job/demo)
printf '{"job":"demo","status":"active"}\n' > "$main/.reins/state/demo.json"

cat > "$tmp/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_GH_LOG"
[ -e "$FAKE_GH_FAIL" ] && { echo "boom" >&2; exit 1; }
case "$1 $2" in
  "pr create") echo "https://github.com/example/repo/pull/7" ;;
  "pr view") cat "$FAKE_GH_VIEW" ;;
esac
SH
chmod +x "$tmp/gh"
export FAKE_GH_LOG="$tmp/gh.log" FAKE_GH_VIEW="$tmp/view.json" FAKE_GH_FAIL="$tmp/gh.fail"
: > "$FAKE_GH_LOG"
settings() { printf '{"hands": {"github": {"on": %s, "command": ["%s"], "asker": "Asker1"}}}\n' "$1" "$tmp/gh" > "$2/.reins/settings.json"; }
run() { python3 -B "$tool" --repo "$main" "$@" > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }
state() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$main/.reins/state/demo.json" "$1"; }

settings false "$main"
run open --job demo; run ready --job demo; run approve --job demo --commit "$head"
run approved --job demo --risk low --commit "$head"
[ ! -s "$FAKE_GH_LOG" ] || fail "gh ran while GitHub was off: $(cat "$FAKE_GH_LOG")"
[ -z "$(state pr_number)" ] || fail "a PR number was kept while GitHub was off"
git -C "$tmp/remote.git" rev-parse -q --verify refs/heads/job/demo >/dev/null && fail "a branch was pushed while GitHub was off"

settings true "$main"
run open --job demo
[ "$(cat "$tmp/code")" = 0 ] && [ "$(state pr_number)" = 7 ] || fail "open didn't keep the PR number: $(cat "$tmp/out")"
[ "$(state asker)" = Asker1 ] || fail "the asker wasn't taken from settings"
grep -q "^pr create --draft --head job/demo" "$FAKE_GH_LOG" || fail "open didn't make a draft PR: $(cat "$FAKE_GH_LOG")"
[ "$(git -C "$tmp/remote.git" rev-parse refs/heads/job/demo)" = "$head" ] || fail "open didn't push the job branch"
git -C "$tmp/remote.git" rev-parse -q --verify refs/heads/main >/dev/null && fail "open pushed main"
run open --job demo
[ "$(grep -c '^pr create' "$FAKE_GH_LOG")" = 1 ] || fail "a second open made a second PR"

run ready --job demo
grep -q '^pr ready' "$FAKE_GH_LOG" && fail "ready fired before the job was checked"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["status"]="verified"; json.dump(d,open(p,"w"))' "$main/.reins/state/demo.json"
run ready --job demo
grep -q '^pr ready 7' "$FAKE_GH_LOG" || fail "ready didn't mark #7: $(cat "$tmp/out")"

view() { printf '{"headRefOid": "%s", "reviews": %s}\n' "$1" "$2" > "$FAKE_GH_VIEW"; }
view "$head" '[]'
run approve --job demo --commit "$head"
grep -q '^pr review 7 --approve' "$FAKE_GH_LOG" || fail "approve didn't run gh pr review --approve"
view "other" '[]'
: > "$FAKE_GH_LOG"
run approve --job demo --commit "$head"
[ "$(cat "$tmp/code")" != 0 ] && ! grep -q '^pr review' "$FAKE_GH_LOG" || fail "approve ran for a head that isn't the checked commit"

printf '{"bot": "reins-bot", "high": ["carol"], "low": ["bob", "reins-bot", "asker1"]}\n' > "$main/.reins/approvers.json"
rv() { printf '[{"author":{"login":"%s"},"state":"%s"%s}]' "$1" "${2:-APPROVED}" "${3-,\"commit\":{\"oid\":\"$head\"}}"; }
gate() { run approved --job demo --risk "$1" --commit "$head"; cat "$tmp/code"; }
view "$head" '[]';                                  [ "$(gate low)" = 3 ] || fail "merge didn't wait with no reviews"
view "$head" "$(rv reins-bot)";                     [ "$(gate low)" = 3 ] || fail "the bot's approval counted"
view "$head" "$(rv Asker1)";                        [ "$(gate low)" = 3 ] || fail "the asker's approval counted"
view "$head" "$(rv mallory)";                       [ "$(gate low)" = 3 ] || fail "an unlisted login's approval counted"
view "$head" "$(rv bob APPROVED ,\"commit\":{\"oid\":\"old\"})"; [ "$(gate low)" = 3 ] || fail "an approval of an older push counted"
view "$head" "$(rv bob APPROVED '')";               [ "$(gate low)" = 3 ] || fail "an approval with no commit counted"
view "behind" "$(rv bob APPROVED ,\"commit\":{\"oid\":\"behind\"})"; [ "$(gate low)" = 3 ] || fail "a head behind the local commit let the merge go"
printf '{"reviews": %s}\n' "$(rv bob)" > "$FAKE_GH_VIEW"; [ "$(gate low)" = 3 ] || fail "a view with no head let the merge go"
view "$head" '[{"author":{"login":"bob"},"state":"APPROVED","commit":{"oid":"'"$head"'"}},{"author":{"login":"bob"},"state":"CHANGES_REQUESTED","commit":{"oid":"'"$head"'"}}]'
[ "$(gate low)" = 3 ] || fail "an approval counted after changes were requested"
echo 'not json' > "$FAKE_GH_VIEW";                   [ "$(gate low)" = 3 ] || fail "junk JSON let the merge go"
view "$head" "$(rv bob)"; : > "$FAKE_GH_FAIL";      [ "$(gate low)" = 3 ] || fail "a failing gh let the merge go"
rm "$FAKE_GH_FAIL"
view "$head" "$(rv bob)";                           [ "$(gate low)" = 0 ] || fail "a listed human's approval didn't release the merge: $(cat "$tmp/out")"
[ "$(gate high)" = 3 ] || fail "bob approved a high risk job he isn't listed for"
[ "$(gate medium)" = 0 ] || fail "a risk with no list waited"
mv "$main/.reins/approvers.json" "$tmp/approvers.json"
[ "$(gate low)" = 3 ] || fail "a missing approvers.json let the merge go"
mv "$tmp/approvers.json" "$main/.reins/approvers.json"

python3 -B "$tool" ruleset > "$tmp/rules.json" || fail "ruleset failed"
python3 - "$tmp/rules.json" <<'PY' || fail "the ruleset lacks approval of the latest push or allows a bypass"
import json, sys
r = json.load(open(sys.argv[1]))
pr = [x for x in r["rules"] if x["type"] == "pull_request"][0]["parameters"]
assert r["bypass_actors"] == [] and pr["require_last_push_approval"] and pr["required_approving_review_count"] >= 1
PY

d="$tmp/wired"; setup_repo "$d" demo
git init -q --bare "$tmp/wired-remote.git"
git -C "$d" remote add origin "$tmp/wired-remote.git"
mkdir -p "$d/.reins"
printf '{"hands": {"github": {"on": true, "command": ["%s"], "asker": "Asker1"}}}\n' "$tmp/gh" > "$d/.reins/settings.json"
: > "$FAKE_GH_LOG"
FAKE_MODE=happy run_auto "$d" demo > "$tmp/out" 2>&1
grep -q "^pr create --draft --head job/demo" "$FAKE_GH_LOG" || fail "run-job didn't open a PR: $(tail -n 3 "$tmp/out")"
grep -q '^pr ready 7' "$FAKE_GH_LOG" || fail "run-job didn't mark the PR ready once checked: $(tail -n 3 "$tmp/out")"
[ "$(git -C "$tmp/wired-remote.git" rev-parse refs/heads/job/demo)" = "$(git -C "$d/.reins/jobs/demo" rev-parse HEAD)" ] || fail "the pushed branch isn't the job's head"
echo "github-pr ok"
