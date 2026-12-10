#!/usr/bin/env bash
# Proves the Claude builder can log in with a Keychain token, and never sees REINS_HANDS_ON.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
fail() { echo "FAIL: $1"; exit 1; }

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
kc="$tmp/test.keychain-db"
cleanup() {
  /usr/bin/security delete-keychain "$kc" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fake_home="$tmp/home"
fakebin="$tmp/bin"
mkdir -p "$fake_home" "$fakebin"

cat > "$fakebin/gitleaks" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
out="$FAKE_BUILDER_LOG"
printf 'token=%s hands=%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:+set}" "${REINS_HANDS_ON:+set}" >> "$out.env"
printf 'def add(a, b):\n    return a + b + 0\n' > app.py
git -c commit.gpgsign=false add app.py
git -c commit.gpgsign=false commit -q --allow-empty -m "builder edit"
printf '{"result":"done","usage":{"input_tokens":100,"output_tokens":30}}\n'
SH
cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
echo "All checked and clean."
SH
chmod +x "$fakebin/gitleaks" "$fakebin/claude" "$fakebin/agy"

token="sk-ant-""oat01-""$(printf 'Ab9_-%.0s' 1 2 3 4 5 6 7 8 9 10)"

/usr/bin/security create-keychain -p "testpass" "$kc" >/dev/null 2>&1 || fail "no temp keychain"
/usr/bin/security unlock-keychain -p "testpass" "$kc" >/dev/null 2>&1
/usr/bin/security set-keychain-settings "$kc" >/dev/null 2>&1
add_token() {
  printf 'add-generic-password -a claude-oauth-token -s reins -w "%s" "%s"\n' "$token" "$kc" | /usr/bin/security -i >/dev/null 2>&1 || fail "could not seed the temp keychain"
}

. "$root/checks/helpers/job-fixture.sh"

run_token_job() {
  local d=$1 job=$2 login=$3 hands=$4
  local tdir="$d/.reins/jobs/$job/.reins/test"
  mkdir -p "$tdir"
  if [ -n "$login" ]; then
    printf '{"autopilot": {"claude_login": "%s"}}\n' "$login" > "$d/.reins/settings.json"
  fi
  env ${hands:+REINS_HANDS_ON=1} PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$d" \
    REINS_TOKEN_KEYCHAIN="$kc" \
    FAKE_BUILDER_LOG="$tdir/builder" "$d/.agents/skills/autopilot/run-job" --repo "$d" --tool claude "$job"
}

d1="$tmp/on"
setup_repo "$d1" demo yes 50000 3
add_token
run_token_job "$d1" demo token 1 >"$tmp/out1" 2>&1 || fail "token run failed: $(tail -n 3 "$tmp/out1")"
grep -qx 'token=set hands=' "$d1/.reins/jobs/demo/.reins/test/builder.env" || fail "builder login: $(cat "$d1/.reins/jobs/demo/.reins/test/builder.env")"

d2="$tmp/off"
setup_repo "$d2" demo yes 50000 3
run_token_job "$d2" demo "" 1 >"$tmp/out2" 2>&1 || fail "setting-off run failed: $(tail -n 3 "$tmp/out2")"
grep -qx 'token= hands=' "$d2/.reins/jobs/demo/.reins/test/builder.env" || fail "setting off still gave the builder a token or REINS_HANDS_ON"

d3="$tmp/missing"
setup_repo "$d3" demo yes 50000 3
/usr/bin/security delete-generic-password -a claude-oauth-token -s reins "$kc" >/dev/null 2>&1
run_token_job "$d3" demo token "" >"$tmp/out3" 2>&1
rc=$?
[ "$rc" = 75 ] || fail "missing token should pause (exit 75), got $rc"
grep -qF "builder login missing: run claude setup-token and save it as claude-oauth-token" "$tmp/out3" || fail "missing token message not shown"
[ -e "$d3/.reins/jobs/demo/.reins/test/builder.env" ] && fail "builder ran without a token"
python3 - "$d3/.reins/state/demo.json" <<'PY' || fail "a missing token counted as a failed round"
import json, sys
st = json.load(open(sys.argv[1]))
assert st["status"] == "active" and st["rounds"] == 0, st
PY

cat > "$tmp/fake-secrets" <<'SH'
#!/usr/bin/env bash
printf '%s hands=%s\n' "$1" "${REINS_HANDS_ON:+set}" >> "$FAKE_SECRETS_LOG"
exit 1
SH
chmod +x "$tmp/fake-secrets"
run_real_path() {
  local d=$1 hands=$2
  env ${hands:+REINS_HANDS_ON=1} PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$d" \
    REINS_SECRETS_BIN="$tmp/fake-secrets" FAKE_SECRETS_LOG="$tmp/secrets.log" \
    FAKE_BUILDER_LOG="$d/.reins/jobs/demo/.reins/test/builder" "$d/.agents/skills/autopilot/run-job" --repo "$d" --tool claude demo
}
d4="$tmp/nohands"
setup_repo "$d4" demo yes 50000 3
printf '{"autopilot": {"claude_login": "token"}}\n' > "$d4/.reins/settings.json"
run_real_path "$d4" "" >"$tmp/out4" 2>&1
[ $? = 75 ] || fail "no human flag: should pause (exit 75)"
grep -qF "a human start, or a timer with REINS_HANDS_ON=1, is needed to read the Keychain" "$tmp/out4" || fail "no human flag: hint missing"
grep -qF "builder login missing: run claude setup-token and save it as claude-oauth-token" "$tmp/out4" || fail "no human flag: message missing"
grep -q 'hands=set' "$tmp/secrets.log" && fail "run-job set the human flag itself"
[ -e "$d4/.reins/jobs/demo/.reins/test/builder.env" ] && fail "builder ran without the human flag"
: > "$tmp/secrets.log"
run_real_path "$d4" 1 >"$tmp/out4b" 2>&1
grep -q '^has hands=set' "$tmp/secrets.log" || fail "a human-started run didn't forward the flag to the keychain call"

leaks=$(rg -l -F "$token" "$tmp/out1" "$tmp/out3" "$d1/.reins" "$d1/plans" "$d1/reviews" "$d1/memory" 2>/dev/null || true)
[ -z "$leaks" ] || fail "token value found in: $leaks"

printf 'leak: %s\n' "$token" | "$root/.agents/skills/secrets/secret-scan" --repo "$root" --text-stdin >/dev/null 2>&1 && fail "secret-scan missed a login token"
echo "builder-token ok"
