#!/usr/bin/env bash
# Proves the app picks a project per call by name only, previews and adds projects safely, and reins-init --with-workshop copies the tripwire files.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$root/core/target/debug/reins-app"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

make_repo() {
  mkdir -p "$1/plans"
  git -C "$1" init -q -b main
  git -C "$1" config user.email t@example.com
  git -C "$1" config user.name Tester
  printf 'x\n' > "$1/README.md"
  touch "$1/plans/.gitkeep"
  git -C "$1" add -A
  git -C "$1" -c commit.gpgsign=false commit -q -m base
}

# The launch folder is a copy of the workshop, so its own reins-init is the one the app runs.
launch="$tmp/shops/launch-shop"
mkdir -p "$launch"
git ls-files --cached --others --exclude-standard -z | tar --null -T - -cf - | tar -xf - -C "$launch"
git -C "$launch" init -q -b main
git -C "$launch" config user.email t@example.com
git -C "$launch" config user.name Tester

fake_home="$tmp"
mkdir -p "$fake_home/.reins"
make_repo "$tmp/one"
make_repo "$tmp/two"
make_repo "$tmp/three"
mkdir -p "$tmp/not-git"
outside=$(mktemp -d) || exit 1
outside=$(cd "$outside" && pwd -P)
make_repo "$outside"
trap 'rm -rf "$outside"; cleanup' EXIT
git -C "$tmp" init -q -b main
git -C "$tmp/shops" init -q -b main
git -C "$launch" init -q -b main
make_repo "$launch/nested"
ln -s "$tmp/one" "$tmp/link-to-one"
printf '{"projects":[{"name":"one","path":"%s"},{"name":"dots","path":"%s/../one"},{"name":"rel","path":"one"}]}\n' "$tmp/one" "$tmp" > "$fake_home/.reins/projects.json"

env -u REINS_HOME -u REINS_HANDS_ON HOME="$fake_home" "$bin" --repo "$launch" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s projnonce) >"$tmp/server.out" 2>"$tmp/server.err" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.err")"

python3 - "$(cat "$tmp/port")" "$tmp" "$root" "$outside" <<'PY' || exit 1
import http.client, json, pathlib, subprocess, sys, tempfile, urllib.parse

port, tmp, root, outside = int(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]), pathlib.Path(sys.argv[4])

def call(method, path, body=None, nonce="projnonce", headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    h = {"Content-Type": "application/json", **(headers or {})}
    if nonce:
        h["X-Reins-Nonce"] = nonce
    if method == "POST":
        h["Origin"] = f"http://127.0.0.1:{port}"
    conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def check(cond, why):
    if not cond:
        sys.exit(why)

# the list: the launch folder first, then projects.json (bad entries dropped)
st, view = call("GET", "/api/projects")
check(st == 200 and view["enabled"] is True, f"GET /api/projects gave {st} {view}")
names = [p["name"] for p in view["projects"]]
check(names == ["launch-shop", "one"], f"project names are {names}")
check(view["projects"][0]["launch"] is True and view["projects"][0]["current"] is True and view["projects"][1]["current"] is False, "launch/current flags are wrong")
st, view = call("GET", "/api/projects?project=one")
check([p["current"] for p in view["projects"]] == [False, True], "?project=one did not mark one as current")

# per-call project: the same route reads a different project's board
st, res = call("POST", "/api/ask?project=one", {"text": "add a thing for project one"})
check(st == 200, f"ask in one gave {st} {res}")
mine = res["id"]
st, jobs = call("GET", "/api/jobs?project=one")
check(any(j["id"] == mine for j in jobs["jobs"]), "project one does not hold its own job")
st, jobs = call("GET", "/api/jobs")
check(not any(j["id"] == mine for j in jobs["jobs"]), "the launch project shows project one's job")
st, jobs = call("GET", "/api/jobs", headers={"X-Reins-Project": "one"})
check(any(j["id"] == mine for j in jobs["jobs"]), "the X-Reins-Project header was ignored")
st, jobs = call("GET", "/api/jobs?project=launch-shop")
check(st == 200 and not any(j["id"] == mine for j in jobs["jobs"]), "the launch name did not pick the launch project")
check(call("POST", "/api/ask?project=one", {"text": "x"}, nonce=None)[0] == 403, "a project POST without the nonce got through")

# path tricks: a project is a name, never a path
tricks = ["../one", "..", "/etc", str(tmp / "one"), "one/../two", "one%2F..%2Ftwo", "%2e%2e", "One", "one%00", "one ", "", "-one", "a" * 80]
for t in tricks:
    st, res = call("GET", "/api/jobs?project=" + urllib.parse.quote(t, safe="%"))
    check(st == 400 and res["ok"] is False, f"project={t!r} gave {st}")
    if t.strip() == t and t and t.isascii():
        st, res = call("GET", "/api/jobs", headers={"X-Reins-Project": t})
        check(st == 400, f"X-Reins-Project {t!r} gave {st}")
for t in ["nope", "dots", "rel", "two"]:
    st, res = call("GET", f"/api/jobs?project={t}")
    check(st == 404, f"project={t} gave {st} {res}")
check(call("GET", "/api/jobs?project=one&project=two")[0] == 200, "the first project= should win")

# preview
workshop_files = ["AGENTS.md", "CLAUDE.md", "checks/run"]
st, pv = call("POST", "/api/projects/preview", {"path": str(tmp / "two")})
check(st == 200 and pv["ok"] and pv["hash"] and all(f in pv["write"] for f in workshop_files), f"preview gave {st} {pv}")
check(not any(w.startswith("tripwires/") for w in pv["write"]) and any("tripwire or hook" in n for n in pv["needs_your_yes"]), "a plain preview should only list tripwires as needs-yes")
check(not (tmp / "two/AGENTS.md").exists(), "preview wrote a file")
st, pw = call("POST", "/api/projects/preview", {"path": str(tmp / "two"), "with_workshop": True})
check(st == 200 and pw["hash"] != pv["hash"], "with_workshop did not change the plan")
for f in ["tripwires/guard.py", ".claude/settings.json", ".agents/hooks.json", ".codex/hooks.json", ".cursor/hooks.json", ".github/hooks/reins.json", ".opencode/plugins/reins.js"]:
    check(f in pw["write"], f"with_workshop would not write {f}")
check(not (tmp / "two/tripwires").exists(), "preview wrote the tripwires")
st, again = call("POST", "/api/projects/preview", {"path": str(tmp / "two"), "with_workshop": True})
check(again["hash"] == pw["hash"], "the same preview gave two hashes")

# places a project may never be: outside HOME, HOME itself, inside or above the workshop's main copy
(tmp / "shops/launch-shop/nested").is_dir() or sys.exit("setup: nested repo missing")
for label, p in [("outside HOME", outside), ("HOME itself", tmp), ("above the workshop", tmp / "shops"),
                 ("inside the workshop", tmp / "shops/launch-shop/nested"), ("the workshop", tmp / "shops/launch-shop")]:
    for route, body in [("preview", {"path": str(p)}), ("add", {"name": "bad", "path": str(p), "hash": "0" * 64})]:
        st, res = call("POST", "/api/projects/" + route, body)
        check(st in (400, 409) and res["ok"] is False and "changed since" not in res["error"] and "not a git" not in res["error"], f"{route} {label} gave {st} {res}")
st, res = call("POST", "/api/projects/preview", {"path": str(outside)})
check("home" in res["error"].lower(), f"outside HOME says {res['error']}")
st, res = call("POST", "/api/projects/preview", {"path": str(tmp / "shops/launch-shop/nested")})
check("workshop" in res["error"].lower(), f"inside the workshop says {res['error']}")
check(not (outside / "AGENTS.md").exists() and not (tmp / "AGENTS.md").exists(), "a refused path got files written")

# preview and add refuse bad input
bad = [
    ({"path": "relative/dir"}, 400), ({"path": str(tmp / "one/../two")}, 400), ({"path": ""}, 400), ({}, 400),
    ({"path": str(tmp / "missing")}, 404), ({"path": str(tmp / "not-git")}, 409), ({"path": str(tmp / "two") + "\0x"}, 400),
    ({"path": str(tmp / "shops/launch-shop")}, 409),
]
for body, want in bad:
    st, res = call("POST", "/api/projects/preview", body)
    check(st == want and res["ok"] is False, f"preview {body} gave {st} {res}, wanted {want}")
st, res = call("POST", "/api/projects/preview", {"path": str(tmp / "shops/launch-shop")})
check("workshop" in res["error"].lower(), f"the workshop refusal says {res['error']}")
check(call("POST", "/api/projects/preview", {"path": str(tmp / "two")}, nonce=None)[0] == 403, "preview without the nonce got through")
check(call("POST", "/api/projects/add", {"name": "two", "path": str(tmp / "two"), "hash": pw["hash"]}, nonce=None)[0] == 403, "add without the nonce got through")
listing = (tmp / ".reins/projects.json").read_text()
for body, want in [
    ({"name": "../two", "path": str(tmp / "two"), "hash": pw["hash"]}, 400), ({"name": "Two", "path": str(tmp / "two"), "hash": pw["hash"]}, 400),
    ({"name": "two", "path": str(tmp / "two")}, 400), ({"name": "two", "path": "two", "hash": pw["hash"]}, 400),
    ({"name": "one", "path": str(tmp / "two"), "hash": pw["hash"]}, 409), ({"name": "again", "path": str(tmp / "one"), "hash": pw["hash"]}, 409),
    ({"name": "viaLink", "path": str(tmp / "link-to-one"), "hash": pw["hash"]}, 400),
    ({"name": "link", "path": str(tmp / "link-to-one"), "hash": pw["hash"]}, 409),
    ({"name": "shop", "path": str(tmp / "shops/launch-shop"), "hash": pw["hash"]}, 409),
    ({"name": "two", "path": str(tmp / "two"), "hash": "0" * 64, "with_workshop": True}, 409),
]:
    st, res = call("POST", "/api/projects/add", body)
    check(st == want and res["ok"] is False, f"add {body} gave {st} {res}, wanted {want}")
check((tmp / ".reins/projects.json").read_text() == listing, "a refused add changed projects.json")
check(not (tmp / "two/AGENTS.md").exists(), "a refused add wrote files")
st, res = call("POST", "/api/projects/add", {"name": "two", "path": str(tmp / "two"), "hash": "0" * 64, "with_workshop": True})
check("changed since the preview" in res["error"], f"a stale hash says {res['error']}")

# a stale preview: the project changes after the preview
(tmp / "three/AGENTS.md").write_text("mine\n")
st, p3 = call("POST", "/api/projects/preview", {"path": str(tmp / "three")})
(tmp / "three/AGENTS.md").unlink()
st, res = call("POST", "/api/projects/add", {"name": "three", "path": str(tmp / "three"), "hash": p3["hash"]})
check(st == 409 and not (tmp / "three/CLAUDE.md").exists(), f"add used a stale preview: {st} {res}")

# add
st, res = call("POST", "/api/projects/add", {"name": "two", "path": str(tmp / "two"), "hash": pw["hash"], "with_workshop": True})
check(st == 200 and res["ok"] and res["name"] == "two" and "AGENTS.md" in res["write"], f"add gave {st} {res}")
for f in ["AGENTS.md", "checks/run", "tripwires/guard.py", ".claude/settings.json", ".opencode/plugins/reins.js"]:
    check((tmp / "two" / f).is_file(), f"add did not write {f}")
check(((tmp / "two/checks/run").stat().st_mode & 0o111) != 0 and ((tmp / "two/tripwires/guard.py").stat().st_mode & 0o111) != 0, "written scripts are not executable")
check(call("POST", "/api/projects/add", {"name": "two", "path": str(tmp / "two"), "hash": pw["hash"]})[0] == 409, "a second add of the same project worked")
listed = json.loads((tmp / ".reins/projects.json").read_text())
check([p["name"] for p in listed["projects"]][-1] == "two" and listed["projects"][-1]["path"] == str(tmp / "two"), f"projects.json is {listed}")
st, view = call("GET", "/api/projects")
check([p["name"] for p in view["projects"]] == ["launch-shop", "one", "two"], "the new project is not listed")
st, jobs = call("GET", "/api/jobs?project=two")
check(st == 200, "the new project can't be picked")

# the real home was never touched
real = pathlib.Path.home() / ".reins" / "projects.json"
check(not real.exists() or "two" not in [p.get("path") for p in json.loads(real.read_text()).get("projects", [])] , "the real projects.json was changed")

# TRIPWIRE_FILES names files that really exist in the workshop
sys.path.insert(0, str(root / ".agents/skills/places"))
import places_common as pc
for rel in pc.TRIPWIRE_FILES:
    check((root / rel.rstrip("/")).exists(), f"TRIPWIRE_FILES lists {rel}, which the workshop does not have")
PY
echo "project checks pass"
