#!/usr/bin/env bash
# Proves the Home page in a real browser: one "What needs you" list, Write the plan, a failing plan that can't be approved, and Approve. Set REINS_SHOTS=<folder> to also save screenshots there.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$PWD
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bins >/dev/null 2>&1 || fail "cargo build reins-app failed"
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
const { execFileSync } = require('child_process');
async function e1Screens(browser, tmp, shots) {
  const repo = tmp + '/repo', board = process.argv[6];
  const sha = execFileSync('git', ['-C', repo, 'rev-parse', 'HEAD']).toString().trim();
  const b = (...a) => execFileSync(board, ['--repo', repo, ...a]).toString();
  const stopped = (id, sign, reason) => {
    b('add', id, '--risk', 'low', '--areas', id + '.txt');
    b('transition', id, 'parked');
    fs.mkdirSync(repo + '/.reins/state', { recursive: true });
    fs.writeFileSync(`${repo}/.reins/state/${id}.json`, JSON.stringify({ status: `stopped (sign ${sign})`, reason, stop_kind: Number(sign), humans_only: sign === '3' }));
    fs.mkdirSync(`${repo}/plans/${id}`, { recursive: true });
    fs.writeFileSync(`${repo}/plans/${id}/report.md`, `# Report\n\nRound 3 still failed on this job.\n`);
  };
  stopped('stuck-two', '2', 'Stuck: reached round cap');
  stopped('plan-broke', '1', 'The plan no longer fits the files');
  stopped('wants-hooks', '3', 'This changes the tripwires folder');
  b('add', 'held-one', '--risk', 'low', '--areas', 'held.txt');
  b('transition', 'held-one', 'verified', '--commit', sha);
  const git = (...a) => execFileSync('git', ['-C', repo, ...a]).toString().trim();
  git('checkout', '-q', '-b', 'job/in-line');
  fs.writeFileSync(repo + '/line.txt', 'work\n');
  git('add', 'line.txt');
  git('-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'line work');
  const lineSha = git('rev-parse', 'HEAD');
  git('checkout', '-q', 'main');
  b('add', 'in-line', '--risk', 'low', '--areas', 'line.txt');
  b('transition', 'in-line', 'verified', '--commit', lineSha);
  b('enqueue', 'in-line', '--commit', lineSha);
  b('add', 'running-one', '--risk', 'low', '--areas', 'running.txt');
  b('transition', 'running-one', 'claimed');
  fs.writeFileSync(`${repo}/.reins/state/running-one.json`, JSON.stringify({ status: 'active', rounds: 2, caps: { max_rounds: 3 } }));
  const beat = (stage, secondsAgo) => {
    fs.mkdirSync(`${repo}/.reins/runtime/running-one`, { recursive: true });
    fs.writeFileSync(`${repo}/.reins/runtime/running-one/heartbeat.json`, JSON.stringify({ job: 'running-one', stage, round: 2, tokens: 5, updated_at: new Date(Date.now() - secondsAgo * 1000).toISOString().replace('Z', '+00:00') }));
  };
  b('add', 'wait-shared', '--risk', 'low', '--areas', 'held.txt,line.txt,running.txt');
  beat('proving', 20);
  fs.writeFileSync(`${repo}/.reins/runtime/running-one/last.log`, 'ran 4 checks\nFAIL cart-total: expected 3\n');
  for (const [name, width, height] of [['1280', 1280, 900], ['390', 390, 844]]) {
    const page = await (await browser.newContext({ viewport: { width, height } })).newPage();
    await page.addInitScript(() => { window.__REINS_NONCE__ = 'homenonce'; });
    await page.goto(base);
    await page.waitForSelector('#needsList .stopbox', { timeout: 20000 });
    await page.waitForTimeout(500);
    const snap = async n => {
      if (!shots) return;
      await page.waitForFunction(() => !document.getElementById('toast').textContent && document.querySelectorAll('.scrim').length === 0, null, { timeout: 8000 }).catch(() => { throw new Error(`${name}: a toast or a dim overlay is still on screen for ${n}`); });
      await page.mouse.move(0, 0);
      await page.waitForTimeout(300);
      const hovered = await page.evaluate(() => document.querySelectorAll('tr:hover, .need:hover, button:hover').length);
      must(hovered === 0, `${name}: the mouse is still over ${hovered} elements, which dims or lights them in the screenshot ${n}`);
      await page.screenshot({ path: `${shots}/${n}-${name}.png`, fullPage: true });
    };
    const fitCheck = async (where, scope, wantControls = 1, wantCells = 1) => {
      const bad = await page.evaluate(({ sc, wantControls, wantCells }) => {
        const out = [], w = window.innerWidth;
        if (document.documentElement.scrollWidth > w) out.push(`page is ${document.documentElement.scrollWidth - w}px wider than the screen`);
        const seen = (q) => [...document.querySelectorAll(q)].filter(e => e.getClientRects().length).length;
        const controls = seen(`${sc} button, ${sc} .tag, ${sc} .linkbtn`), cells = seen(`${sc} td, ${sc} .need-text, ${sc} .stopbox`);
        if (controls < wantControls) out.push(`only ${controls} visible buttons or tags in ${sc}, wanted ${wantControls}`);
        if (cells < wantCells) out.push(`only ${cells} visible cells in ${sc}, wanted ${wantCells}`);
        for (const el of document.querySelectorAll(`${sc} button, ${sc} .tag, ${sc} .linkbtn`)) {
          if (!el.getClientRects().length) continue;
          const r = el.getBoundingClientRect();
          if (r.left < -0.5 || r.right > w + 0.5) out.push(`"${el.innerText.trim().slice(0, 30)}" leaves the screen (${Math.round(r.left)}..${Math.round(r.right)})`);
          if (el.scrollWidth > el.clientWidth + 1 && getComputedStyle(el).overflow !== 'visible') out.push(`"${el.innerText.trim().slice(0, 30)}" is clipped`);
        }
        for (const el of document.querySelectorAll(`${sc} td, ${sc} .need-text, ${sc} .stopbox`)) {
          if (!el.getClientRects().length) continue;
          const r = el.getBoundingClientRect();
          if (r.right > w + 0.5) out.push(`a cell leaves the screen (${Math.round(r.right)})`);
        }
        return out;
      }, { sc: scope, wantControls, wantCells });
      must(bad.length === 0, `${name} ${where}: ${bad.slice(0, 3).join('; ')}`);
    };
    const card = id => page.locator(`#needsList .need[data-need="${id}"]`);
    for (const [id, sign] of [['stuck-two', '2'], ['plan-broke', '1'], ['wants-hooks', '3']]) {
      const c = card(id);
      must(await c.count() === 1, `${name}: Home has no stop card for ${id}`);
      must(await c.locator(`[data-stop-sign="${sign}"]`).innerText().then(t => t.trim() === { '1': 'Plan changed (sign 1)', '2': 'Stuck (sign 2)', '3': 'Needs you (sign 3)' }[sign]), `${name}: ${id} shows the wrong stop sign number`);
      const acts = (await c.locator('button[data-stop-act]').allInnerTexts()).join('|');
      const want = sign === '3' ? 'Change the plan|Drop job' : 'Change the plan|Try again|Drop job';
      must(acts === want, `${name}: ${id} stop actions are "${acts}"`);
      must((await c.locator('button.btn[data-stop-act]').allInnerTexts()).join() === 'Change the plan', `${name}: the primary button on ${id} is not the safe one`);
      must(await c.locator('.need-act button', { hasText: 'Look' }).count() === 0, `${name}: ${id} still has a Look button that wraps`);
      const tops = await c.locator('button[data-stop-act]').evaluateAll(els => els.map(e => Math.round(e.getBoundingClientRect().top)));
      must(name === '390' || new Set(tops).size === 1, `${name}: the stop actions of ${id} are not in one row`);
      must(await c.locator('button.linkbtn[data-job-id]').count() === 1, `${name}: the title of ${id} does not open the job`);
    }
    must((await card('stuck-two').innerText()).includes('Round 3 still failed'), name + ': the stop report is not shown');
    must(await card('stuck-two').locator('.only-you').count() === 0, name + ': sign 2 shows "Only you can do this"');
    const only = card('wants-hooks').locator('.only-you');
    must(await only.count() === 1 && (await only.innerText()).includes('Only you can do this') && (await only.innerText()).includes('This changes the safety scripts. Only you can approve it.') && (await only.innerText()).includes('cd ') && (await only.innerText()).includes('REINS_HANDS_ON=1 claude'), name + ': sign 3 lacks the "Only you can do this" card');
    const stuckBox = await card('stuck-two').locator('.stopbox').innerText();
    must((stuckBox.match(/stuck/gi) || []).length === 1, `${name}: the stop card says "stuck" ${(stuckBox.match(/stuck/gi) || []).length} times: ${stuckBox.slice(0, 80)}`);
    must(!/It got stuck/.test(stuckBox), name + ': the stop card still says "It got stuck"');
    const brokeBox = await card('plan-broke').locator('.stopbox').innerText();
    must(brokeBox.includes('The plan changed after it was approved') && brokeBox.includes('The plan no longer fits the files'), `${name}: the sign 1 card lost its explanation or its reason: ${brokeBox.slice(0, 160)}`);
    must(!/^#/m.test(stuckBox) && /^Report$/m.test(stuckBox), `${name}: the stop report shows a raw heading mark: ${stuckBox.slice(0, 120)}`);
    const noteLook = await card('stuck-two').locator('.stop-note').evaluate(n => { const m = document.createElement('span'); m.className = 'muted'; document.body.appendChild(m); const out = { note: getComputedStyle(n).color, muted: getComputedStyle(m).color, size: getComputedStyle(n).fontSize }; m.remove(); return out; });
    must(noteLook.note === noteLook.muted && parseFloat(noteLook.size) <= 12, `${name}: the "Starts the planner" note is not muted (${noteLook.note} ${noteLook.size}, muted is ${noteLook.muted})`);
    await fitCheck('Home stop cards', '#needsList');
    must(await page.locator('#needsList .stopbox button[data-stop-act="change"]').first().innerText().then(t => t.trim() === 'Change the plan'), name + ': the change button is not plain');
    must((await card('stuck-two').locator('.stop-note').innerText()).includes('Starts the planner'), name + ': the planner note is missing');
    await snap('stop-cards');

    await page.locator('#needsList .need[data-need="stuck-two"] button.linkbtn[data-job-id]').click();
    await page.waitForSelector('#jobStop', { timeout: 10000 });
    const banner = page.locator('#jobStop');
    must((await banner.locator('[data-stop-sign]').innerText()).trim() === 'Stuck (sign 2)', name + ': the parked banner has the wrong sign');
    must((await banner.locator('button[data-stop-act]').allInnerTexts()).join('|') === 'Change the plan|Try again|Drop job', name + ': the parked banner actions are wrong');
    const bannerText = await banner.innerText();
    must((bannerText.match(/stuck/gi) || []).length === 1 && !/^#/m.test(bannerText), `${name}: the parked banner repeats "stuck" or shows a heading mark: ${bannerText.slice(0, 120)}`);
    must(!(await page.evaluate(() => document.body.innerText)).includes('Nothing was written down'), name + ': a finished step still shows the filler sentence');
    await snap('parked-banner');

    await page.evaluate(() => showView('jobs'));
    await page.waitForSelector('#mergingBody [data-merge-row]', { timeout: 10000 });
    const lane = page.locator('#mergingLane');
    must(await lane.locator('[data-merge-row="in-line"]').innerText().then(t => t.includes('Next in line')), name + ': the Merging lane does not show the queued job');
    must(await lane.locator('[data-merge-row="held-one"] button[data-enqueue-job]').count() === 1, name + ': the Merging lane has no Add to the line button');
    must((await lane.locator('[data-merge-row="held-one"] button[data-enqueue-job]').innerText()).trim() === 'Add to the merge queue', name + ': the Merging lane button is not plain');
    must(!(await lane.innerText()).includes('join the line'), name + ': the Merging lane still says "join the line"');
    await fitCheck('Jobs board', '#tab-jobs');
    must(await page.evaluate(() => [...document.querySelectorAll('#jobsBody .linkbtn')].every(b => b.getBoundingClientRect().height < 48)), name + ': a job name on the Jobs board wraps over several lines');
    must(await page.evaluate(() => [...document.querySelectorAll('#jobsBody tr')].every(r => r.getBoundingClientRect().height < 220)), name + ': a Jobs row is taller than a card');
    const waitLines = await page.locator('#jobsBody tr', { hasText: 'wait-shared' }).locator('[data-waiting]').allInnerTexts();
    must(waitLines.length === 1 && waitLines[0].trim() === 'Shares files with held-one, in-line and running-one', `${name}: the waiting lines for wait-shared are ${JSON.stringify(waitLines)}`);
    const pair = await page.evaluate(() => { const td = [...document.querySelectorAll('#jobsBody td.num')].find(t => t.querySelector('[data-ready-id]') && t.querySelector('[data-park-id]')); if (!td) return null; const a = td.querySelector('[data-ready-id]').getBoundingClientRect(), b = td.querySelector('[data-park-id]').getBoundingClientRect(); return { sameRow: Math.abs(a.top - b.top) < 2, gap: Math.round(b.left - a.right) }; });
    must(pair && pair.sameRow && pair.gap >= 6, `${name}: the Ready and Park buttons are not side by side with a gap: ${JSON.stringify(pair)}`);
    const lowerLines =await page.evaluate(() => [...document.querySelectorAll('#jobsBody td > .muted')].map(e => e.innerText.trim()).filter(t => /^[a-z]/.test(t)));
    must(lowerLines.length === 0, `${name}: Jobs board lines start with a small letter: ${lowerLines.join(' | ')}`);
    await snap('merging-lane');
    const chip = (await page.locator('#healthChip').innerText()).trim();
    must(!/Idle/.test(chip) && /need/.test(chip), name + ': the header chip says "' + chip + '" while jobs are stopped');
    const jobCards = await page.evaluate(() => document.querySelectorAll('#needsList .need').length);
    must(Number((await page.locator('#countPlans').innerText()).trim()) === jobCards, name + ': the Home badge does not match the cards');
    const heldBtn = lane.locator('[data-merge-row="held-one"] button[data-enqueue-job]');
    must(await heldBtn.isDisabled(), name + ': the held verified job has an enabled merge queue button');
    must((await heldBtn.getAttribute('title') || '').length > 5, name + ': the held button has no merge_why title');
    const sent = [];
    page.on('request', r => { if (r.method() === 'POST') sent.push(r); });
    await page.evaluate(() => { const b = document.querySelector('[data-merge-row="held-one"] button[data-enqueue-job]'); b.removeAttribute('disabled'); b.click(); });
    await page.waitForTimeout(500);
    const enq = sent.filter(r => r.url().endsWith('/api/jobs/held-one/enqueue'));
    must(enq.length === 1, name + ': clicking Add to the merge queue sent ' + enq.length + ' POSTs');
    const enqHeaders = await enq[0].allHeaders();
    must(enqHeaders['x-reins-nonce'] === 'homenonce', name + ': the enqueue POST has no nonce');
    must((enqHeaders['origin'] || '') === base.replace(/\/$/, ''), name + ': the enqueue POST has the wrong Origin: ' + enqHeaders['origin']);
    sent.length = 0;
    await page.evaluate(() => showView('plans'));
    await page.waitForTimeout(800);
    await page.evaluate(() => document.querySelector('#needsList .need[data-need="stuck-two"] button[data-stop-act="drop"]').click());
    await page.waitForSelector('#dlgInput', { timeout: 5000 });
    await page.fill('#dlgInput', 'not-the-name', { timeout: 5000 });
    await page.evaluate(() => document.querySelector('[data-act=dlgOk]').click());
    await page.waitForTimeout(500);
    must(sent.filter(r => r.url().includes('/drop')).length === 0, name + ': a wrong name still sent a Drop POST');
    must((await page.locator('#needsList .need[data-need="stuck-two"]').count()) === 1, name + ': a wrong name dropped the job');
    fs.mkdirSync(repo + '/checks', { recursive: true });
    fs.writeFileSync(repo + '/checks/demo.sh', '#!/usr/bin/env bash\nexit 0\n');
    await page.evaluate(() => showView('checks'));
    await page.waitForTimeout(1200);
    const fit = await page.evaluate(() => { const w = document.querySelector('#tab-checks .tablewrap'); return { scroll: w.scrollWidth, client: w.clientWidth, proves: document.querySelector('#checksBody .proves').getBoundingClientRect().height }; });
    must(fit.scroll <= fit.client + 1, name + ': the Checks table scrolls sideways (' + fit.scroll + ' > ' + fit.client + ')');
    must(fit.proves < 90, name + ': the Proves cell is ' + fit.proves + 'px tall');
    must(!(await page.locator('#checksBody .proves').allInnerTexts()).some(t => /checks\/\S+\.sh/.test(t)), name + ': Proves shows a raw script path');
    await fitCheck('Checks', '#tab-checks');
    const emptyCells = await page.evaluate(() => [...document.querySelectorAll('#checksBody td:not(.last)')].filter(td => td.getClientRects().length && !td.innerText.trim()).length);
    must(emptyCells === 0, `${name} checks: ${emptyCells} visible cells are empty`);
    const dashCells = await page.evaluate(() => [...document.querySelectorAll('#checksBody td')].filter(td => td.getClientRects().length && td.innerText.trim() === '-').length);
    must(dashCells === 0, `${name} checks: ${dashCells} cells show a bare dash`);
    must(await page.evaluate(() => [...document.querySelectorAll('#checksBody .tag')].every(t => t.scrollWidth <= t.clientWidth + 1 && t.innerText.trim().length > 3)), name + ': a Checks result tag is cut');
    await snap('checks');
    await page.evaluate(() => showView('plans'));
    beat('proving', 20);
    await page.evaluate(() => openJob('running-one'));
    await page.waitForSelector('#jobLive', { timeout: 8000 });
    const liveText = k => page.locator(`#jobLive [data-live="${k}"]`).innerText();
    must((await liveText('round')).trim() === 'Round 2 of 3', name + ': live round says ' + await liveText('round'));
    must((await liveText('stage')).trim() === 'Running the checks', name + ': live stage says ' + await liveText('stage'));
    must(/^Alive: \d+ seconds ago$/.test((await liveText('beat')).trim()), name + ': live heartbeat says ' + await liveText('beat'));
    must((await liveText('check')).includes('FAIL cart-total: expected 3'), name + ': live last check says ' + await liveText('check'));
    await snap('job-live');
    beat('proving', 600);
    await page.evaluate(() => { lastPlansSig = ''; refreshAll(); });
    await page.waitForFunction(() => /No sign of life/.test(document.querySelector('#jobLive [data-live="beat"]')?.textContent || ''), null, { timeout: 8000 });
    await snap('job-live-stale');
    fs.writeFileSync(repo + '/.reins/settings.json', JSON.stringify({ language: { plans: 'en' }, hands: { github: { on: true, command: 'gh pr create --token ghp_TOPSECRET' } }, preview: { env: { API_TOKEN: 'hunter2hunter2' } } }));
    fs.writeFileSync(repo + '/.reins/phone.json', JSON.stringify({ alert: 'a', chat: 'b' }));
    fs.mkdirSync(tmp + '/home/Library/LaunchAgents', { recursive: true });
    fs.writeFileSync(tmp + '/home/Library/LaunchAgents/com.reins.night.plist', '<plist><dict><key>Label</key><string>com.reins.night</string><key>StartCalendarInterval</key><dict><key>Hour</key><integer>2</integer><key>Minute</key><integer>30</integer></dict></dict></plist>');
    await page.evaluate(() => showView('settings'));
    await page.waitForSelector('#settingsKeys tr[data-key]', { timeout: 8000 });
    const rowText = k => page.locator(`#settingsKeys tr[data-key="${k}"]`).innerText();
    must((await rowText('language.plans')).includes('en'), name + ': Settings misses language.plans');
    must((await rowText('hands.github.command')).includes('hidden'), name + ': Settings does not hide the GitHub command');
    must((await page.locator('#settingsSetup tr[data-setup="Phone alerts"]').innerText()).includes('Set up'), name + ': Settings says phone is not set up');
    must((await page.locator('#settingsSetup tr[data-setup="GitHub"]').innerText()).includes('Set up'), name + ': Settings says GitHub is not set up');
    must((await page.locator('#settingsTimers tr[data-timer="com.reins.night"]').innerText()).includes('02:30'), name + ': Settings misses the night timer');
    const settingsPage = await page.locator('#tab-settings').innerText();
    must(!/TOPSECRET|hunter2/.test(settingsPage), name + ': Settings shows a secret');
    must((await page.locator('#tab-settings input, #tab-settings textarea, #tab-settings select').count()) === 0, name + ': Settings can be edited');
    const settingsFit = await page.evaluate(() => [...document.querySelectorAll('#tab-settings .tablewrap')].map(w => w.scrollWidth - w.clientWidth));
    must(settingsFit.every(d => d <= 1), name + ': a Settings table scrolls sideways ' + settingsFit);
    await fitCheck('Settings', '#tab-settings');
    const timerLabels = await page.locator('#settingsTimers tr[data-timer="com.reins.night"] td').evaluateAll(tds => tds.map(td => getComputedStyle(td, '::before').content));
    must(name === '1280' || timerLabels.slice(1).every(c => /Runs|Next run/.test(c)), name + ': the Timers cells have no labels at this width: ' + timerLabels.join(' | '));
    await snap('settings');
    await page.evaluate(() => { document.getElementById('advanced').open = true; showView('plans'); });
    await page.evaluate(() => showView('jobs'));
    await page.waitForSelector('#addJobForm', { state: 'attached' });
    const formFields = await page.evaluate(() => ['jobDepends', 'jobManual'].map(i => !!document.getElementById(i)));
    must(formFields.every(Boolean), name + ': the Add job form has no depends_on or manual field');
    must(!(await page.evaluate(() => !!document.querySelector('#addJobForm [name=second_yes], #addJobForm #jobSecondYes'))), name + ': the app offers a second yes, which is terminal-only');
    const postsBefore = sent.length;
    const fm = name === '1280' ? 'form-one' : 'form-two';
    const mapped = list => list.map(r => ({ url: r.url(), body: r.postData() || '', req: r }));
    const posts = { get length() { return sent.length; }, slice: n => mapped(sent.slice(n)), find: f => mapped(sent).find(f) };
    const withHeaders = async p => p && Object.assign(p, { headers: await p.req.allHeaders() });
    await page.evaluate(() => { document.getElementById('advanced').open = true; });
    await page.fill('#jobId', fm);
    await page.fill('#jobDepends', 'running-one');
    await page.check('#jobManual');
    await page.click('#addJobForm button[type=submit]');
    await page.waitForFunction(id => document.getElementById('jobsBody').innerText.includes(id), fm, { timeout: 8000 });
    const made = await withHeaders(posts.slice(postsBefore).find(p => p.url.endsWith('/api/jobs')));
    must(made && made.headers['x-reins-nonce'] && /127\.0\.0\.1/.test(made.headers.origin || ''), name + ': Add job sent no nonce and Origin');
    must(/"depends_on":\["running-one"\]/.test(made.body) && /"manual":true/.test(made.body), name + ': Add job did not send depends_on and manual: ' + made.body);
    const jobsNow = await (await fetch(base + '/api/jobs')).json();
    const formJob = jobsNow.jobs.find(j => j.id === fm);
    must(formJob && formJob.manual === true && formJob.depends_on[0] === 'running-one', name + ': the board did not keep depends_on and manual');
    await page.waitForSelector(`button[data-park-id="${fm}"]`, { timeout: 8000 });
    await page.locator('#jobsBody tr', { hasText: fm }).locator('button[data-park-id]').click();
    await page.waitForSelector('#dlgInput');
    await page.click('[data-act=dlgOk]');
    await page.waitForTimeout(400);
    must(!posts.slice(postsBefore).some(p => p.url.includes(fm + '/transition')), name + ': Park with no reason still sent a POST');
    await page.locator('#jobsBody tr', { hasText: fm }).locator('button[data-park-id]').click();
    await page.fill('#dlgInput', 'Waiting on the design team');
    await page.click('[data-act=dlgOk]');
    await page.waitForFunction(id => /parked/i.test([...document.querySelectorAll('#jobsBody tr')].find(r => r.innerText.includes(id))?.innerText || ''), fm, { timeout: 8000 });
    const park = await withHeaders(posts.find(p => p.url.includes(fm + '/transition')));
    must(park && park.headers['x-reins-nonce'] && /127\.0\.0\.1/.test(park.headers.origin || '') && /"note":"Waiting on the design team"/.test(park.body) && /"status":"parked"/.test(park.body), name + ': Park sent the wrong request: ' + (park && park.body));
    must(/Waiting on the design team/.test(await page.locator('#jobsBody tr', { hasText: fm }).innerText()), name + ': the parked reason is not shown: ' + await page.locator('#jobsBody tr', { hasText: fm }).innerText());
    await fitCheck('Add job form', '#tab-jobs');
    await snap('add-job-and-park');
    await page.evaluate(() => showView('plans'));
    const listedJobs =await page.evaluate(() => document.querySelectorAll('#jobsBody tr:not(:has(.empty))').length);
    must(Number((await page.locator('#countJobs').innerText()).trim()) === listedJobs, name + ': the Jobs badge does not match the jobs listed');

    await page.evaluate(() => { project = { demo: true, name: DEMO_NAME, launch: false }; renderSwitcher(); showView('jobs'); lastPlansSig = ''; refreshAll(); });
    await page.waitForTimeout(1500);
    must((await page.locator('#countJobs').innerText()).trim() === '', name + ': the demo Jobs badge shows the real count: ' + await page.locator('#countJobs').innerText());
  }
}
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
  await e1Screens(browser, tmp, shots);
  await browser.close();
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
JS
[ -n "${REINS_SHOTS:-}" ] && mkdir -p "$REINS_SHOTS"
out=$(node "$tmp/drive.js" "$modules" "http://127.0.0.1:$(cat "$tmp/port")" "$tmp" "${REINS_SHOTS:-}" "$root/core/target/debug/reins-board" 2>&1)
node_status=$?
case "$out" in
  *FAIL*) printf '%s' "$out" | rg -U -o 'FAIL[^\x00]*' | tr '\n' ' ' | cut -c1-400; echo; exit 1 ;;
esac
[ $node_status -eq 0 ] || { echo "FAIL: the browser script crashed: $(printf '%s' "$out" | rg -m1 'Error' || echo "$out" | head -n 1)"; exit 1; }
echo "home checks pass"
