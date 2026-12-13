#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "$1"; exit 1; }

cargo build --offline --manifest-path core/Cargo.toml --bin reins-app >/dev/null 2>&1 || fail "cargo build reins-app failed"
bin="$PWD/core/target/debug/reins-app"
root=$PWD

tmp=$(mktemp -d) || exit 1
tmp=$(cd "$tmp" && pwd -P)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

repo="$tmp/repo"
mkdir -p "$repo/plans/old-plan" "$repo/.agents/skills"
printf '# Plan: old\n\n## Ask\n\nOld.\n\n## Risk\n\nLow.\n' > "$repo/plans/old-plan/plan.md"
mkdir -p "$repo/checks"
cp -R "$root/.agents/skills/autopilot" "$repo/.agents/skills/autopilot"
cp -R "$root/.agents/skills/secrets" "$repo/.agents/skills/secrets"
printf '#!/usr/bin/env bash\necho hi\n' > "$repo/checks/bare.sh"
printf '#!/usr/bin/env bash\necho "all 2 checks pass"\n' > "$repo/checks/run"
chmod +x "$repo/checks/run"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "test@example.com"
git -C "$repo" config user.name "Tester"
git -C "$repo" add -A
git -C "$repo" commit -q -m base

"$bin" --repo "$repo" --host 127.0.0.1 --port 0 --port-file "$tmp/port" --nonce-file <(printf %s screensnonce) --quota-file "$tmp/quota.json" >"$tmp/server.out" 2>"$tmp/server.err" &
server_pid=$!
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
[ -s "$tmp/port" ] || fail "reins-app didn't start: $(tail -n 1 "$tmp/server.err")"

python3 - "$(cat "$tmp/port")" "$repo" <<'PY' || exit 1
import http.client, json, pathlib, sys

port, repo = int(sys.argv[1]), pathlib.Path(sys.argv[2])

def call(method, path, body=None, nonce="screensnonce"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    headers = {"Content-Type": "application/json"}
    if nonce:
        headers["X-Reins-Nonce"] = nonce
    conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp.status, (json.loads(data) if data.startswith(b"{") else data.decode())

def check(cond, why):
    if not cond:
        sys.exit(why)

st, page = call("GET", "/")
check(st == 200, f"GET / returned {st}")
for needle in ('<h6>Work</h6>', '<h6>Workshop</h6>', '<h6>System</h6>', 'id="askInput"',
               'id="gsBtn"', 'id="tab-start"', 'id="projBtn"', 'id="projMenu"', 'id="demoBar"', 'id="demoTag"',
               "const DEMO_NAME = 'sample-shop'", '/api/setup', '/api/setup/checks', '/api/projects/preview', '/api/projects/add',
               '/api/recipe?', 'data-opt=', 'role="dialog"', 'aria-modal="true"', "e.key === 'Escape'", 'prefers-reduced-motion',
               'Check again', 'Try the demo', 'Add your project', 'Run your first real job', 'Get an AI helper',
               'id="askRead"', 'id="askOpts"', 'id="askRecipe"', 'Humans Only',
               'What needs you', 'id="needsList"', 'id="askKind"', 'Code change', 'Write the plan', 'Writing the plan', 'data-write-plan', '/api/asks/', 'Approve post', 'Resume', 'data-merge-job','Nothing is waiting on you', 'All plans',
               'id="tab-job"', 'id="jobBack"', 'data-job-id', 'data-tab="recipes"', 'data-tab="howworks"', 'How Reins works', 'Ask for this', 'id="runChecksBtn"', 'data-tab="lessons"',
               'data-tab="checks"', 'data-tab="rules"', '/api/workshop',
               'data-tab="jobs"', 'data-tab="health"', 'data-tab="brief"', 'data-tab="usage"', 'id="viewTitle"', 'id="healthChip"'):
    check(needle in page, f"the page is missing {needle}")
for gone in ('talkToggle', 'voiceBar', '>Talk<', 'Playbook', 'data-tab="playbook"'):
    check(gone not in page, f"the page still has {gone}")

st, res = call("POST", "/api/ask/read", {"text": "Show the plan picture on each plan card"})
check(st == 200 and res["reading"]["risk"] == "medium", f"ask/read gave {st} {res}")
check(res["reading"]["areas"] == [], f"ask/read named a Reins file as the area: {res['reading']}")
check(not any(a.startswith("core/src/ui.html") for a in call("POST", "/api/ask/read", {"text": "Make the button on the page bigger"})[1]["reading"]["areas"]), "an ask got the hardcoded ui.html area")
names = [s["name"] for s in res["recipe"]]
check(names[:2] == ["Researcher", "Captain"] and "Gates" in names, f"ask/read gave the wrong recipe: {names}")

st, res = call("POST", "/api/ask/read", {"text": "Fix the typo", "options": {"size": "full", "when": "tonight"}})
check(res["recipe"][0]["name"] == "Night Run" and res["recipe"][1]["name"] == "Researcher", f"options didn't change the recipe: {res['recipe'][:2]}")
st, res = call("POST", "/api/ask/read", {"text": "Fix it", "options": {"builder": "x"}})
check(st == 400, f"an unknown option was accepted ({st})")

st, _ = call("POST", "/api/ask", {"text": "Fix the typo in the brief title"}, nonce=None)
check(st == 403, f"an ask without the nonce got {st}")
for bad, why in [("", "an empty ask"), ("x" * 501, "an ask over 500 characters"), ("one\ntwo", "an ask on two lines")]:
    st, _ = call("POST", "/api/ask", {"text": bad})
    check(st == 400, f"{why} got {st}")
st, res = call("POST", "/api/ask", {"text": "Loosen the tripwire guard for pushes"})
check(st == 403 and "only humans" in res["error"], f"a tripwire ask got {st} {res}")
check(not any(p.name.startswith("loosen") for p in (repo / "plans").iterdir()), "a tripwire ask left a folder behind")

st, res = call("POST", "/api/ask", {"text": "Fix the typo in the brief title", "options": {"builder": "antigravity"}})
check(st == 200, f"a good ask got {st} {res}")
first = res["id"]
check(first == "fix-the-typo-in-the-brief", f"unexpected ask id {first}")
saved = json.loads((repo / "plans" / first / "ask.json").read_text())
check(saved["text"] == "Fix the typo in the brief title" and saved["options"]["builder"] == "antigravity" and saved["reading"]["risk"] == "low" and saved["asked_at"] > 0, f"ask.json is wrong: {saved}")
check(not (repo / "plans" / first / "plan.md").exists(), "the app wrote a plan.md")
check(not (repo / ".reins" / "locks").exists(), "the app locked a plan")

st, res = call("POST", "/api/ask", {"text": "Fix the typo in the brief title"})
check(st == 200 and res["id"] == first + "-2", f"a second ask with the same words got {res.get('id')}")
st, res = call("POST", "/api/ask", {"text": "../../etc/passwd"})
check(st == 200 and res["id"] == "etc-passwd", f"a path-like ask got id {res.get('id')}")

st, jobs = call("GET", "/api/jobs")
board = {j["id"]: j for j in jobs["jobs"]}
check(board[first]["status"] == "inbox" and board[first]["note"] == "waiting for its plan", f"the ask's board job is wrong: {board.get(first)}")
call("POST", "/api/jobs/promote", {})
st, jobs = call("GET", "/api/jobs")
check({j["id"]: j for j in jobs["jobs"]}[first]["status"] == "inbox", "promote moved an ask that has no plan")
st, res = call("POST", f"/api/jobs/{first}/transition", {"status": "ready"})
check(st == 409, f"an ask with no plan was made ready ({st})")

st, asks = call("GET", "/api/asks")
ids = [a["id"] for a in asks["asks"]]
check(first in ids and "old-plan" not in ids, f"/api/asks listed {ids}")
(repo / "plans" / first / "plan.md").write_text("# Plan\n")
st, asks = call("GET", "/api/asks")
check(first not in [a["id"] for a in asks["asks"]], "an ask with a plan is still listed as waiting")
st, res = call("POST", f"/api/jobs/{first}/transition", {"status": "ready"})
check(st == 200, f"an ask with a plan couldn't be made ready ({st} {res})")
st, page = call("GET", f"/api/jobs/{first}/page", nonce=None)
check(st == 200, f"the job page needs no nonce, but got {st}")
legs = {l["key"]: l for l in page["legs"]}
check([l["key"] for l in page["legs"]] == ["ask", "research", "plan", "build", "check", "review", "merge", "learn"], f"job page legs are {list(legs)}")
check([l["name"] for l in page["legs"]] == ["Ask", "Research", "Plan", "Build", "Prove", "Review", "Ship", "Learn"], f"job page step names are {[l['name'] for l in page['legs']]}")
check(page["next"]["label"] == "Start the build" and page["next"]["where"] == "Build", f"a ready job's next button is {page.get('next')}")
check(page["merge"] == {"ready": False, "why": "The job is ready, not verified yet.", "undo": False}, f"a ready job's merge block is {page.get('merge')}")
for needle in ('id="jobSteps"', 'data-merge-job', 'data-undo-job', 'Add to your project', 'id="jobNext"', 'Where it is'):
    check(needle in call("GET", "/")[1], f"the job page is missing {needle}")
adv = call("GET", "/")[1]
check(adv.index('<details class="advanced"') < adv.index('id="addJobForm"') < adv.index('id="promoteBtn"'), "Add Job and Promote Inbox are not inside Advanced")
check(legs["ask"]["excerpt"] == "Fix the typo in the brief title", f"the ask leg shows {legs['ask']['excerpt']!r}")
check(legs["build"]["state"] == "now", f"a ready job's build leg is {legs['build']['state']!r}")
st, res = call("GET", "/api/jobs/..%2Fetc/page", nonce=None)
check(st == 400, f"a bad job id got {st}")
st, res = call("GET", "/api/jobs/no-such-job/page", nonce=None)
check(st == 404, f"an unknown job got {st}")
st, res = call("POST", f"/api/jobs/{first}/page", {})
check(st == 404, f"POST to the job page got {st}")

(repo / "plans" / "etc-passwd").mkdir(exist_ok=True)
(repo / "reviews").mkdir(exist_ok=True)
outside = repo.parent / "outside.md"
outside.write_text("OUTSIDE-SECRET")
(repo / "reviews" / "etc-passwd.md").symlink_to(outside)
st, page = call("GET", "/api/jobs/etc-passwd/page", nonce=None)
check(st == 200 and "OUTSIDE-SECRET" not in json.dumps(page), "the job page followed a symlink out of the repo")
legs = {l["key"]: l for l in page["legs"]}
check(legs["plan"]["state"] == "now" and "Captain" in legs["plan"]["excerpt"], f"a waiting ask's plan leg is {legs['plan']}")

skill = repo / ".agents" / "skills" / "captain"
skill.mkdir(parents=True, exist_ok=True)
(skill / "SKILL.md").write_text("---\nname: captain\ndescription: Leads a <b>job</b>.\n---\n")
(repo / "memory").mkdir(exist_ok=True)
(repo / "memory" / "lessons.md").write_text("# Lessons\n\n- 2026-12-10, demo: test first.\n")
(repo / "checks").mkdir(exist_ok=True)
(repo / "checks" / "folders.sh").write_text("#!/usr/bin/env bash\n# Every folder exists.\n")
(repo / "checks" / "last.log").write_text("== folders (exit 1)\nmissing research/\n")
(repo / "AGENTS.md").write_text("## Tripwires\n\nThey block:\n\n- sudo\n\n## Stop and ask a human\n\nStop only for these:\n\n1. Stuck.\n\nThese always need a yes:\n\n- Merging.\n")
st, shop = call("GET", "/api/workshop", nonce=None)
check(st == 200, f"/api/workshop got {st}")
check([s for s in shop["playbook"] if s["name"] == "captain"][0]["description"] =="Leads a <b>job</b>.", f"playbook is {shop['playbook']}")
check(shop["lessons"][0]["job"] == "demo", f"lessons are {shop['lessons']}")
folders = [c for c in shop["checks"] if c["name"] == "folders"][0]
check(folders["result"] == "fail" and folders["detail"] == "missing research/", f"checks are {shop['checks']}")
check(all(s["description"] for s in shop["playbook"]), f"a skill has no description: {[s['name'] for s in shop['playbook'] if not s['description']]}")
(repo / "plans" / f"{first}-2" / "ask.json").rename(repo / "plans" / f"{first}-2" / "ask.off")
st, page = call("GET", f"/api/jobs/{first}-2/page", nonce=None)
check(not page["legs"][0]["file"].endswith("plan.md"), f"the Ask step points at {page['legs'][0]['file']}")
check(shop["rules"][0]["items"] == ["sudo"], f"rules are {shop['rules']}")
PY

modules=${REINS_NODE_MODULES:-$(npm root -g 2>/dev/null)}
[ -f "$modules/playwright/index.js" ] || fail "Playwright is not installed (looked in ${modules:-nowhere}); a human installs it"
command -v sandbox-exec >/dev/null 2>&1 || fail "sandbox-exec is missing, so the checks cannot run sandboxed"
cat > "$tmp/drive.js" <<'JS'
const { chromium } = require(process.argv[2] + '/playwright');
const [base, shots] = [process.argv[3], process.argv[4] || ''];
const must = (cond, why) => { if (!cond) throw new Error(why); };
const PAGES = ['plans', 'jobs', 'brief', 'recipes', 'howworks', 'lessons', 'checks', 'rules', 'health', 'usage', 'projects', 'start'];
const KINDS = ['Code change', 'Design', 'Writing', 'Research', 'Posting', 'Video'];
(async () => {
  const browser = await chromium.launch();
  for (const [name, width, height] of [['1280', 1280, 900], ['390', 390, 844]]) {
    const page = await (await browser.newContext({ viewport: { width, height } })).newPage();
    const posts = [];
    page.on('request', r => { if (r.method() === 'POST') posts.push(r); });
    await page.addInitScript(() => { window.__REINS_NONCE__ = 'screensnonce'; });
    await page.goto(base);
    await page.waitForSelector('#needsList', { timeout: 10000 });
    const go = async p => { await page.evaluate(v => showView(v), p); await page.waitForTimeout(350); };
    const text = sel => page.locator(sel).innerText();
    const sweep = async tag => {
      for (const p of PAGES) {
        await go(p);
        const over = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
        must(over <= 0, `${name} ${tag} ${p}: the page is ${over}px wider than the screen`);
        const blank = await page.evaluate(v => { const el = document.getElementById('tab-' + v); return !el || el.innerText.trim().length < 3 || /\[object|undefined|NaN|Error:/.test(el.innerText); }, p);
        must(!blank, `${name} ${tag} ${p}: the page is blank or shows a raw value`);
        const body = await page.evaluate(() => document.body.innerText);
        must(!/No description yet/.test(body), `${name} ${tag} ${p}: shows "No description yet"`);
        const wide = await page.evaluate(() => [...document.querySelectorAll('.view.active .tablewrap')].filter(w => w.scrollWidth > w.clientWidth + 1).map(w => `${w.scrollWidth}>${w.clientWidth}: ` + [...w.querySelectorAll('th')].map(h => Math.round(h.getBoundingClientRect().width)).join('/')));
        must(wide.length === 0, `${name} ${tag} ${p}: a table scrolls sideways (${wide.join('; ')})`);
        if (tag === 'real' && p === 'start') {
          const rules = await page.evaluate(() => [...document.querySelectorAll('.xrow small')].filter(e => parseFloat(getComputedStyle(e).borderTopWidth) > 0).length);
          must(rules === 0, `${name} start: ${rules} stray rules between the Extras lines`);
          const split = await page.evaluate(() => [...document.querySelectorAll('.xrow .mins')].filter(e => e.getClientRects().length !== 1).length);
          must(split === 0, `${name} start: the minutes wrap onto their own line`);
        }
        if (tag === 'real' && p === 'checks') {
          const empty = await page.locator('#checksBody tr').evaluateAll(rs => rs.filter(r => !r.querySelector('td.proves').innerText.trim()).length);
          must(empty === 0, `${name} checks: ${empty} rows have an empty Proves`);
        }
        if (p === 'projects') {
          const heads = (await page.locator('#tab-projects th').allInnerTexts()).map(s => s.trim().toLowerCase());
          must(heads.join('|') === 'project|tokens this week|waiting on you|running|done', `${name} ${tag} projects: columns are ${heads.join('|')}`);
        }
        if (shots) await page.screenshot({ path: `${shots}/${tag}-${p}-${name}.png`, fullPage: true });
      }
    };

    await go('recipes');
    must(await page.locator('#tab-recipes .recipe').count() === 6, name + ': Recipes does not show exactly six kinds');
    must((await page.locator('#tab-recipes .recipe h3').allInnerTexts()).join('|') === KINDS.join('|'), name + ': the six kinds are wrong');
    must(await page.locator('#tab-recipes button:text-is("Ask for this")').count() === 6, name + ': every recipe needs Ask for this');
    must(!/captain|researcher|gates/i.test(await text('#tab-recipes')), name + ': Recipes lists skills');
    await page.locator('#tab-recipes .recipe', { hasText: 'Writing' }).locator('button').click();
    await page.waitForTimeout(300);
    must(await page.locator('#tab-plans.active').count() === 1, name + ': Ask for this did not open Home');
    must(await page.locator('#askKind').inputValue() === 'writing', name + ': Ask for this did not set the kind');
    must((await page.locator('#askInput').inputValue()).trim().length > 3, name + ': Ask for this did not fill the ask box');

    await go('howworks');
    must(/captain/i.test(await text('#tab-howworks')) && /How Reins works/.test(await text('#tab-howworks')), name + ': How Reins works lacks the skill list');

    await go('rules');
    const titles = await page.locator('#rulesBody h3').allInnerTexts();
    must(titles.length >= 2 && new Set(titles).size === titles.length, name + ': Rules repeats a title: ' + titles.join(' | '));

    await go('health');
    must(/Nothing running yet/.test(await text('#tab-health')), name + ': Health does not say Nothing running yet');
    await go('usage');
    const usage = await text('#tab-usage');
    must(/Nothing running yet/.test(usage) && !/\$0|0%/.test(usage), name + ': Usage shows zeros: ' + usage.replace(/\s+/g, ' ').slice(0, 120));

    await go('checks');
    must(await page.locator('#runChecksBtn').isVisible(), name + ': Checks has no Run button');
    const before = posts.length;
    await page.locator('#runChecksBtn').click();
    await page.waitForFunction(() => /all 2 checks pass/.test(document.getElementById('runChecksLine').textContent), null, { timeout: 60000 });
    const sent = posts.slice(before).filter(r => r.url().endsWith('/api/setup/checks'));
    must(sent.length === 1, name + ': Run checks sent ' + sent.length + ' requests');
    const h = await sent[0].allHeaders();
    must(h['x-reins-nonce'] === 'screensnonce' && h['origin'] === base, name + ': the Run checks POST lacks the nonce or Origin');

    await sweep('real');
    must(/Idle/.test(await text('#healthChip')) && await page.locator('#healthChip').isVisible(), name + ': the chip is wrong for the real project');
    for (const view of ['health', 'usage']) {
      await go(view);
      const said = ((await page.evaluate(() => document.body.innerText)).match(/Nothing running yet/g) || []).length;
      must(said === 1, name + ': ' + view + ' says Nothing running yet ' + said + ' times, not once');
    }
    await page.evaluate(id => openJob(id), 'fix-the-typo-in-the-brief');
    await page.waitForSelector('#jobSteps', { timeout: 10000 });
    await page.waitForTimeout(300);
    const jobText = await text('#tab-job');
    must(await page.locator('#tab-job .leg.done').count() >= 2, name + ': the job has no Done steps to check');
    must(!/No file yet/.test((await page.locator('#tab-job .leg.done').allInnerTexts()).join(' ')), name + ': a Done step says No file yet');
    const lows = await page.evaluate(() => {
      const lum = c => { const [r, g, b] = c.match(/[\d.]+/g).slice(0, 3).map(Number).map(v => { v /= 255; return v <= .03928 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4; }); return .2126 * r + .7152 * g + .0722 * b; };
      const bgOf = el => { for (; el; el = el.parentElement) { const c = getComputedStyle(el).backgroundColor; if (!/rgba\(.*, 0\)|transparent/.test(c)) return c; } return 'rgb(11,11,12)'; };
      return [...document.querySelectorAll('#jobSteps li b, .leg .dotc b')].map(b => { const a = lum(getComputedStyle(b).color), z = lum(bgOf(b)); return [b.textContent, ((Math.max(a, z) + .05) / (Math.min(a, z) + .05))]; }).filter(x => x[1] < 4.5).map(x => x[0] + ':' + x[1].toFixed(2));
    });
    must(lows.length === 0, name + ': step numbers are too faint: ' + lows.join(', '));

    await page.evaluate(() => { project = { demo: true, name: DEMO_NAME, launch: false }; renderSwitcher(); });
    must(await page.locator('#healthChip').isHidden(), name + ': the demo shows the Nothing running yet chip');
    await go('checks');
    must(await page.locator('#runChecksRow').isHidden(), name + ': the demo shows a Run button');
    must(await page.locator('#checksBody tr').count() >= 3 && !/No checks yet/.test(await text('#tab-checks')), name + ': the demo Checks page has no demo checks');
    must(await page.locator('#sideJobs [data-job-id]').count() === 0, name + ': the demo sidebar still lists real jobs');
    await page.evaluate(() => { demoJobs.push({ id: 'demo-9', ask: 'Fix the cart total', i: 0, stage: 0, wait: 'approve', log: [], added: false, notes: [], recipe: [], asks: [] }); renderSideJobs(); });
    must(/Fix the cart total/.test(await text('#sideJobs')), name + ': the demo sidebar does not list the demo jobs');
    const demoBefore = posts.length;
    await page.evaluate(() => runChecksNow());
    must(posts.length === demoBefore, name + ': the demo sent a POST for Run checks');
    await sweep('demo');
    await page.close();
  }
  await browser.close();
})().catch(e => { console.log('FAIL ' + e.message); process.exit(1); });
JS
[ -n "${REINS_SHOTS:-}" ] && mkdir -p "$REINS_SHOTS"
out=$(node "$tmp/drive.js" "$modules" "http://127.0.0.1:$(cat "$tmp/port")" "${REINS_SHOTS:-}" 2>&1) || true
case "$out" in
  *FAIL*) fail "$(printf '%s' "$out" | rg FAIL | tail -n 1)" ;;
  "") ;;
  *) fail "browser driver: $(printf '%s' "$out" | tail -n 1)" ;;
esac

rg -q 'plans/<id>/ask.json' "$root/.agents/skills/captain/SKILL.md" || fail "the captain skill doesn't say how to pick up an ask"
exit 0
