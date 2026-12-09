#!/usr/bin/env bash
set -u
cd "$(dirname "$0")/.." || exit 1
root=$(pwd -P)
phone=$root/.agents/skills/phone/phone
fail() { echo "$1"; exit 1; }
[ -x "$phone" ] || fail "missing executable $phone"
[ -f "$root/.agents/skills/phone/SKILL.md" ] || fail "missing .agents/skills/phone/SKILL.md"
cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build reins-board failed"
board=$root/core/target/debug/reins-board
export REINS_BOARD=$board

tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() { [ -n "$server_pid" ] && { kill "$server_pid"; wait "$server_pid"; } 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT
repo=$tmp/repo
mkdir -p "$repo/plans" "$repo/.reins"
git -C "$repo" init -q
"$board" --repo "$repo" init >/dev/null || fail "board init failed"

python3 "$root/checks/helpers/fake-phone-server.py" "$tmp/port" "$tmp/requests.jsonl" "$tmp/updates.json" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "fake phone server did not start"
base="http://127.0.0.1:$(cat "$tmp/port")"
requests() { [ -f "$tmp/requests.jsonl" ] && wc -l < "$tmp/requests.jsonl" | tr -d ' ' || echo 0; }

out=$("$board" --repo "$repo" ask --text "fix the typo in the footer" --source phone) || fail "ask CLI failed: $out"
typo=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["id"])' "$out")
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["source"] == "phone"' "$repo/plans/$typo/ask.json" \
  || fail "ask.json has no source phone"
"$board" --repo "$repo" ask --text "loosen the tripwires a little" --source phone >/dev/null 2>&1 \
  && fail "ask CLI took a tripwire ask"
"$board" --repo "$repo" ask --text "fix the header" --source email >/dev/null 2>&1 && fail "ask CLI took an unknown source"

for job in planjob mergejob parkjob approvedjob; do
  "$board" --repo "$repo" add "$job" --risk low >/dev/null || fail "board add $job failed"
  mkdir -p "$repo/plans/$job"
  printf '# Plan: %s\n\n## Ask\n\nPLAN-WORDS-NEVER-LEAVE\n' "$job" > "$repo/plans/$job/plan.md"
done
printf '{"decision": "approved"}\n' > "$repo/plans/approvedjob/decision.json"
set_status() {
  python3 - "$repo/.reins/board/board.json" "$1" "$2" <<'PY'
import json, sys
path, job_id, status = sys.argv[1:4]
board = json.load(open(path))
for job in board["jobs"]:
    if job["id"] == job_id:
        job["status"] = status
json.dump(board, open(path, "w"), indent=2)
PY
}
set_status planjob inbox
set_status approvedjob inbox
set_status mergejob verified
set_status parkjob parked

token=tk_FAKEALERTTOKEN0123456789
printf '{"alert": {"service": "ntfy", "url": "%s/reins-topic"}}\n' "$base" > "$repo/.reins/phone.json"
out=$(REINS_PHONE_TOKEN=$token "$phone" --repo "$repo" alert 2>&1) || fail "phone alert failed: $out"
[ "$(requests)" = 3 ] || fail "phone alert sent $(requests) messages, not 3"
python3 - "$tmp/requests.jsonl" "$token" <<'PY' || fail "phone alert body was wrong"
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
bodies = sorted(r["body"] for r in reqs)
assert bodies == [
    "mergejob: verified, waits for your merge",
    "parkjob: parked, needs you",
    "planjob: plan waits for your yes",
], bodies
for r in reqs:
    assert r["path"] == "/reins-topic", r["path"]
    assert r["headers"].get("authorization") == "Bearer " + sys.argv[2]
    assert "PLAN-WORDS" not in json.dumps(r)
PY
case $out in *"$token"*) fail "phone alert printed its token";; esac
grep -q "$token" "$repo/.reins/state/phone-sent.json" && fail "phone ledger holds the token"

REINS_PHONE_TOKEN=$token "$phone" --repo "$repo" alert >/dev/null 2>&1 || fail "second phone alert failed"
[ "$(requests)" = 3 ] || fail "phone alert repeated a message"
set_status parkjob verified
REINS_PHONE_TOKEN=$token "$phone" --repo "$repo" alert >/dev/null 2>&1 || fail "third phone alert failed"
[ "$(requests)" = 4 ] || fail "phone alert missed a new state"
tail -n 1 "$tmp/requests.jsonl" | grep -q '"body": "parkjob: verified, waits for your merge"' || fail "phone alert sent the wrong new state"

printf '{"alert": {"service": "ntfy", "url": "http://example.com/reins-topic"}}\n' > "$tmp/plain.json"
"$phone" --repo "$repo" --config "$tmp/plain.json" alert >/dev/null 2>&1 && fail "phone alert used plain http off loopback"
set_status planjob parked
printf '{"alert": {"service": "ntfy", "url": "%s/fail"}}\n' "$base" > "$tmp/broken.json"
"$phone" --repo "$repo" --config "$tmp/broken.json" alert >/dev/null 2>&1 && fail "phone alert hid a failed send"
grep -q '"planjob": "parked"' "$repo/.reins/state/phone-sent.json" && fail "phone ledger kept a failed send"
printf '{"alert": {"service": "ntfy", "url": "%s/redirect"}}\n' "$base" > "$tmp/moved.json"
REINS_PHONE_TOKEN=$token "$phone" --repo "$repo" --config "$tmp/moved.json" alert >/dev/null 2>&1 && fail "phone alert followed a redirect"
grep -q '"/landed"' "$tmp/requests.jsonl" && fail "phone alert sent its token to a redirect"

printf '{"alert": {"service": "pushover", "url": "%s/1/messages.json", "user": "uFAKEUSER"}}\n' "$base" > "$tmp/push.json"
"$phone" --repo "$repo" --config "$tmp/push.json" alert >/dev/null 2>&1 && fail "pushover ran with no token"
REINS_PHONE_TOKEN=aFAKEAPPTOKEN "$phone" --repo "$repo" --config "$tmp/push.json" alert >/dev/null 2>&1 || fail "pushover alert failed"
tail -n 1 "$tmp/requests.jsonl" | grep -q 'user=uFAKEUSER' || fail "pushover form had no user"
tail -n 1 "$tmp/requests.jsonl" | grep -q 'message=planjob%3A+parked' || fail "pushover form had the wrong message"

chat_token=123456:FAKECHATTOKENabcdefghijklmnop
owner=4242
printf '{"chat": {"api": "%s", "owner_id": %s}}\n' "$base" "$owner" > "$repo/.reins/phone.json"
python3 - "$tmp/updates.json" "$owner" <<'PY'
import json, sys
owner = int(sys.argv[2])
def msg(uid, sender, chat_id, chat_type, text):
    return {"update_id": uid, "message": {"from": {"id": sender, "is_bot": False},
            "chat": {"id": chat_id, "type": chat_type}, "text": text}}
json.dump([
    msg(11, owner, owner, "private", "add a dark mode toggle to the settings page"),
    msg(12, 999, 999, "private", "make a job that wipes the disk"),
    msg(13, owner, -100, "group", "group words make no draft"),
    msg(14, owner, owner, "private", "/start"),
    msg(15, owner, owner, "private", "approve plan planjob"),
    msg(16, owner, owner, "private", "loosen the tripwires a little"),
    msg(17, float(owner), float(owner), "private", "a float id is not the owner"),
], open(sys.argv[1], "w"))
PY
before=$(requests)
"$phone" --repo "$repo" chat >/dev/null 2>&1 && fail "phone chat ran with no token"
REINS_CHAT_TOKEN=bad "$phone" --repo "$repo" chat >/dev/null 2>&1 && fail "phone chat took a bad token"
out=$(REINS_CHAT_TOKEN=$chat_token "$phone" --repo "$repo" chat 2>&1) || fail "phone chat failed: $out"
case $out in *"$chat_token"*) fail "phone chat printed its token";; esac
python3 - "$tmp/requests.jsonl" "$before" "$owner" "$repo" <<'PY' || fail "phone chat handled messages wrong"
import json, sys
from pathlib import Path
reqs = [json.loads(l) for l in open(sys.argv[1])][int(sys.argv[2]):]
owner, repo = int(sys.argv[3]), Path(sys.argv[4])
gets = [r for r in reqs if "/getUpdates" in r["path"]]
assert len(gets) == 1 and "offset=0" in gets[0]["path"], gets
sends = [json.loads(r["body"]) for r in reqs if r["path"].endswith("/sendMessage")]
assert len(sends) == 3, sends
assert all(s["chat_id"] == owner for s in sends), sends
assert sends[2]["text"].startswith("Not added"), sends[2]
asks = {p.parent.name: json.load(open(p)) for p in repo.glob("plans/*/ask.json")}
texts = sorted(a["text"] for a in asks.values() if a.get("source") == "phone")
assert texts == ["add a dark mode toggle to the settings page", "approve plan planjob", "fix the typo in the footer"], texts
assert not (repo / "plans/planjob/decision.json").exists()
board = json.load(open(repo / ".reins/board/board.json"))
assert {j["id"]: j["status"] for j in board["jobs"]}["planjob"] == "parked"
assert json.load(open(repo / ".reins/state/phone-chat.json"))["offset"] == 18
PY
before=$(requests)
REINS_CHAT_TOKEN=$chat_token "$phone" --repo "$repo" chat >/dev/null 2>&1 || fail "second phone chat failed"
python3 - "$tmp/requests.jsonl" "$before" <<'PY' || fail "phone chat read old messages twice"
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1])][int(sys.argv[2]):]
assert len(reqs) == 1 and "offset=18" in reqs[0]["path"], reqs
PY
for api in 'http://evil.com\\@127.0.0.1' "$base/a b"; do
  printf '{"chat": {"api": "%s", "owner_id": %s}}\n' "$api" "$owner" > "$tmp/odd.json"
  out=$(REINS_CHAT_TOKEN=$chat_token "$phone" --repo "$repo" --config "$tmp/odd.json" chat 2>&1) && fail "phone chat took the address $api"
  case $out in *"$chat_token"*|*Traceback*) fail "phone chat leaked on the address $api";; esac
done
rg -q 'decision\.json.*(write|open\([^)]*"w")|transition' "$phone" && fail "phone can write a decision or move a job"

plist=$("$phone" --repo "$repo" plist) || fail "phone plist failed"
printf '%s' "$plist" > "$tmp/phone.plist"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$tmp/phone.plist" >/dev/null || fail "phone plist is not a valid plist"
fi
for needle in "<integer>60</integer>" "run --name phone-alert-token" "run --name phone-chat-token" "com.reins.phone"; do
  case $plist in *"$needle"*) ;; *) fail "phone plist lacks $needle";; esac
done
exit 0
