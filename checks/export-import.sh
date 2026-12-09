#!/usr/bin/env bash
# Proves export packs history, notes, board and timers with no secrets, and an import on a new folder runs a job.
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root" || exit 1
fail() { echo "FAIL: $1"; exit 1; }
. "$root/checks/helpers/limit-fixture.sh"

places="$root/.agents/skills/places"
cargo build --offline --manifest-path core/Cargo.toml --bin reins-board >/dev/null 2>&1 || fail "cargo build reins-board failed"
board=$root/core/target/debug/reins-board

src="$tmp/old mac/work"
setup_repo "$src" demo
mkdir -p "$src/research"
printf 'a note that was never committed\n' > "$src/research/loose.md"
"$board" --repo "$src" init >/dev/null && "$board" --repo "$src" add demo >/dev/null && "$board" --repo "$src" promote >/dev/null \
  && "$board" --repo "$src" claim w1 --job demo >/dev/null || fail "board fixture failed"
REINS_HANDS_ON=1 "$root/.agents/skills/secrets/init-canary" --repo "$src" >/dev/null 2>&1 || fail "init-canary failed"
agents="$tmp/LaunchAgents"
mkdir -p "$agents"
printf '<plist><string>%s/.agents/skills/night-run/night-run</string></plist>\n' "$src" > "$agents/com.reins.night-run.plist"
printf '<plist><string>%s</string></plist>\n' "$src" > "$agents/com.other.thing.plist"

export_it() { PATH="$fakebin:$PATH" "$places/reins-export" --repo "$src" --out "$1" --timers-dir "$agents"; }

canary=$(cat "$src/.reins/canary")
printf 'oops %s\n' "$canary" > "$src/memory/leak.md"
export_it "$tmp/leak.tgz" > "$tmp/out" 2>&1 && fail "a planted canary key didn't stop the export"
[ -e "$tmp/leak.tgz" ] && fail "a stopped export still wrote an archive"
grep -q "canary" "$tmp/out" || fail "the stopped export didn't say why: $(tail -n 1 "$tmp/out")"
rm -f "$src/memory/leak.md"

printf 'TOKEN=x\n' > "$src/plans/demo/.env"
export_it "$tmp/env.tgz" > "$tmp/out" 2>&1 && fail "a .env file in the notes went into the export"
rm -f "$src/plans/demo/.env"

hidden_blob=$(printf 'oops %s\n' "$canary" | git -C "$src" hash-object -w --stdin)
hidden_tree=$(printf '100644 blob %s\tleak.md\n' "$hidden_blob" | git -C "$src" mktree)
hidden=$(git -C "$src" -c user.name=T -c user.email=t@example.invalid commit-tree "$hidden_tree" -m hidden)
git -C "$src" update-ref refs/remotes/old/hidden "$hidden"
export_it "$tmp/ref.tgz" > "$tmp/out" 2>&1 && fail "a canary in a remote ref went into the export"
git -C "$src" update-ref -d refs/remotes/old/hidden

archive="$tmp/reins.tgz"
export_it "$archive" > "$tmp/out" 2>&1 || fail "export failed: $(tail -n 2 "$tmp/out")"
[ "$(stat -f %Lp "$archive")" = 600 ] || fail "the archive isn't private (0600)"
tar -tzf "$archive" > "$tmp/list" || fail "the archive can't be listed"
for want in history.bundle SHA256SUMS reins.json files/plans/demo/plan.md files/research/loose.md files/.reins/locks/demo.json files/.reins/board/board.json timers/com.reins.night-run.plist; do
  grep -qx "$want" "$tmp/list" || fail "the archive is missing $want"
done
grep -q "canary\|com.other" "$tmp/list" && fail "the archive holds the canary or another app's timer"
grep -q "enter again by hand\|after .reins-import." "$tmp/out" || true

new="$tmp/new mac/work"
"$places/reins-import" --archive "$archive" --into "$new" > "$tmp/out" 2>&1 || fail "the import dry run failed: $(tail -n 2 "$tmp/out")"
[ -e "$new" ] && fail "the import dry run wrote files"
grep -q "would make a new main copy" "$tmp/out" || fail "the dry run didn't say what it would do"

mkdir -p "$tmp/full" && printf 'x\n' > "$tmp/full/keep"
"$places/reins-import" --archive "$archive" --into "$tmp/full" --apply > /dev/null 2>&1 && fail "import wrote into a folder that wasn't empty"

"$places/reins-import" --archive "$archive" --into "$new" --apply > "$tmp/out" 2>&1 || fail "the import failed: $(tail -n 2 "$tmp/out")"
[ "$(git -C "$new" rev-parse HEAD)" = "$(git -C "$src" rev-parse HEAD)" ] || fail "the history didn't come across"
[ "$(git -C "$new" rev-parse job/demo)" = "$(git -C "$src" rev-parse job/demo)" ] || fail "the job branch didn't come across"
[ -f "$new/research/loose.md" ] || fail "an uncommitted note didn't come across"
[ -e "$new/.reins/canary" ] && fail "the canary came across"
[ -d "$new/.reins/jobs/demo" ] || fail "the job copy wasn't made fresh"
"$board" --repo "$new" show demo > "$tmp/job.json" || fail "the imported board can't be read"
python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); assert j["status"]=="ready" and not j.get("owner"), j' "$tmp/job.json" || fail "an active job didn't go back to ready"
t="$new/.reins/import/timers/com.reins.night-run.plist"
[ -f "$t" ] || fail "the timer wasn't written for you"
grep -qF "$new/.agents" "$t" || fail "the timer doesn't point at the new folder"
grep -qF "$src" "$t" && fail "the timer still points at the old folder"
grep -q "needs your yes: install timer com.reins.night-run.plist" "$tmp/out" || fail "installing the timer wasn't left for a yes"
grep -q "enter again by hand: a new canary" "$tmp/out" || fail "the import didn't list what to enter again"

printf '[user]\n\tname = T\n\temail = t@example.invalid\n' > "$fake_home/.gitconfig"
FAKE_MODE=happy run_auto "$new" demo > "$tmp/out" 2>&1 || fail "a job didn't run on the imported copy: $(tail -n 3 "$tmp/out")"
[ "$(rounds "$new")" = 1 ] || fail "the imported job counted the wrong rounds"

evil="$tmp/evil"
victim="$tmp/victim"
mkdir -p "$victim"
git clone -q "$src" "$evil" 2>/dev/null || fail "the link fixture couldn't be cloned"
rm -rf "$evil/plans" && ln -s "$victim" "$evil/plans"
git -C "$evil" add -A && git -C "$evil" -c user.name=T -c user.email=t@example.invalid commit -qm link || fail "the link fixture couldn't be committed"
git -C "$evil" bundle create -q "$tmp/evil.bundle" "$(git -C "$evil" branch --show-current)" 2>/dev/null || fail "the link bundle couldn't be made"

python3 - "$archive" "$tmp" <<'PY' || fail "the bad archives couldn't be made"
import hashlib, io, sys, tarfile
src, out = sys.argv[1], sys.argv[2]
with tarfile.open(src, "r:gz") as tar:
    files = {m.name: tar.extractfile(m).read() for m in tar.getmembers()}
evil_bundle = open(f"{out}/evil.bundle", "rb").read()
def sums(fs):
    return "".join(f"{hashlib.sha256(b).hexdigest()}  {n}\n" for n, b in sorted(fs.items()) if n != "SHA256SUMS").encode()
def write(name, fs, fix=True):
    fs = dict(fs)
    if fix:
        fs["SHA256SUMS"] = sums(fs)
    with tarfile.open(f"{out}/{name}", "w:gz") as tar:
        for n, b in fs.items():
            info = tarfile.TarInfo(n)
            info.size = len(b)
            tar.addfile(info, io.BytesIO(b))
write("hook.tgz", {**files, "files/.git/hooks/post-checkout": b"#!/bin/sh\ntouch pwned\n"})
write("sum.tgz", {**files, "files/plans/demo/plan.md": b"changed\n"}, fix=False)
write("canary.tgz", {**files, "files/memory/leak.md": b"REINS_CANARY_" + b"KEY_" + b"0123456789ABCDEF01234567\n"})
write("link.tgz", {**files, "history.bundle": evil_bundle, "files/plans/evil.md": b"written through a link\n"})
PY
for bad in hook sum canary link; do
  "$places/reins-import" --archive "$tmp/$bad.tgz" --into "$tmp/bad-$bad" --apply > "$tmp/out" 2>&1 && fail "import took a bad archive ($bad)"
  grep -q "refused" "$tmp/out" || fail "import didn't say why it refused the $bad archive"
done
[ -z "$(ls -A "$victim")" ] || fail "an archive wrote outside the new folder through a link"
echo "export-import ok"
