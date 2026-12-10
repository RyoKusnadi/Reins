#!/usr/bin/env bash
# Proves github-pr opens and readies one draft PR per job, only when GitHub is on, and waits for a listed human approver.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT

tool="$root/.agents/skills/hands/github-pr"
main="$tmp/main"
mkdir -p "$main/.reins/state" && git -C "$main" init -q -b main
git -C "$main" -c user.email=t@e.com -c user.name=T commit -q --allow-empty -m base
git -C "$main" update-ref refs/remotes/origin/job/demo HEAD
printf '{"job":"demo","status":"active"}\n' > "$main/.reins/state/demo.json"

cat > "$tmp/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_GH_LOG"
case "$1 $2" in
  "pr create") echo "https://github.com/example/repo/pull/7" ;;
  "pr view") cat "$FAKE_GH_VIEW" ;;
esac
SH
chmod +x "$tmp/gh"
export FAKE_GH_LOG="$tmp/gh.log" FAKE_GH_VIEW="$tmp/view.json"
: > "$FAKE_GH_LOG"
settings() { printf '{"hands": {"github": {"on": %s, "command": ["%s"]}}}\n' "$1" "$tmp/gh" > "$main/.reins/settings.json"; }
run() { python3 -B "$tool" --repo "$main" "$@" > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }
state() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$main/.reins/state/demo.json" "$1"; }

settings false
run open --job demo; run ready --job demo; run approve --job demo
run approved --job demo --risk low
[ ! -s "$FAKE_GH_LOG" ] || fail "gh ran while GitHub was off: $(cat "$FAKE_GH_LOG")"
[ -z "$(state pr_number)" ] || fail "a PR number was kept while GitHub was off"

settings true
run open --job demo --asker Asker1
[ "$(cat "$tmp/code")" = 0 ] && [ "$(state pr_number)" = 7 ] || fail "open didn't keep the PR number: $(cat "$tmp/out")"
grep -q "^pr create --draft --head job/demo" "$FAKE_GH_LOG" || fail "open didn't make a draft PR: $(cat "$FAKE_GH_LOG")"
run open --job demo
[ "$(grep -c '^pr create' "$FAKE_GH_LOG")" = 1 ] || fail "a second open made a second PR"

run ready --job demo
grep -q '^pr ready' "$FAKE_GH_LOG" && fail "ready fired before the job was checked"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["status"]="verified"; json.dump(d,open(p,"w"))' "$main/.reins/state/demo.json"
run ready --job demo
grep -q '^pr ready 7' "$FAKE_GH_LOG" || fail "ready didn't mark #7: $(cat "$tmp/out")"

run approve --job demo
grep -q '^pr review 7 --approve' "$FAKE_GH_LOG" || fail "approve didn't run gh pr review --approve"

printf '{"bot": "reins-bot", "high": ["carol"], "low": ["bob", "reins-bot", "asker1"]}\n' > "$main/.reins/approvers.json"
reviews() { printf '{"headRefOid": "abc", "reviews": %s}\n' "$1" > "$FAKE_GH_VIEW"; }
gate() { run approved --job demo --risk "$1"; cat "$tmp/code"; }
reviews '[]'
[ "$(gate low)" = 3 ] || fail "merge didn't wait with no reviews"
reviews '[{"author":{"login":"reins-bot"},"state":"APPROVED","commit":{"oid":"abc"}}]'
[ "$(gate low)" = 3 ] || fail "the bot's approval counted"
reviews '[{"author":{"login":"Asker1"},"state":"APPROVED","commit":{"oid":"abc"}}]'
[ "$(gate low)" = 3 ] || fail "the asker's approval counted"
reviews '[{"author":{"login":"mallory"},"state":"APPROVED","commit":{"oid":"abc"}}]'
[ "$(gate low)" = 3 ] || fail "an unlisted login's approval counted"
reviews '[{"author":{"login":"bob"},"state":"APPROVED","commit":{"oid":"old"}}]'
[ "$(gate low)" = 3 ] || fail "an approval of an older push counted"
reviews '[{"author":{"login":"bob"},"state":"APPROVED","commit":{"oid":"abc"}},{"author":{"login":"bob"},"state":"CHANGES_REQUESTED","commit":{"oid":"abc"}}]'
[ "$(gate low)" = 3 ] || fail "an approval counted after changes were requested"
reviews '[{"author":{"login":"bob"},"state":"APPROVED","commit":{"oid":"abc"}}]'
[ "$(gate low)" = 0 ] || fail "a listed human's approval didn't release the merge: $(cat "$tmp/out")"
[ "$(gate high)" = 3 ] || fail "bob approved a high risk job he isn't listed for"
[ "$(gate medium)" = 0 ] || fail "a risk with no list waited"

python3 -B "$tool" ruleset > "$tmp/rules.json" || fail "ruleset failed"
python3 - "$tmp/rules.json" <<'PY' || fail "the ruleset lacks approval of the latest push or allows a bypass"
import json, sys
r = json.load(open(sys.argv[1]))
pr = [x for x in r["rules"] if x["type"] == "pull_request"][0]["parameters"]
assert r["bypass_actors"] == [] and pr["require_last_push_approval"] and pr["required_approving_review_count"] >= 1
PY
grep -q '^api\|ruleset' "$FAKE_GH_LOG" && fail "ruleset reached gh"
echo "github-pr ok"
