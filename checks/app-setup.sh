#!/usr/bin/env bash
# Proves GET /api/setup reads only (fake tools on PATH, temp HOME), POST /api/setup/checks runs checks/run once at a time, and plug_is_on covers all six tools.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$root/core/target/debug/reins-app"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
pids=""
cleanup() {
  for p in $pids; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

make_repo() {
  mkdir -p "$1"
  git -C "$1" init -q -b main
  git -C "$1" config user.email t@example.com
  git -C "$1" config user.name Tester
  printf 'x\n' > "$1/README.md"
  git -C "$1" add -A
  git -C "$1" -c commit.gpgsign=false commit -q -m base
}
fake() { printf '#!/bin/bash\necho "$0 $*" >> "%s/ai.log"\nexit 0\n' "$tmp" > "$1"; chmod +x "$1"; }

start_server() {
  name=$1; shift
  ( env -u REINS_HOME -u REINS_HANDS_ON "$@" "$bin" --repo "$tmp/$name-repo" --host 127.0.0.1 --port 0 --port-file "$tmp/$name.port" --nonce-file <(printf %s setupnonce) >"$tmp/$name.out" 2>"$tmp/$name.err" ) &
  pids="$pids $!"
  for _ in $(seq 50); do [ -s "$tmp/$name.port" ] && break; sleep 0.1; done
  [ -s "$tmp/$name.port" ] || fail "reins-app $name didn't start: $(tail -n 1 "$tmp/$name.err")"
}

# A: nothing installed.
mkdir -p "$tmp/binA" "$tmp/homeA" "$tmp/nmA"
make_repo "$tmp/A-repo"
start_server A HOME="$tmp/homeA" PATH="$tmp/binA" REINS_JAVA=/nonexistent REINS_NODE_MODULES="$tmp/nmA"

# B: everything installed, a token login set, no human flag.
mkdir -p "$tmp/binB" "$tmp/homeB/Library/LaunchAgents" "$tmp/homeB/.reins/tools" "$tmp/nmB/playwright"
for t in claude agy gitleaks java node ffmpeg; do fake "$tmp/binB/$t"; done
ln -s /usr/bin/sandbox-exec "$tmp/binB/sandbox-exec"
: > "$tmp/homeB/.reins/tools/tla2tools.jar"
: > "$tmp/homeB/Library/LaunchAgents/com.reins.night-run.plist"
make_repo "$tmp/B-repo"
mkdir -p "$tmp/B-repo/.reins" "$tmp/B-repo/.agents/skills/secrets" "$tmp/B-repo/tripwires/connectors" "$tmp/B-repo/checks"
printf '{"autopilot":{"claude_login":"token"},"hands":{"github":{"on":true}}}\n' > "$tmp/B-repo/.reins/settings.json"
printf '{}\n' > "$tmp/B-repo/.reins/phone.json"
cat > "$tmp/B-repo/.agents/skills/secrets/secrets" <<SH
#!/bin/bash
echo "\$*" >> "$tmp/secrets.log"
[ "\$(cat "$tmp/secrets-mode" 2>/dev/null)" = missing ] && exit 1
exit 0
SH
chmod +x "$tmp/B-repo/.agents/skills/secrets/secrets"
cat > "$tmp/B-repo/checks/run" <<SH
#!/bin/bash
echo "\${REINS_HANDS_ON:-unset} \${GH_TOKEN:-unset}" > ./checks-env
touch ./checks-running
sleep 2
if [ -f "$tmp/checks-fail" ]; then
  echo "FAIL demo: it broke"
  echo "1 of 3 checks failed. Full log: checks/last.log"
  exit 1
fi
echo "all 3 checks pass"
SH
chmod +x "$tmp/B-repo/checks/run"
mkdir -p "$tmp/B-repo/.agents/skills/autopilot"
cp "$root/.agents/skills/autopilot/sandbox" "$root/.agents/skills/autopilot/check.sb" "$tmp/B-repo/.agents/skills/autopilot/"
git -C "$tmp/B-repo" add -A 2>/dev/null; git -C "$tmp/B-repo" -c commit.gpgsign=false commit -q -m more 2>/dev/null
for pair in "claude_code.py:.claude/settings.json" "antigravity.py:.agents/hooks.json" "codex.py:.codex/hooks.json" "cursor.py:.cursor/hooks.json" "copilot.py:.github/hooks/reins.json" "opencode.py:.opencode/plugins/reins.js"; do
  conn=${pair%%:*}; cfg=${pair#*:}
  case "$conn" in codex.py|cursor.py|copilot.py|opencode.py) continue ;; esac
  : > "$tmp/B-repo/tripwires/connectors/$conn"
  mkdir -p "$tmp/B-repo/$(dirname "$cfg")"
  echo "run tripwires/connectors/$conn" > "$tmp/B-repo/$cfg"
done
PBIN="$tmp/binB:/usr/bin:/bin"
start_server B HOME="$tmp/homeB" PATH="$PBIN" REINS_JAVA="$tmp/binB/java" REINS_TLA_JAR="$tmp/homeB/.reins/tools/tla2tools.jar" REINS_NODE_MODULES="$tmp/nmB"

# C: like B, with the human flag.
cp -R "$tmp/B-repo" "$tmp/C-repo"
start_server C HOME="$tmp/homeB" PATH="$PBIN" REINS_JAVA="$tmp/binB/java" REINS_TLA_JAR="$tmp/homeB/.reins/tools/tla2tools.jar" REINS_NODE_MODULES="$tmp/nmB" REINS_HANDS_ON=1 GH_TOKEN=leak-me

python3 - "$tmp" "$root" <<'PY' || exit 1
import http.client, json, pathlib, sys, threading, time

tmp, root = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
ports = {n: int((tmp / f"{n}.port").read_text()) for n in "ABC"}

def call(srv, method, path, body=None, nonce="setupnonce", origin=True):
    port = ports[srv]
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    headers = {"Content-Type": "application/json"}
    if nonce:
        headers["X-Reins-Nonce"] = nonce
    if method == "POST":
        headers["Origin"] = f"http://127.0.0.1:{port}" if origin else "http://evil.example"
    conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def check(cond, why):
    if not cond:
        sys.exit(why)

def items(res):
    return {i["id"]: i for g in res["groups"] for i in g["items"]}

# A: nothing is installed
st, a = call("A", "GET", "/api/setup")
check(st == 200 and a["ok"], f"GET /api/setup gave {st} {a}")
check([g["id"] for g in a["groups"]] == ["builders", "guarded_tools", "required", "optional"], f"groups are {[g['id'] for g in a['groups']]}")
ia = items(a)
for need in ("claude", "agy", "codex", "cursor", "copilot", "opencode", "gitleaks", "sandbox", "formal", "video", "phone", "github", "timers"):
    check(need in ia, f"setup has no item {need}")
for missing in ("claude", "agy", "gitleaks", "sandbox", "formal", "video", "phone", "github", "timers"):
    check(ia[missing]["state"] == "missing", f"{missing} should be missing, is {ia[missing]['state']}")
check(a["ready"] is False and a["required_missing"] == ["builder", "gitleaks", "sandbox"], f"required_missing is {a['required_missing']}")
check(ia["gitleaks"]["command"] == "brew install gitleaks", f"gitleaks command is {ia['gitleaks'].get('command')}")
check(ia["claude"]["command"].startswith("npm install -g"), "claude has no install command")
check(ia["gitleaks"]["required"] and not ia["video"]["required"], "required flags are wrong")
for tool in ("codex", "cursor", "copilot", "opencode"):
    it = ia[tool]
    check(it["state"] == "missing" and not it["required"], f"{tool} plug: {it}")
    check("command" not in it, f"{tool} plug has a made-up command: {it.get('command')}")
    check("tripwires/plug" not in json.dumps(it), f"{tool} mentions tripwires/plug")
    check("human" in it["hint"].lower() and it["file"], f"{tool} hint/file: {it}")
check((tmp / "ai.log").exists() is False, "setup ran an AI tool")

# B: everything installed, no human flag
st, b = call("B", "GET", "/api/setup")
ib = items(b)
for ok in ("gitleaks", "sandbox", "formal", "video", "phone", "github", "timers", "claude_plug" if False else "gitleaks"):
    check(ib[ok]["state"] == "ok", f"{ok} should be ok in B: {ib[ok]}")
check(ib["claude"]["state"] == "not_checked" and ib["agy"]["state"] == "not_checked", f"builders in B: {ib['claude']['state']} {ib['agy']['state']}")
check(b["ready"] is True and b["required_missing"] == [], f"B is not ready: {b['required_missing']}")
check(ib["claude"]["guard"] is True and ib["codex"]["state"] == "missing", f"plugs in B: claude guard {ib['claude'].get('guard')}, codex {ib['codex']['state']}")
check(not (tmp / "secrets.log").exists(), "setup called secrets without the human flag")
check(not (tmp / "ai.log").exists(), "setup ran an AI tool")
# the Rust table and hands_common.PLUGS name the same files
sys.path.insert(0, str(root / ".agents/skills/hands"))
import hands_common as hc
for tool, (cfg, conn) in hc.PLUGS.items():
    if tool in ib:
        check(ib[tool]["file"] == cfg, f"{tool} file {ib[tool]['file']} != {cfg}")
for tool in ("codex", "cursor", "copilot", "opencode"):
    check(ib[tool]["file"] == hc.PLUGS[tool][0], f"{tool} file {ib[tool]['file']} != {hc.PLUGS[tool][0]}")

# B: formal needs the jar too
(tmp / "homeB/.reins/tools/tla2tools.jar").unlink()
st, b2 = call("B", "GET", "/api/setup")
check(items(b2)["formal"]["state"] == "missing" and "tla2tools" in items(b2)["formal"]["command"], f"formal without the jar: {items(b2)['formal']}")
(tmp / "homeB/.reins/tools/tla2tools.jar").write_text("")

# C: human flag set
st, c = call("C", "GET", "/api/setup")
ic = items(c)
check(ic["claude"]["state"] == "not_checked", f"claude in C: {ic['claude']}")
check(ic["agy"]["state"] == "not_checked", "agy should stay not_checked")
check(not (tmp / "secrets.log").exists(), "GET /api/setup ran the secrets script, even with the human flag")
check(not (tmp / "ai.log").exists(), "setup ran an AI tool")
import hashlib
def snapshot(base):
    out = {}
    for p in sorted(pathlib.Path(base).rglob("*")):
        if ".git/" in str(p) or p.is_dir():
            continue
        out[str(p)] = hashlib.sha256(p.read_bytes()).hexdigest() if not p.is_symlink() else "link"
    return out
before = snapshot(tmp / "C-repo"), snapshot(tmp / "homeB")
for _ in range(2):
    call("C", "GET", "/api/setup")
    call("C", "GET", "/api/setup?project=nothing")
after = snapshot(tmp / "C-repo"), snapshot(tmp / "homeB")
check(before == after, "GET /api/setup changed files in the repo or the home folder")
check(not (tmp / "secrets.log").exists(), "GET /api/setup ran secrets")

# POST /api/setup/checks
st, _ = call("C", "POST", "/api/setup/checks", {}, nonce=None)
check(st == 403, f"checks without the nonce gave {st}")
st, _ = call("C", "POST", "/api/setup/checks", {}, origin=False)
check(st == 403, f"checks from another Origin gave {st}")
st, _ = call("C", "GET", "/api/setup/checks")
check(st == 404, f"GET /api/setup/checks gave {st}")
results = []
def post():
    results.append(call("C", "POST", "/api/setup/checks", {}))
t1 = threading.Thread(target=post); t1.start()
for _ in range(100):
    if (tmp / "C-repo" / "checks-running").exists():
        break
    time.sleep(0.05)
st2, r2 = call("C", "POST", "/api/setup/checks", {})
check(st2 == 409 and "already" in r2["error"].lower(), f"a second run gave {st2} {r2}")
t1.join()
st1, r1 = results[0]
check(st1 == 200 and r1["ok"] and r1["passed"] is True and r1["line"] == "all 3 checks pass", f"the run gave {st1} {r1}")
check((tmp / "C-repo" / "checks-env").read_text().strip() == "unset unset", f"checks/run saw the human flag or the token: {(tmp / 'C-repo' / 'checks-env').read_text()!r}")
(tmp / "checks-fail").write_text("")
st, r = call("C", "POST", "/api/setup/checks", {})
check(st == 200 and r["passed"] is False and r["line"] == "1 of 3 checks failed. Full log: checks/last.log" and r["failures"] == ["FAIL demo: it broke"], f"a failing run gave {st} {r}")
st, r = call("C", "POST", "/api/setup/checks", {})
check(st == 200, "the guard was not released after a run")
(tmp / "C-repo/checks/run").unlink()
st, r = call("C", "POST", "/api/setup/checks", {})
check(st == 409 and "checks/run" in r["error"], f"a repo without checks/run gave {st} {r}")

# plug_is_on covers all six tools
import tempfile
check(set(hc.PLUGS) == {"claude", "agy", "codex", "cursor", "copilot", "opencode"}, f"PLUGS covers {sorted(hc.PLUGS)}")
for tool, (cfg, conn) in hc.PLUGS.items():
    real = (root / cfg).read_text()
    check(conn in real and (root / conn).is_file(), f"the workshop's own {cfg} doesn't run {conn}")
    with tempfile.TemporaryDirectory() as d:
        d = pathlib.Path(d)
        check(hc.plug_is_on(d, tool) is False, f"{tool} is on in an empty repo")
        (d / cfg).parent.mkdir(parents=True, exist_ok=True)
        (d / cfg).write_text(f"run {conn}")
        check(hc.plug_is_on(d, tool) is False, f"{tool} is on without its connector file")
        (d / conn).parent.mkdir(parents=True, exist_ok=True)
        (d / conn).write_text("")
        check(hc.plug_is_on(d, tool) is True, f"{tool} is off with config and connector")
        (d / cfg).write_text("nothing here")
        check(hc.plug_is_on(d, tool) is False, f"{tool} is on when the config doesn't run the connector")
        (d / cfg).unlink()
        (d / "elsewhere").write_text(f"run {conn}")
        (d / cfg).symlink_to(d / "elsewhere")
        check(hc.plug_is_on(d, tool) is False, f"{tool} is on through a symlink")
PY
echo "setup checks pass"
