#!/usr/bin/env bash
# Proves a translated plan must keep the English plan's sections and backtick spans, only plan.md is locked, and the app shows both.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
tmp=$(mktemp -d)
server_pid=""
stop_server() { [ -n "$server_pid" ] && { kill "$server_pid"; wait "$server_pid"; } 2>/dev/null; server_pid=""; }
trap 'stop_server; rm -rf "$tmp"' EXIT

check_plan="$root/.agents/skills/captain/check-plan"
repo="$tmp/repo"
plan_dir="$repo/plans/demo"
mkdir -p "$plan_dir" "$repo/.reins/lang"
cat > "$plan_dir/plan.md" <<'EOF'
# Demo

## Ask

Add a `--dry-run` flag to the export.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | `export --dry-run` writes nothing. | `checks/demo.sh` |

## Rules that always hold

Nothing is written in a dry run.

## TLA+ check

Not needed.

## Steps

1. Add the flag.

## Risk

Low. One flag.

## Areas it touches

- `tools/`

## Needs your yes

Nothing.
EOF
python3 - "$plan_dir/plan.md" "$plan_dir/plan.id.md" <<'PY'
import sys
words = {"## Ask": "## Permintaan", "## Done": "## Selesai", "## Rules that always hold": "## Aturan yang selalu berlaku",
         "## TLA+ check": "## Cek TLA+", "## Steps": "## Langkah", "## Risk": "## Risiko",
         "## Areas it touches": "## Bagian yang disentuh", "## Needs your yes": "## Perlu persetujuan Anda",
         "Add a ": "Tambahkan opsi ", " flag to the export.": " ke ekspor.", "Low. One flag.": "Rendah. Satu opsi."}
text = open(sys.argv[1], encoding="utf-8").read()
for en, idn in words.items():
    text = text.replace(en, idn)
open(sys.argv[2], "w", encoding="utf-8").write(text)
PY

"$check_plan" "$plan_dir/plan.md" > "$tmp/out" || fail "a good translation failed check-plan: $(cat "$tmp/out")"
"$check_plan" "$plan_dir/plan.id.md" > "$tmp/out" || fail "a good translation failed when checked by itself: $(cat "$tmp/out")"

cp "$plan_dir/plan.id.md" "$tmp/good.md"
sed -i '' 's/`checks\/demo.sh`/checks demo/' "$plan_dir/plan.id.md"
"$check_plan" "$plan_dir/plan.md" > "$tmp/out" && fail "a translation that dropped a backtick span passed"
grep -q "plan.id.md: missing the span \`checks/demo.sh\`" "$tmp/out" || fail "check-plan didn't name the missing span: $(head -n 1 "$tmp/out")"

cp "$tmp/good.md" "$plan_dir/plan.id.md"
python3 - "$plan_dir/plan.id.md" <<'PY'
import sys
p = sys.argv[1]
text = open(p, encoding="utf-8").read()
open(p, "w", encoding="utf-8").write(text.replace("## Perlu persetujuan Anda\n\nNothing.\n", ""))
PY
"$check_plan" "$plan_dir/plan.md" > "$tmp/out" && fail "a translation that dropped a section passed"
grep -q "plan.id.md: it has 7 sections; plan.md has 8" "$tmp/out" || fail "check-plan didn't count the sections: $(head -n 1 "$tmp/out")"
cp "$tmp/good.md" "$plan_dir/plan.id.md"

lock="$root/.agents/skills/gates/lock-job"
git -C "$repo" init -q && git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
REINS_HANDS_ON=1 REINS_MAIN="$repo" "$lock" --repo "$repo" --job demo "$plan_dir/plan.id.md" > "$tmp/out" 2>&1 \
  && fail "lock-job locked a translation"
grep -q "only plan.md is locked" "$tmp/out" || fail "lock-job didn't say only plan.md is locked: $(tail -n 1 "$tmp/out")"

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
printf '{"language": {"plans": "id", "app": "id"}}\n' > "$repo/.reins/settings.json"
printf '{"Yes": "Ya", "Plans": "Rencana"}\n' > "$repo/.reins/lang/app-id.json"
"$root/core/target/debug/reins-app" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s testnonce123) \
  --quota-file "$tmp/quota.json" >"$tmp/server.out" 2>&1 &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.out")"

python3 - "$(cat "$tmp/port")" "$repo" <<'PY' || fail "the app didn't show the plan next to its translation"
import http.client, json, pathlib, sys
port, repo = int(sys.argv[1]), pathlib.Path(sys.argv[2])
def get(path):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    conn.request("GET", path, headers={"X-Reins-Nonce": "testnonce123"})
    resp = conn.getresponse()
    body = resp.read()
    assert resp.status == 200, (path, resp.status, body[:200])
    return body
plan = next(p for p in json.loads(get("/api/plans"))["plans"] if p["id"] == "demo")
assert plan["ask"].startswith("Add a"), plan
tr = plan.get("translation") or {}
assert tr.get("lang") == "id" and tr.get("ask", "").startswith("Tambahkan opsi"), plan
assert tr.get("risk") == "Rendah. Satu opsi.", tr
lang = json.loads(get("/api/lang"))
assert lang["lang"] == "id" and lang["words"]["Yes"] == "Ya", lang
html = get("/").decode()
assert "class=\"side\"" in html and "loadWords()" in html, "the page has no side-by-side card or word loader"
(repo / ".reins/settings.json").write_text('{"language": {"plans": "../x"}}')
plan = next(p for p in json.loads(get("/api/plans"))["plans"] if p["id"] == "demo")
assert "translation" not in plan, plan
assert json.loads(get("/api/lang"))["lang"] is None
PY
stop_server
echo "language ok"
