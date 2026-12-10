// Opens one mockup in headless Chrome at two widths and prints a JSON report. Run by design/check.
// usage: node audit.js <config.json>   config: {url, outDir, widths, tokenColors, baselineDir, maxDiff}
const fs = require('fs');
const path = require('path');
const { createRequire } = require('module');

const config = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
let playwright;
try {
  playwright = createRequire(path.join(config.globalRoot, 'noop.js'))('playwright');
} catch (err) {
  console.log(JSON.stringify({ fatal: 'Playwright is not installed under ' + config.globalRoot + '. This check never installs anything.' }));
  process.exit(0);
}

function pageAudit(tokenColors) {
  const issues = [];
  const parse = (value) => {
    const m = value.match(/rgba?\(([^)]+)\)/);
    if (!m) return null;
    const p = m[1].split(/[ ,/]+/).filter(Boolean).map(Number);
    return { r: p[0], g: p[1], b: p[2], a: p.length > 3 ? p[3] : 1 };
  };
  const over = (top, under) => ({
    r: top.r * top.a + under.r * (1 - top.a),
    g: top.g * top.a + under.g * (1 - top.a),
    b: top.b * top.a + under.b * (1 - top.a),
    a: 1,
  });
  const lum = (c) => {
    const f = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); };
    return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
  };
  const ratio = (a, b) => {
    const x = lum(a), y = lum(b);
    return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
  };
  const visible = (el) => {
    const s = getComputedStyle(el);
    const r = el.getBoundingClientRect();
    return s.display !== 'none' && s.visibility !== 'hidden' && Number(s.opacity) > 0 && r.width > 0 && r.height > 0;
  };
  const backdrop = (el) => {
    const layers = [];
    for (let n = el; n; n = n.parentElement) {
      const s = getComputedStyle(n);
      if (s.backgroundImage !== 'none') return null;
      const c = parse(s.backgroundColor);
      if (c && c.a > 0) { layers.push(c); if (c.a === 1) break; }
    }
    let base = { r: 255, g: 255, b: 255, a: 1 };
    for (const c of layers.reverse()) base = over(c, base);
    return base;
  };
  const describe = (el) => el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + (el.className && typeof el.className === 'string' ? '.' + el.className.trim().split(/\s+/)[0] : '');

  const tokens = new Set(tokenColors);
  const offToken = new Set();
  for (const el of document.querySelectorAll('body, body *')) {
    if (!visible(el)) continue;
    const s = getComputedStyle(el);
    const hasText = Array.from(el.childNodes).some((n) => n.nodeType === 3 && n.textContent.trim());
    const colors = hasText || ['INPUT', 'SELECT', 'TEXTAREA', 'BUTTON'].includes(el.tagName) ? [s.color, s.backgroundColor] : [s.backgroundColor];
    if (parseFloat(s.borderTopWidth) > 0 && s.borderTopStyle !== 'none') colors.push(s.borderTopColor);
    const browserDefaults = ['rgb(0, 0, 0)', 'rgb(118, 118, 118)', 'rgb(255, 255, 255)'];
    const isControl = ['INPUT', 'SELECT', 'TEXTAREA', 'BUTTON'].includes(el.tagName);
    for (const value of colors) {
      const c = parse(value);
      if (!c || c.a === 0) continue;
      if (isControl && browserDefaults.includes(value)) continue;
      const key = [c.r, c.g, c.b].map(Math.round).join(',') + (c.a < 1 ? ',' + c.a : '');
      if (!tokens.has(key) && !tokens.has([c.r, c.g, c.b].map(Math.round).join(','))) offToken.add(value + ' on ' + describe(el));
    }
    const ownText = Array.from(el.childNodes).some((n) => n.nodeType === 3 && n.textContent.trim());
    if (ownText) {
      const fg = parse(s.color);
      const bg = backdrop(el);
      if (fg && bg) {
        const solid = fg.a < 1 ? over(fg, bg) : fg;
        const size = parseFloat(s.fontSize);
        const bold = parseInt(s.fontWeight, 10) >= 700;
        const need = size >= 24 || (size >= 18.66 && bold) ? 3 : 4.5;
        const got = ratio(solid, bg);
        if (got < need) issues.push('contrast ' + got.toFixed(2) + ':1 below ' + need + ':1 in ' + describe(el));
      }
    }
    if (el.tagName === 'IMG' && !el.hasAttribute('alt')) issues.push('image with no alt text: ' + (el.getAttribute('src') || '').slice(0, 60));
    if (['INPUT', 'SELECT', 'TEXTAREA'].includes(el.tagName)) {
      const type = (el.getAttribute('type') || '').toLowerCase();
      if (!['hidden', 'submit', 'button', 'reset', 'image'].includes(type)) {
        const labelled = el.getAttribute('aria-label') || el.getAttribute('aria-labelledby') || el.getAttribute('title') ||
          el.closest('label') || (el.id && document.querySelector('label[for="' + CSS.escape(el.id) + '"]'));
        if (!labelled) issues.push('input with no label: ' + describe(el));
      }
    }
  }
  for (const item of offToken) issues.push('colour not in the token file: ' + item);
  if (document.documentElement.scrollWidth > window.innerWidth) {
    issues.push('sideways scrolling: page is ' + document.documentElement.scrollWidth + ' px wide in a ' + window.innerWidth + ' px window');
  }
  return issues;
}

async function normalizeColors(page, list) {
  return page.evaluate((colors) => {
    const probe = document.createElement('span');
    document.body.appendChild(probe);
    const out = [];
    for (const value of colors) {
      probe.style.color = '';
      probe.style.color = value;
      if (!probe.style.color) continue;
      const m = getComputedStyle(probe).color.match(/rgba?\(([^)]+)\)/);
      if (m) out.push(m[1].split(/[ ,/]+/).filter(Boolean).slice(0, 3).map(Number).join(','));
    }
    probe.remove();
    return out;
  }, list);
}

async function diffPixels(page, aPath, bPath) {
  const a = 'data:image/png;base64,' + fs.readFileSync(aPath).toString('base64');
  const b = 'data:image/png;base64,' + fs.readFileSync(bPath).toString('base64');
  return page.evaluate(async ([x, y]) => {
    const load = (src) => new Promise((resolve, reject) => {
      const img = new Image();
      img.onload = () => resolve(img);
      img.onerror = () => reject(new Error('cannot read screenshot'));
      img.src = src;
    });
    const [i, j] = await Promise.all([load(x), load(y)]);
    if (i.width !== j.width || i.height !== j.height) return { total: i.width * i.height, differing: i.width * i.height, sizeChanged: true };
    const draw = (img) => {
      const c = document.createElement('canvas');
      c.width = img.width; c.height = img.height;
      const g = c.getContext('2d');
      g.drawImage(img, 0, 0);
      return g.getImageData(0, 0, c.width, c.height).data;
    };
    const p = draw(i), q = draw(j);
    let differing = 0;
    for (let k = 0; k < p.length; k += 4) {
      if (Math.abs(p[k] - q[k]) > 16 || Math.abs(p[k + 1] - q[k + 1]) > 16 || Math.abs(p[k + 2] - q[k + 2]) > 16) differing++;
    }
    return { total: i.width * i.height, differing, sizeChanged: false };
  }, [a, b]);
}

(async () => {
  const report = { issues: [], notes: [], shots: [] };
  let browser;
  try {
    browser = await playwright.chromium.launch({ headless: true });
  } catch (err) {
    console.log(JSON.stringify({ fatal: 'Headless Chrome did not start: ' + String(err.message).split('\n')[0] }));
    return;
  }
  try {
    fs.mkdirSync(config.outDir, { recursive: true });
    const scratch = await (await browser.newContext()).newPage();
    const tokenColors = await normalizeColors(scratch, config.tokenColors);
    for (const width of config.widths) {
      const context = await browser.newContext({ viewport: { width, height: 800 } });
      const page = await context.newPage();
      const errors = [];
      page.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); });
      page.on('pageerror', (e) => errors.push(String(e.message)));
      page.on('requestfailed', (r) => errors.push('request failed: ' + r.url().slice(0, 80)));
      await page.goto(config.url, { waitUntil: 'load', timeout: 8000 });
      const found = await page.evaluate(pageAudit, tokenColors);
      for (const text of found) report.issues.push(width + 'px: ' + text);
      for (const text of errors) report.issues.push(width + 'px: console error: ' + text.slice(0, 120));
      const shot = path.join(config.outDir, 'shot-' + width + '.png');
      await page.screenshot({ path: shot, fullPage: true });
      if (!fs.existsSync(shot) || fs.statSync(shot).size === 0) report.issues.push(width + 'px: no screenshot saved');
      report.shots.push(shot);
      if (config.baselineDir) {
        const base = path.join(config.baselineDir, 'shot-' + width + '.png');
        if (fs.existsSync(base)) {
          const d = await diffPixels(scratch, shot, base);
          const share = d.differing / d.total;
          report.notes.push(width + 'px: ' + (share * 100).toFixed(2) + '% of pixels differ from the baseline');
          if (d.sizeChanged) report.issues.push(width + 'px: screenshot size differs from the baseline');
          else if (share > config.maxDiff) report.issues.push(width + 'px: ' + (share * 100).toFixed(2) + '% of pixels differ from the baseline, allowed ' + (config.maxDiff * 100).toFixed(2) + '%');
        } else {
          report.notes.push(width + 'px: no approved baseline yet');
        }
      }
      await context.close();
    }
  } catch (err) {
    report.issues.push('could not load the page: ' + String(err.message).split('\n')[0]);
  } finally {
    await browser.close();
  }
  console.log(JSON.stringify(report));
})();
