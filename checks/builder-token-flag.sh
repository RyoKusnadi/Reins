#!/usr/bin/env bash
# Proves run-job keeps the human flag (REINS_HANDS_ON) away from every child but the secrets calls.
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
printf 'hands=%s\n' "${REINS_HANDS_ON:+set}" >> "$FAKE_BUILDER_LOG.env"
printf 'def add(a, b):\n    return a + b + 0\n' > app.py
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${REINS_HANDS_ON:+set}" >> .reins/test/check.env\nbash checks/demo.sh || exit 1\necho "all 1 checks pass"\n' > checks/run
git -c commit.gpgsign=false add app.py checks/run
git -c commit.gpgsign=false commit -q -m "builder edit"
printf '{"result":"done","usage":{"input_tokens":100,"output_tokens":30}}\n'
SH
cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
printf 'hands=%s\n' "${REINS_HANDS_ON:+set}" >> "$FAKE_REV_ENV"
echo "All checked and clean."
SH
chmod +x "$fakebin/gitleaks" "$fakebin/claude" "$fakebin/agy"

token="sk-ant-""oat01-""$(printf 'Ab9_-%.0s' 1 2 3 4 5 6 7 8 9 10)"
/usr/bin/security create-keychain -p "testpass" "$kc" >/dev/null 2>&1 || fail "no temp keychain"
/usr/bin/security unlock-keychain -p "testpass" "$kc" >/dev/null 2>&1
/usr/bin/security set-keychain-settings "$kc" >/dev/null 2>&1
printf 'add-generic-password -a claude-oauth-token -s reins -w "%s" "%s"\n' "$token" "$kc" | /usr/bin/security -i >/dev/null 2>&1 || fail "could not seed the temp keychain"

cat > "$tmp/fake-secrets" <<'SH'
#!/usr/bin/env bash
printf '%s hands=%s\n' "$1" "${REINS_HANDS_ON:+set}" >> "$FAKE_SECRETS_LOG"
if [ "$1" = run ]; then
  echo "secrets: key 'claude-oauth-token' not found in keychain service 'reins'" >&2
  exit 1
fi
exit 0
SH
chmod +x "$tmp/fake-secrets"

. "$root/checks/helpers/job-fixture.sh"

run_flag_job() {
  local d=$1 hands=$2
  shift 2
  local tdir="$d/.reins/jobs/demo/.reins/test"
  mkdir -p "$tdir"
  printf '{"autopilot": {"claude_login": "token"}}\n' > "$d/.reins/settings.json"
  env ${hands:+REINS_HANDS_ON=1} PATH="$fakebin:$PATH" HOME="$fake_home" REINS_MAIN="$d" \
    FAKE_BUILDER_LOG="$tdir/builder" FAKE_REV_ENV="$tmp/reviewer.env" FAKE_REV_LOG="$tmp/agy.log" \
    FAKE_REV_COUNTER="$tmp/rcnt" FAKE_SECRETS_LOG="$tmp/secrets.log" "$@" \
    "$d/.agents/skills/autopilot/run-job" --repo "$d" --tool claude demo
}

d1="$tmp/flag"
setup_repo "$d1" demo yes 50000 3
run_flag_job "$d1" 1 REINS_TOKEN_KEYCHAIN="$kc" >"$tmp/out1" 2>&1 || fail "full run failed: $(tail -n 3 "$tmp/out1")"
t="$d1/.reins/jobs/demo/.reins/test"
grep -qx 'hands=' "$t/builder.env" || fail "the builder saw the human flag"
[ -s "$tmp/reviewer.env" ] || fail "the reviewer never ran"
grep -q 'hands=set' "$tmp/reviewer.env" && fail "the reviewer saw the human flag"
[ -s "$t/check.env" ] || fail "the locked checks never recorded"
grep -q 'set' "$t/check.env" && fail "the locked checks saw the human flag"

d2="$tmp/nohands"
setup_repo "$d2" demo yes 50000 3
: > "$tmp/secrets.log"
run_flag_job "$d2" "" REINS_SECRETS_BIN="$tmp/fake-secrets" >"$tmp/out2" 2>&1
[ $? = 75 ] || fail "no human flag: should pause (exit 75)"
grep -qF "a human start, or a timer with REINS_HANDS_ON=1, is needed to read the Keychain" "$tmp/out2" || fail "no human flag: hint missing"
[ -s "$tmp/secrets.log" ] && fail "REINS_SECRETS_BIN was honored without a test keychain"

d3="$tmp/vanish"
setup_repo "$d3" demo yes 50000 3
: > "$tmp/secrets.log"
run_flag_job "$d3" "" REINS_SECRETS_BIN="$tmp/fake-secrets" REINS_TOKEN_KEYCHAIN="$kc" >"$tmp/out3" 2>&1
[ $? = 75 ] || fail "a token that vanished before the build should pause (exit 75): $(tail -n 2 "$tmp/out3")"
grep -qF "builder login missing" "$tmp/out3" || fail "vanished token: message missing"
python3 - "$d3/.reins/state/demo.json" <<'PY' || fail "a vanished token counted as a failed round"
import json, sys
st = json.load(open(sys.argv[1]))
assert st["status"] == "active" and st["rounds"] == 0, st
PY
python3 - "$root/.agents/skills/autopilot/run-job" <<'PY' || fail "the human flag isn't forwarded to the secrets calls exactly when it should be"
import importlib.machinery, importlib.util, sys
from pathlib import Path
path = sys.argv[1]
loader = importlib.machinery.SourceFileLoader("run_job", path)
spec = importlib.util.spec_from_loader("run_job", loader)
rj = importlib.util.module_from_spec(spec)
loader.exec_module(rj)
here = Path(path).parent
real = str(here.parent / "secrets" / "secrets")
cmd, env = rj.secrets_call(here, {"REINS_SECRETS_BIN": "/x/evil"}, "has", "k")
assert cmd[0] == real and "REINS_HANDS_ON" not in env, (cmd, env)
rj.FORWARDED_FLAG["REINS_HANDS_ON"] = "1"
cmd, env = rj.secrets_call(here, {"REINS_SECRETS_BIN": "/x/evil"}, "has", "k")
assert cmd[0] == real and env.get("REINS_HANDS_ON") == "1", (cmd, env)
cmd, env = rj.secrets_call(here, {"REINS_TOKEN_KEYCHAIN": "/x/test.keychain-db"}, "has", "k")
assert "REINS_HANDS_ON" not in env and cmd[-2:] == ["--keychain", "/x/test.keychain-db"], (cmd, env)
PY
echo "builder-token-flag ok"
