#!/usr/bin/env bash
# Proves the page fires no POST at all while the demo is the active project (Playwright with a request listener).
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$root/core/target/debug/reins-app"
modules=${REINS_NODE_MODULES:-$(npm root -g 2>/dev/null)}
[ -f "$modules/playwright/index.js" ] || fail "Playwright is not installed (looked in ${modules:-nowhere}); a human installs it"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/repo" "$tmp/home"
git -C "$tmp/repo" init -q -b main
git -C "$tmp/repo" config user.email t@example.com
git -C "$tmp/repo" config user.name Tester
printf 'x\n' > "$tmp/repo/README.md"
git -C "$tmp/repo" add -A
git -C "$tmp/repo" -c commit.gpgsign=false commit -q -m base

env -u REINS_HOME -u REINS_HANDS_ON HOME="$tmp/home" "$bin" --repo "$tmp/repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s demononce) >"$tmp/server.out" 2>"$tmp/server.err" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.err")"

cat > "$tmp/drive.js" <<'JS'
const { chromium } = require(process.argv[2] + '/playwright');
const base = 'http://127.0.0.1:' + process.argv[3] + '/';
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  const posts = [];
  page.on('request', r => { if (r.method() !== 'GET' && r.method() !== 'HEAD') posts.push(r.method() + ' ' + r.url()); });
  await page.addInitScript(() => { window.__REINS_NONCE__ = 'demononce'; });
  await page.goto(base);
  await page.waitForFunction(() => typeof project !== 'undefined' && project.demo === true);
  const views = ['plans', 'jobs', 'brief', 'recipes', 'howworks', 'lessons', 'checks', 'rules', 'health', 'usage', 'projects', 'start'];
  for (const v of views) {
    await page.evaluate(v => showView(v), v);
    await page.waitForTimeout(150);
    const buttons = await page.$$('#tab-' + v + ' button:not([disabled])');
    for (const b of buttons) {
      if (!(await b.isVisible())) continue;
      const act = await b.getAttribute('data-act');
      if (act === 'addPreview' || act === 'addGo') continue;
      await b.click({ timeout: 1000 }).catch(() => {});
      await page.keyboard.press('Escape');
      await page.waitForTimeout(40);
      if (!(await page.evaluate(() => project.demo))) { console.log('the demo was left by a click in ' + v); process.exit(1); }
    }
  }
  await page.evaluate(() => showView('start'));
  await page.click('[data-act="checkAgain"]').catch(() => {});
  await page.waitForTimeout(500);
  const blocked = await page.evaluate(async () => {
    const out = [];
    for (const [p, o] of [['/api/ask', {}], ['/api/setup/checks', { root: true }], ['/api/projects/add', { root: true }], ['/api/jobs/promote', {}], ['/api/jobs/x/enqueue', {}], ['/api/jobs/x/reset', {}], ['/api/jobs/x/drop', {}], ['/api/jobs/x/merge', {}]]) {
      try { await post(p, {}, o); out.push('went through ' + p); } catch (e) { out.push(e.message); }
    }
    return out;
  });
  await browser.close();
  if (blocked.some(m => m !== 'The demo never changes anything')) { console.log('post() in demo gave ' + JSON.stringify(blocked)); process.exit(1); }
  if (posts.length) { console.log('requests fired in the demo: ' + posts.join(', ')); process.exit(1); }
  console.log('ok');
})().catch(e => { console.log('driver failed: ' + e.message.split('\n')[0]); process.exit(1); });
JS
out=$(node "$tmp/drive.js" "$modules" "$(cat "$tmp/port")" 2>&1) || fail "$(printf '%s' "$out" | tail -n 1)"
echo "the demo fires no POST"
