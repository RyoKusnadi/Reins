#!/usr/bin/env bash
# Proves video/check passes a good clip and fails short, long, wrong-size, black and mismatched-caption clips, and that no video enters git.
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }
check=.agents/skills/video/check
[ -x "$check" ] || fail "missing video/check"
export PATH=/opt/homebrew/bin:$PATH
command -v ffmpeg > /dev/null && command -v ffprobe > /dev/null || fail "ffmpeg and ffprobe must already be installed"
tmp=$(mktemp -d) && tmp=$(cd "$tmp" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
printf 'Open the board\nApprove the plan\nWatch the checks\n' > "$tmp/script.txt"
printf '1\n00:00:00,000 --> 00:00:05,000\nOpen the board\n\n2\n00:00:05,000 --> 00:00:10,000\nApprove the plan\n\n3\n00:00:10,000 --> 00:00:16,000\nWatch the checks\n' > "$tmp/good.srt"
printf '1\n00:00:00,000 --> 00:00:05,000\nOpen the board\n\n2\n00:00:05,000 --> 00:00:10,000\nSomething else\n\n3\n00:00:10,000 --> 00:00:16,000\nWatch the checks\n' > "$tmp/bad.srt"
clip() { # name seconds size source
  ffmpeg -v error -y -f lavfi -i "$4size=$3:rate=10" -t "$2" -pix_fmt yuv420p -c:v libx264 -preset ultrafast "$tmp/$1.mp4" || fail "could not make $1"
  [ "$1" = good ] || cp "$tmp/good.srt" "$tmp/$1.srt"
}
clip good 16 1280x720 testsrc=
clip short 5 1280x720 testsrc=
clip long 62 1280x720 testsrc=
clip small 16 640x360 testsrc=
clip black 16 1280x720 "color=c=black:"
clip captions 16 1280x720 testsrc=
cp "$tmp/bad.srt" "$tmp/captions.srt"

run() { "$check" "$tmp/$1.mp4" --script "$tmp/script.txt" > "$tmp/out" 2>&1; }
run good || fail "the good clip failed: $(tail -1 "$tmp/out")"
for bad in short long small black captions; do
  run $bad && fail "the $bad clip passed"
done
run short; rg -q "short" "$tmp/out" || fail "short clip failed for the wrong reason: $(tail -1 "$tmp/out")"
run long; rg -q "long" "$tmp/out" || fail "long clip failed for the wrong reason: $(tail -1 "$tmp/out")"
run small; rg -q "1280x720" "$tmp/out" || fail "small clip failed for the wrong reason: $(tail -1 "$tmp/out")"
run black; rg -q "blank" "$tmp/out" || fail "black clip failed for the wrong reason: $(tail -1 "$tmp/out")"
run captions; rg -q "caption" "$tmp/out" || fail "caption mismatch failed for the wrong reason: $(tail -1 "$tmp/out")"

guard=.agents/skills/video/git-guard
[ -x "$guard" ] || fail "missing video/git-guard"
repo=$tmp/repo
git init -q -b main "$repo" || fail "could not make a temp repo"
printf 'videos/\n' > "$repo/.gitignore"
mkdir "$repo/videos"
cp "$tmp/good.mp4" "$repo/videos/demo.mp4"
"$guard" "$repo" > /dev/null || fail "guard failed with an ignored video"
git -C "$repo" add -f videos/demo.mp4
"$guard" "$repo" > "$tmp/out" 2>&1 && fail "guard passed with a staged video"
git -C "$repo" rm -q --cached videos/demo.mp4
cp "$tmp/good.mp4" "$repo/stray.mp4"
"$guard" "$repo" > "$tmp/out" 2>&1 && fail "guard passed with an untracked video"
rm "$repo/stray.mp4"
mkdir -p "$repo/docs/videos"
printf 'notes\n' > "$repo/docs/videos/notes.md"
"$guard" "$repo" > "$tmp/out" 2>&1 || fail "guard false alarm on docs/videos/notes.md: $(tail -1 "$tmp/out")"
git -C "$repo" add -f docs/videos/notes.md
"$guard" "$repo" > "$tmp/out" 2>&1 || fail "guard false alarm on a tracked docs/videos/ note: $(tail -1 "$tmp/out")"
git -C "$repo" rm -q --cached docs/videos/notes.md
printf '' > "$repo/.gitignore"
printf 'x\n' > "$repo/videos/notes.txt"
"$guard" "$repo" > "$tmp/out" 2>&1 && fail "guard passed with a file in top-level videos/"
rm "$repo/videos/notes.txt" "$repo/videos/demo.mp4"
printf 'videos/\n' > "$repo/.gitignore"
rg -qx 'videos/' .gitignore || fail "videos/ is not in .gitignore"
"$guard" . > "$tmp/out" 2>&1 || fail "this repo shows a video file: $(tail -1 "$tmp/out")"

mkdir -p "$tmp/mods/playwright"
cat > "$tmp/mods/playwright/index.js" <<'JS'
const fs = require('fs');
const seen = { clicks: 0 };
const page = {
  goto: async (u) => { seen.url = u; },
  locator: () => ({ first: () => ({ count: async () => 1, click: async () => { seen.clicks++; } }) }),
  waitForTimeout: async (ms) => { seen.wait = ms; },
};
const ctx = { newPage: async () => page, close: async () => {} };
exports.chromium = { launch: async () => ({
  newContext: async (o) => { seen.dir = o.recordVideo.dir; return ctx; },
  close: async () => { fs.writeFileSync(process.env.FAKE_SEEN, JSON.stringify(seen)); },
}) };
JS
python3 - "$(dirname "$guard")/record" "$tmp" <<'PY' || fail "record's driver passed the wrong values to Playwright"
import importlib.machinery, importlib.util, json, os, subprocess, sys
path, tmp = sys.argv[1], sys.argv[2]
loader = importlib.machinery.SourceFileLoader("record", path)
spec = importlib.util.spec_from_loader("record", loader)
record = importlib.util.module_from_spec(spec)
loader.exec_module(record)
os.environ["FAKE_SEEN"] = f"{tmp}/seen.json"
res = subprocess.run(["node", "-e", record.DRIVER, "--", f"{tmp}/mods", "http://127.0.0.1:9/", f"{tmp}/raw", "0.01", "one", "two"], capture_output=True, text=True, timeout=10)
assert res.returncode == 0, res.stderr[-300:]
seen = json.load(open(f"{tmp}/seen.json"))
assert seen == {"clicks": 2, "url": "http://127.0.0.1:9/", "dir": f"{tmp}/raw", "wait": 10}, seen
PY
echo "video ok"
