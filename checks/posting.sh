#!/usr/bin/env bash
# Proves posting/send runs only the set command, only on an approved exact hash, never at night, never a video or a key.
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }
preview=.agents/skills/posting/preview
send=.agents/skills/posting/send
sendabs=$PWD/$send
[ -x "$preview" ] && [ -x "$send" ] || fail "missing posting/preview or posting/send"
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
export REINS_MAIN=$tmp
mkdir -p "$tmp/.reins/state/posts" "$tmp/memory" "$tmp/videos"
printf '#!/usr/bin/env bash\ncat > "%s/sent.txt"\necho x >> "%s/count"\n' "$tmp" "$tmp" > "$tmp/fake-target"
chmod +x "$tmp/fake-target"
printf '{"posting": {"targets": {"demo": {"command": ["%s/fake-target"]}}}}\n' "$tmp" > "$tmp/.reins/settings.json"
printf 'Hello from the workshop\n' > "$tmp/note.txt"
printf 'frames\n' > "$tmp/videos/clip.mp4"
printf 'token AKIA%s\n' ABCDEFGHIJKLMNOP > "$tmp/leaky.txt"
approve() { printf '%s\n' "$1" > "$tmp/.reins/state/posts/$1.approved"; }
sends() { wc -l < "$tmp/count" 2> /dev/null | tr -d ' ' || echo 0; }

"$preview" "$tmp/note.txt" --to nowhere > "$tmp/out" 2>&1 && fail "preview accepted an unknown target"
"$preview" "$tmp/videos/clip.mp4" --to demo > "$tmp/out" 2>&1 && fail "preview accepted a videos/ item"
"$preview" "$tmp/leaky.txt" --to demo > "$tmp/out" 2>&1 && fail "preview accepted a file with a key"
hash=$("$preview" "$tmp/note.txt" --to demo | tail -1) || fail "preview failed on a good item"
[ ${#hash} -eq 64 ] || fail "preview did not end with a sha256 hash: $hash"
[ -s "$tmp/.reins/state/posts/$hash.preview" ] || fail "preview stored nothing"
[ "$(shasum -a 256 < "$tmp/.reins/state/posts/$hash.preview" | cut -d' ' -f1)" = "$hash" ] || fail "hash is not the sha256 of the preview"
rg -q "demo" "$tmp/.reins/state/posts/$hash.preview" || fail "preview does not say where it goes"

"$send" "$hash" > "$tmp/out" 2>&1 && fail "send ran without approval"
[ ! -e "$tmp/sent.txt" ] || fail "target ran without approval"
other=$(printf 'other' | shasum -a 256 | cut -d' ' -f1)
approve "$other"
"$send" "$hash" > "$tmp/out" 2>&1 && fail "send ran with an approval for a different hash"
printf '%s\n' "$other" > "$tmp/.reins/state/posts/$hash.approved"
"$send" "$hash" > "$tmp/out" 2>&1 && fail "send ran with an approval file holding a different hash"

approve "$hash"
REINS_NIGHT=1 "$send" "$hash" > "$tmp/out" 2>&1 && fail "send ran in a night run"
REINS_SB_TAG=x "$send" "$hash" > "$tmp/out" 2>&1 && fail "send ran inside the unattended sandbox"
[ ! -e "$tmp/sent.txt" ] || fail "target ran at night"

printf 'Changed\n' >> "$tmp/.reins/state/posts/$hash.preview"
"$send" "$hash" > "$tmp/out" 2>&1 && fail "send ran after the preview changed"
[ ! -e "$tmp/sent.txt" ] || fail "target ran on a changed preview"

hash=$("$preview" "$tmp/note.txt" --to demo | tail -1)
approve "$hash"
"$send" "$hash" > "$tmp/out" 2>&1 || fail "a valid approval did not send: $(tail -1 "$tmp/out")"
rg -q "Hello from the workshop" "$tmp/sent.txt" || fail "target did not get the preview text"
[ "$(sends)" = 1 ] || fail "target did not run exactly once"
rg -q "demo.*$hash.*sent" "$tmp/memory/posts.md" || fail "no log line in memory/posts.md"
"$send" "$hash" > "$tmp/out" 2>&1 && fail "one approval sent twice"
[ "$(sends)" = 1 ] || fail "second send ran the target again"

ln -s videos/clip.mp4 "$tmp/note-link.txt"
"$preview" "$tmp/note-link.txt" --to demo > "$tmp/out" 2>&1 && fail "preview accepted a symlink to a video"
printf '\000\000\000\030ftypmp42 just text\n' > "$tmp/magic.txt"
"$preview" "$tmp/magic.txt" --to demo > "$tmp/out" 2>&1 && fail "preview accepted a file with an MP4 magic number"
printf '\032\105\337\243webm' > "$tmp/magic2.txt"
"$preview" "$tmp/magic2.txt" --to demo > "$tmp/out" 2>&1 && fail "preview accepted a file with a WebM magic number"
printf 'To: demo\nItem: note-link.txt\n---\nplain\n' > "$tmp/crafted"
crafted=$(shasum -a 256 < "$tmp/crafted" | cut -d' ' -f1)
cp "$tmp/crafted" "$tmp/.reins/state/posts/$crafted.preview"
approve "$crafted"
(cd "$tmp" && "$sendabs" "$crafted" > "$tmp/out" 2>&1) && fail "send ran an item that resolves into videos/"
[ "$(sends)" = 1 ] || fail "target ran for a video item"

printf 'To: demo\nItem: ok.txt\n---\ntoken AKIA%s\n' ABCDEFGHIJKLMNOP > "$tmp/crafted2"
leak=$(shasum -a 256 < "$tmp/crafted2" | cut -d' ' -f1)
cp "$tmp/crafted2" "$tmp/.reins/state/posts/$leak.preview"
approve "$leak"
"$send" "$leak" > "$tmp/out" 2>&1 && fail "send ran a preview with a key"
printf 'garbage\n' > "$tmp/crafted3"
bad=$(shasum -a 256 < "$tmp/crafted3" | cut -d' ' -f1)
cp "$tmp/crafted3" "$tmp/.reins/state/posts/$bad.preview"
approve "$bad"
"$send" "$bad" > "$tmp/out" 2>&1 && fail "send ran a malformed preview"
"$send" "$other" > "$tmp/out" 2>&1 && fail "send ran with no preview"
for h in "$leak" "$bad" "$crafted" "$other"; do
  rg -q "$h \| refused" "$tmp/memory/posts.md" || fail "refused attempt $h not logged"
done
rg -q "demo \| $hash \| sent" "$tmp/memory/posts.md" || fail "sent line has the wrong shape"
rg -q "AKIA|Hello from" "$tmp/memory/posts.md" && fail "the log holds post content"
rg -c "no approval" "$tmp/memory/posts.md" > /dev/null || fail "missing-approval refusal not logged"
rg -q "night" "$tmp/memory/posts.md" || fail "night refusal not logged"
rm -f "$tmp/.reins/state/posts/$hash.approved"

"$preview" "$tmp/note.txt" --to demo > /dev/null || fail "second preview of the same text failed"
approve "$hash"
"$send" "$hash" > "$tmp/out" 2>&1 || fail "a new approval for an already sent hash did not send: $(tail -1 "$tmp/out")"
[ "$(sends)" = 2 ] || fail "re-approval did not send exactly once more"
"$send" "$hash" > "$tmp/out" 2>&1 && fail "re-approval sent twice"
[ "$(sends)" = 2 ] || fail "second send after re-approval ran the target"
echo "posting ok"
