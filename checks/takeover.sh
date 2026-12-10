#!/usr/bin/env bash
# Proves another AI takes over at a usage limit only when allowed, fresh and capped, and never reviews its own work.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
. "$root/checks/helpers/limit-fixture.sh"

cat > "$fakebin/agy" <<'EOF2'
#!/usr/bin/env bash
echo "agy $*" >> "$FAKE_BUILDER_LOG"
case "$*" in *"Reply with the single word ok."*) echo '{"result":"ok"}'; exit 0 ;; esac
if [ "${FAKE_AGY_MODE:-build}" = limit ]; then echo "Usage limit reached. Resets 4am" >&2; exit 1; fi
printf 'def add(a, b):\n    return a + b + 0\n' > app.py
git -c commit.gpgsign=false add app.py
git -c commit.gpgsign=false commit -q -m "agy edit"
if [ "${FAKE_AGY_TOKENS:-100}" = none ]; then echo "done"; else printf '{"result":"done","usage":{"input_tokens":%s,"output_tokens":10}}\n' "${FAKE_AGY_TOKENS:-100}"; fi
EOF2
chmod +x "$fakebin/agy"

settings() { mkdir -p "$1/.reins"; printf '%s\n' "$2" > "$1/.reins/settings.json"; }
plug() {
  mkdir -p "$1/.agents" "$1/.claude"
  cp "$root/.agents/hooks.json" "$1/.agents/hooks.json"
  cp "$root/.claude/settings.json" "$1/.claude/settings.json"
}
agy_calls() { grep '^agy .*--mode accept-edits' "$1/.reins/jobs/demo/.reins/test/claude.log" 2>/dev/null | wc -l | tr -d ' '; }
builders() { python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("builders", [])))' "$1/.reins/state/demo.json"; }
run() { FAKE_MODE=limit run_auto "$1" demo > "$tmp/out" 2>&1; echo $? > "$tmp/code"; }

d1="$tmp/off"; setup_repo "$d1" demo; plug "$d1"
run "$d1"
[ "$(cat "$tmp/code")" = 75 ] && [ "$(agy_calls "$d1")" = 0 ] || fail "a limit took over with takeover off: $(tail -n 2 "$tmp/out")"
[ "$(builders "$d1")" = claude ] || fail "builders isn't claude when nothing took over: $(builders "$d1")"

rm -f "$(pause_file "$d1")"; rm "$d1/.agents/hooks.json"
settings "$d1" '{"hands": {"takeover": {"on": true, "tool": "agy"}}}'
run "$d1"
[ "$(cat "$tmp/code")" = 75 ] && [ "$(agy_calls "$d1")" = 0 ] || fail "agy took over without its tripwire plug"
plug "$d1"; settings "$d1" '{"hands": {"takeover": {"on": true, "tool": "claude"}}}'
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import hands_common as h; from pathlib import Path; p, why = h.takeover_plan(Path(sys.argv[2]), "claude"); sys.exit(0 if p is None and "other tool" in why else 1)' "$root/.agents/skills/hands" "$d1" || fail "a takeover named the tool that hit the limit"

d2="$tmp/on"; setup_repo "$d2" demo; plug "$d2"
settings "$d2" '{"hands": {"takeover": {"on": true, "tool": "agy", "max_tokens": 5000, "max_turns": 7}}}'
run "$d2"
[ "$(agy_calls "$d2")" = 1 ] || fail "agy didn't take over once: $(tail -n 3 "$tmp/out")"
[ "$(builders "$d2")" = "claude agy" ] || fail "builders doesn't list both tools: $(builders "$d2")"
grep -q "Takeover handoff" "$d2/plans/demo/progress.md" || fail "no handoff section in progress.md"
grep -q "agy has no turn-cap flag" "$d2/plans/demo/progress.md" || fail "the handoff doesn't say agy has no turn cap"
agy_line=$(grep '^agy .*--mode accept-edits' "$d2/.reins/jobs/demo/.reins/test/claude.log" | head -n 1)
case "$agy_line" in *--resume*) fail "the takeover resumed a session" ;; esac
case "$agy_line" in *"progress.md"*"AGENTS.md"*|*"AGENTS.md"*"progress.md"*) ;; *) fail "the takeover didn't read AGENTS.md and progress.md" ;; esac
[ "$(git -C "$d2/.reins/jobs/demo" log --format=%s | grep -c 'agy edit')" = 1 ] || fail "the takeover's work isn't on the job branch"
[ "$(cat "$tmp/code")" = 75 ] || fail "the original tool wasn't paused after one takeover: $(tail -n 2 "$tmp/out")"

rm -f "$(pause_file "$d1")"
bump_state() { python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d[sys.argv[2]]=0; json.dump(d,open(p,"w"))' "$1/.reins/state/demo.json" "$2"; }
bump_state "$d1" takeovers
plug "$d1"; settings "$d1" '{"hands": {"takeover": {"on": true, "tool": "agy", "max_tokens": 5000}}}'
FAKE_AGY_TOKENS=none run "$d1"
[ "$(cat "$tmp/code")" = 1 ] && grep -q "gave no token count" "$tmp/out" || fail "an unparseable token count didn't stop the takeover: $(tail -n 2 "$tmp/out")"

d6="$tmp/caps"; setup_repo "$d6" demo; plug "$d6"
settings "$d6" '{"hands": {"takeover": {"on": true, "tool": "claude", "max_turns": 7, "max_tokens": 50}}}'
FAKE_AGY_MODE=limit FAKE_TOOL=agy FAKE_MODE=happy run_auto "$d6" demo > "$tmp/out" 2>&1
grep '^claude ' "$d6/.reins/jobs/demo/.reins/test/claude.log" | grep -q -- '--max-turns 7' || fail "claude took over without the turn cap: $(tail -n 2 "$tmp/out")"
grep -q "over its cap of 50" "$tmp/out" || fail "the token cap didn't stop the takeover: $(tail -n 2 "$tmp/out")"
[ "$(builders "$d6")" = "agy claude" ] || fail "builders after an agy-to-claude takeover: $(builders "$d6")"

cd "$d2/.reins/jobs/demo" || exit 1
REINS_REVIEW_TOOL=claude "$root/.agents/skills/reviewer/review" demo > "$tmp/out" 2>&1
[ $? = 2 ] && grep -q "claude and agy built this job" "$tmp/out" && grep -q "third tool, or a fresh read-only chat" "$tmp/out" || fail "review let a builder review: $(cat "$tmp/out")"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["builders"]=["claude"]; json.dump(d,open(p,"w"))' "$d2/.reins/state/demo.json"
REINS_REVIEW_TOOL=claude "$root/.agents/skills/reviewer/review" demo > "$tmp/out" 2>&1
[ $? = 2 ] && grep -q "Use agy instead" "$tmp/out" || fail "review didn't say which tool to use: $(cat "$tmp/out")"
echo "takeover ok"
