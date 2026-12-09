#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

tool=".agents/skills/secrets/secrets"
[ -x "$tool" ] || fail "missing executable $tool"

if "$tool" get demo-key >/dev/null 2>&1; then
  fail "secrets CLI unexpectedly exposed raw get subcommand"
fi

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
kc="$tmp/test.keychain-db"
cleanup() {
  /usr/bin/security delete-keychain "$kc" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

/usr/bin/security create-keychain -p "testpass" "$kc"
/usr/bin/security unlock-keychain -p "testpass" "$kc"
/usr/bin/security set-keychain-settings "$kc"

python3 - "$kc" "$tool" <<'PY' || fail "secrets helper isolated keychain check failed"
import hashlib, os, subprocess, sys

kc, tool = sys.argv[1], sys.argv[2]
secret_val = "SK_TEST_" + ("Z9" * 60) + "_END"
expected_sha = hashlib.sha256(secret_val.encode()).hexdigest()

seed_cmd = f'add-generic-password -a demo-key -s reins -w "{secret_val}" "{kc}"\n'
r_seed = subprocess.run(["/usr/bin/security", "-i"], input=seed_cmd, capture_output=True, text=True)
assert r_seed.returncode == 0, r_seed.stderr

r_has = subprocess.run([tool, "has", "demo-key", "--keychain", kc], capture_output=True, text=True)
assert r_has.returncode == 0 and secret_val not in (r_has.stdout + r_has.stderr), (r_has.returncode, r_has.stdout)

r_miss = subprocess.run([tool, "has", "missing-key", "--keychain", kc], capture_output=True, text=True)
assert r_miss.returncode != 0, "has succeeded on missing key"

for bad_name in ("../demo-key", "sub/demo-key", ".."):
    r_bad = subprocess.run([tool, "has", bad_name, "--keychain", kc], capture_output=True, text=True)
    assert r_bad.returncode != 0, f"has accepted traversal name {bad_name}"

env_no_hands = {k: v for k, v in os.environ.items() if k != "REINS_HANDS_ON"}
r_nokc = subprocess.run([tool, "has", "demo-key"], capture_output=True, text=True, env=env_no_hands)
assert r_nokc.returncode == 2 and "REINS_HANDS_ON" in r_nokc.stderr, ("real keychain read without a human", r_nokc.returncode)

r_empty = subprocess.run([tool, "run", "--keychain", "", "--name", "demo-key", "--env", "V", "--", "true"], capture_output=True, text=True)
assert r_empty.returncode == 2 and "empty" in r_empty.stderr, ("empty --keychain accepted", r_empty.returncode)

link = os.path.join(os.path.dirname(kc), "link.keychain-db")
os.symlink(kc, link)
r_link = subprocess.run([tool, "has", "demo-key", "--keychain", link], capture_output=True, text=True)
assert r_link.returncode == 2 and "symlink" in r_link.stderr, ("symlinked --keychain accepted", r_link.returncode)

hard = os.path.join(os.path.dirname(kc), "hard.keychain-db")
os.link(kc, hard)
r_hard = subprocess.run([tool, "has", "demo-key", "--keychain", hard], capture_output=True, text=True)
os.unlink(hard)
assert r_hard.returncode == 2 and "hard link" in r_hard.stderr, ("hard-linked --keychain accepted", r_hard.returncode)

home_kc = os.path.expanduser("~/Library/Keychains/login.keychain-db")
r_home = subprocess.run([tool, "has", "demo-key", "--keychain", home_kc], capture_output=True, text=True)
assert r_home.returncode == 2, ("keychain outside temp folders accepted", r_home.returncode)

r_abbrev = subprocess.run([tool, "has", "demo-key", "--keyc", kc], capture_output=True, text=True)
assert r_abbrev.returncode != 0, "secrets accepted abbreviated --keychain flag"

child_py = (
    "import hashlib, os, sys; "
    "v = os.environ['DEMO_API_KEY']; "
    "print('HASH=' + hashlib.sha256(v.encode()).hexdigest()); "
    "print('PAD=' + ('A' * 4080) + v + 'TAIL'); "
    "sys.stderr.write('ERR=' + v + '\\n')"
)
r_run = subprocess.run(
    [tool, "run", "--name", "demo-key", "--env", "DEMO_API_KEY", "--keychain", kc, "--", sys.executable, "-c", child_py],
    capture_output=True, text=True,
)
assert r_run.returncode == 0, (r_run.returncode, r_run.stderr)
assert f"HASH={expected_sha}" in r_run.stdout, r_run.stdout
assert secret_val not in r_run.stdout and secret_val not in r_run.stderr, "secret leaked past output redaction"
assert "[REDACTED]" in r_run.stdout and "[REDACTED]" in r_run.stderr, (r_run.stdout, r_run.stderr)
assert "DEMO_API_KEY" not in os.environ
PY

python3 - "$(pwd -P)" <<'PY' || fail "core or skills references runtime .env loading"
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
bad = re.compile(r"(load_dotenv|dotenv\.|read_to_string\([^\)]*\.env(?![A-Za-z])|Path\([^\)]*\.env(?![A-Za-z]))")
for base in (root / "core/src", root / ".agents/skills"):
    for p in base.rglob("*"):
        if p.is_file() and p.suffix in (".rs", ".py", ""):
            txt = p.read_text(errors="ignore")
            assert not bad.search(txt), f"unexpected .env loader in {p}"
sec_txt = (root / ".agents/skills/secrets/secrets").read_text()
assert "CredReadW" in sec_txt and "LOCALAPPDATA\\\\Reins\\\\secrets" not in sec_txt, "Windows backend must use CredMan CredReadW"
PY

echo "secrets-helper ok"
exit 0
