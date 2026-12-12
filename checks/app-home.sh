#!/usr/bin/env bash
# Proves the Home page in a real browser: one "What needs you" list, Write the plan, a failing plan that can't be approved, and Approve. Set REINS_SHOTS=<folder> to also save screenshots there.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$root/core/target/debug/reins-app"
modules=${REINS_NODE_MODULES:-$(npm root -g 2>/dev/null)}
[ -f "$modules/playwright/index.js" ] || fail "Playwright is not installed (looked in ${modules:-nowhere}); a human installs it"
command -v sandbox-exec >/dev/null 2>&1 || fail "sandbox-exec is missing, so the Captain cannot be walled in"

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo" "$tmp/home" "$tmp/fakebin"
git ls-files --cached --others --exclude-standard -z | tar --null -T - -cf - | tar -xf - -C "$repo"
printf "#!/usr/bin/env bash\nexit 1\n" > "$repo/checks/thing.sh"; chmod +x "$repo/checks/thing.sh"
git -C "$repo" init -q -b main 2>/dev/null
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name Tester
git -C "$repo" add -A
git -C "$repo" -c commit.gpgsign=false commit -q -m base
printf 'readme\n' > "$tmp/readme.expected"
cmp -s "$tmp/readme.expected" "$repo/README.md" || cp "$repo/README.md" "$tmp/readme.expected"

printf 'good\n' > "$tmp/mode"
printf '%s\n' "$(( $(date +%s) + 7200 ))" > "$tmp/epoch"
cat > "$tmp/plan-good.md" <<'MD'
# Plan: add a thing

## Ask

Add a thing.

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | The thing exists. | `checks/thing.sh` |

## Rules that always hold

- Nothing outside the project changes.

## TLA+ check

Not needed: one thing at a time.

## Steps

1. **Add it:** make the thing.

## Risk

Low. One small file.

## Areas it touches

The app folder.

## Needs your yes

- Merging.
MD
sed '/^## Needs your yes/,$d' "$tmp/plan-good.md" > "$tmp/plan-bad.md"

cat > "$tmp/fakebin/claude" <<SH
#!/bin/bash
mode=\$(cat "$tmp/mode")
id=\$(printf '%s' "\${!#}" | sed -n 's|.*plans/\([a-z0-9-]*\)/plan.md.*|\1|p' | head -n 1)
mkdir -p "plans/\$id"
case "\$mode" in
  slow) sleep 6; cat "$tmp/plan-good.md" > "plans/\$id/plan.md" ;;
  good) cat "$tmp/plan-good.md" > "plans/\$id/plan.md" ;;
  bad) cat "$tmp/plan-bad.md" > "plans/\$id/plan.md" ;;
esac
echo '{"type":"result","is_error":false,"result":"done"}'
SH
chmod +x "$tmp/fakebin/claude"

env -u REINS_HOME HOME="$tmp/home" PATH="$tmp/fakebin:$(dirname "$(command -v python3)"):/usr/bin:/bin" REINS_HANDS_ON=1 "$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s homenonce) >"$tmp/server.out" 2>"$tmp/server.err" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.err")"

cat > "$tmp/drive.js" <<'JS'
const fs = require('fs');
const { chromium } = require(process.argv[2] + '/playwright');
const [base, tmp, shots] = [process.argv[3], process.argv[4], process.argv[5] || ''];
const sleep = ms => new Promise(r => setTimeout(r, ms));
const call = async (method, p, body) => {
  const res = await fetch(base + p, { method, headers: { 'Content-Type': 'application/json', 'X-Reins-Nonce': 'homenonce', Origin: base }, body: body ? JSON.stringify(body) : undefined });
  return res.json();
};
const must = (cond, why) => { if (!cond) throw new Error(why); };
const mode = m => fs.writeFileSync(tmp + '/mode', m + '\n');
const ask = async text => (await call('POST', '/api/ask', { text })).id;
const settle = async id => {
  for (let i = 0; i < 1200; i++) {
    const p = (await call('GET', '/api/plans')).plans.find(x => x.id === id);
    const a = (await call('GET', '/api/asks')).asks.find(x => x.id === id);
    const c = (p || a || {}).captain;
    if (c && c.state !== 'writing') return;
    await sleep(100);
  }
  throw new Error('plan never finished: ' + id);
};
(async () => {
  const idle = await ask('Add a help page with the opening hours');
  const failedAsk = await ask('Add a dark mode switch to the settings page');
  const goodAsk = await ask('Add a search box to the shop page');
  const wish = await ask('Let customers save a wish list');
  mode('bad');
  await call('POST', `/api/asks/${failedAsk}/plan`, { tool: 'claude' });
  await settle(failedAsk);
  mode('good');
  await call('POST', `/api/asks/${goodAsk}/plan`, { tool: 'claude' });
  await settle(goodAsk);

  const browser = await chromium.launch();
  for (const [name, width, height] of [['1280', 1280, 900], ['390', 390, 844]]) {
    const page = await (await browser.newContext({ viewport: { width, height } })).newPage();
    await page.addInitScript(() => { window.__REINS_NONCE__ = 'homenonce'; });
    await page.goto(base);
    await page.waitForSelector('#needsList .need', { timeout: 45000 });
    await page.waitForTimeout(600);
    must((await page.locator('#askKind option').allInnerTexts()).join('|') === 'Code change|Design|Writing|Research|Posting|Video', name + ': the kind picker is wrong');
    must(await page.locator('#needsList .need').count() === (name === '1280' ? 4 : 3), name + ': wrong number of things waiting');
    must(await page.locator('#needsList button[data-write-plan]').count() === (name === '1280' ? 2 : 1), name + ': wrong number of asks offering Write the plan');
    const snap = async n => { if (shots) await page.screenshot({ path: `${shots}/${n}-${name}.png`, fullPage: true }); };
    await snap('home');
    const failedRow = page.locator('#needsList .need', { hasText: 'Needs your yes' });
    must(await failedRow.count() === 1, name + ': the failed plan should show its reason');
    must(await failedRow.locator('button[data-plan-mode="approve"]').isDisabled(), name + ': a failing plan can be approved');
    const failedText = await failedRow.innerText();
    must(!failedText.includes('##') && failedText.includes('missing part'), name + ': the check error shows raw markdown or is missing: ' + failedText.slice(0, 200));
    const tableFailed = page.locator(`#plansBody button[data-plan-id="${failedAsk}"][data-plan-mode="approve"]`);
    must(await tableFailed.count() === 1 && await tableFailed.isDisabled(), name + ': All plans lets a failing plan be approved');
    const tableGood = page.locator(`#plansBody button[data-plan-id="${goodAsk}"][data-plan-mode="approve"]`);
    must(name !== '1280' || (await tableGood.count() === 1 && await tableGood.isEnabled()), name + ': All plans cannot approve a good plan');
    await failedRow.scrollIntoViewIfNeeded();
    await snap('failed-plan');

    const target = name === '1280' ? idle : wish;
    mode('slow');
    await page.locator(`#needsList .need[data-need="${target}"]`).locator('button[data-write-plan]').click();
    await page.waitForSelector('#needsList :text("Writing the plan")', { timeout: 30000 });
    await snap('writing');
    await page.waitForSelector(`#needsList .need[data-need="${target}"]:has-text("A plan to read")`, { timeout: 120000 });

    const goodRow = page.locator(`#needsList .need[data-need="${name === '1280' ? goodAsk : idle}"]`);
    must(await goodRow.locator('button[data-plan-mode="approve"]').isEnabled(), name + ': a good plan cannot be approved');
    await goodRow.scrollIntoViewIfNeeded();
    await snap('approve');
    if (name === '1280') {
      await goodRow.locator('button[data-plan-mode="approve"]').click();
      await page.waitForFunction(id => !document.querySelector(`#needsList [data-need="${id}"]`), goodAsk, { timeout: 30000 });
      await snap('after-approve');
      const jobs = (await call('GET', '/api/jobs')).jobs;
      must(jobs.find(j => j.id === goodAsk).status === 'ready', 'the approved job is not ready');
    }
  }
  await browser.close();
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
JS
[ -n "${REINS_SHOTS:-}" ] && mkdir -p "$REINS_SHOTS"
out=$(node "$tmp/drive.js" "$modules" "http://127.0.0.1:$(cat "$tmp/port")" "$tmp" "${REINS_SHOTS:-}" 2>&1)
case "$out" in
  *FAIL*) echo "$out" | tail -n 1; exit 1 ;;
esac
echo "home checks pass"
