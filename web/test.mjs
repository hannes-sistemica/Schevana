// The page's checks, in a browser: node web/test.mjs, after web/build.sh,
// with Playwright installed in web/ (npm install playwright). It serves
// web/out on localhost itself, with schevana-server (SCHEVANA_SERVER, or
// schevana-server on the PATH) and its development user, and each check
// prints ok or FAIL, as the suites in tests/ do. CHROMIUM names the browser
// to run (Playwright's own when unset), and SCHEVANA_WEB_BROWSER_ARGS its
// flags, as JSON; the default asks for WebGPU on Vulkan, which a headless
// Chromium on Linux needs to present a canvas at all.

import { chromium } from 'playwright';
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const args = JSON.parse(process.env.SCHEVANA_WEB_BROWSER_ARGS ||
  '["--enable-unsafe-webgpu","--enable-features=Vulkan","--use-vulkan=native","--use-angle=vulkan"]');

// The server, on a free port, with a data folder of the test's own and its
// development user, hannes (password hannes).
const data = mkdtempSync(join(tmpdir(), 'schevana-web-test-'));
const port = await new Promise((ready) => {
  const probe = createServer().listen(0, '127.0.0.1', () => {
    const { port } = probe.address();
    probe.close(() => ready(port));
  });
});
const server = spawn(process.env.SCHEVANA_SERVER || 'schevana-server',
  ['serve', '--dir', data, '--site', join(here, 'out'), '--http', '127.0.0.1:' + port, '--dev-user'],
  { stdio: ['ignore', 'pipe', 'inherit'] });
await new Promise((ready, fail) => {
  server.stdout.on('data', (d) => { if (/Server started/.test(String(d))) ready(); });
  server.once('exit', () => fail(new Error('schevana-server did not start')));
});
const site = `http://localhost:${port}/`;

// A file in the user's home on the server, wherever the server keeps it
// (homes/<the user's id>/...), or null.
function homeFile(...path) {
  for (const id of readdirSync(join(data, 'homes'))) {
    const file = join(data, 'homes', id, ...path);
    if (existsSync(file)) return file;
  }
  return null;
}

const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM || undefined, headless: true, args });

let failed = 0;
async function check(name, run) {
  let result;
  try {
    result = await run();
  } catch (e) {
    result = 'error: ' + e.message.split('\n')[0];
  }
  if (result === true) {
    console.log('ok   ' + name);
  } else {
    failed += 1;
    console.log('FAIL ' + name);
    if (result !== false) console.log('  ' + String(result).split('\n').join('\n  '));
  }
}

// A page of the desktop, with what it said: the console's errors and
// warnings (but the one about the canvas's format, which a GPU preferring
// rgba8unorm always gives), and the lines the page itself writes.
// Signs a page in through the form, as a person does. Where the user is
// active elsewhere, the form asks first: confirm says whether to go on.
// Returns 'signed in' or 'asked'.
async function signIn(page, confirm = true) {
  await page.goto(site + 'login');
  await page.fill('input[name=username]', 'hannes');
  await page.fill('input[name=password]', 'hannes');
  await page.click('button[type=submit]');
  await page.waitForLoadState();
  if (await page.locator('text=Continue here?').count()) {
    if (!confirm) return 'asked';
    await page.click('button[type=submit]');
    await page.waitForLoadState();
  }
  return 'signed in';
}

async function open(query = '') {
  const page = await (await browser.newContext({ viewport: { width: 1280, height: 800 } }))
    .newPage();
  await signIn(page);
  const said = { bad: [], out: [] };
  page.on('console', (m) => {
    const text = m.text();
    if (m.type() === 'error' || (m.type() === 'warning' && !/canvas configured/.test(text)))
      said.bad.push(m.type() + ': ' + text);
    else said.out.push(text);
  });
  page.on('pageerror', (e) => said.bad.push('page: ' + e.message));
  await page.goto(site + query);
  await page.waitForFunction(() => /first frame|Schevana stopped|not available|lacks/
                             .test(document.getElementById('boot').innerText),
                             null, { timeout: 120000 });
  const boot = await page.evaluate(() => document.getElementById('boot').innerText);
  return { page, said, boot };
}

const frames = (page) => page.evaluate(() => Module.web.frames || 0);

// Types a form at the REPL and returns the line it writes that starts with
// tag, or null if none comes within ms.
async function repl(page, said, tag, form, ms = 20000) {
  const before = said.out.length;
  await page.mouse.click(400, 400);
  await page.keyboard.type(form, { delay: 2 });
  await page.keyboard.press('Enter');
  for (let waited = 0; waited < ms; waited += 200) {
    const line = said.out.slice(before).find((l) => l.startsWith(tag));
    if (line) return line;
    await page.waitForTimeout(200);
  }
  return null;
}

// Waits until the desktop's first REPL answers: it opens after the first
// frame, as the desktop's apps load.
async function replReady(page, said) {
  for (let i = 0; i < 15; i++) {
    if (await repl(page, said, 'web-test-ready', say('web-test-ready', '1'), 2000)) return true;
    await page.keyboard.press('Control+l');
  }
  return false;
}

const say = (tag, x) =>
  `(let ([p (console-output-port)]) (display "${tag} " p) (write ${x} p) (newline p) (flush-output-port p))`;

{
  const { page, said, boot } = await open('?checkheap');
  await check("the page boots to its first frame with Chez's heap check on, and says no error",
    async () => {
      await page.waitForTimeout(2000);
      const bad = said.bad.concat(boot.split('\n').filter((l) => /!!!|heap check|stopped|error/i.test(l)));
      return (boot.includes('first frame') && bad.length === 0) || bad.concat([boot]).join('\n');
    });
  await check('frames keep coming while the desktop shows the Clock', async () => {
    const a = await frames(page);
    await page.waitForTimeout(3000);
    const b = await frames(page);
    return b - a >= 2 || `${b - a} frames in 3 s`;
  });
  await check('a form typed at the REPL is evaluated', async () => {
    if (!await replReady(page, said)) return 'the REPL never answered';
    const line = await repl(page, said, 'web-test', say('web-test', '(* 6 7)'));
    return line === 'web-test 42' || String(line);
  });
  await check('a compute shader gives the same words on WebGPU as on its twin, ' +
              'its 32-bit arithmetic wrapping', async () => {
    const form = `(begin (define-compute-shader (web-test-mix x y) ([out fx-buffer write] [k fixnum] [f flonum]) (let* ([a (fx* (fx+ x k) 1103515245)] [b (fxxor a (fxsrl a 13))]) (fx-set! out x (fx+ (fxsll b 3) (fxsra a 5) (fxquotient a (fx+ x 1)) (fxmod a 7) (fxnot x) (fx- 0 a) (flonum->fixnum (flfloor (fl* f (fixnum->flonum (fxand b 1023))))) (if (fx< a 0) 1 2) (do-bounded 8 ([i 0 (fx+ i 1)] [s 0 (fx+ s (fx* i x))]) ((fx>= i 5) s)))))) (define web-test-out (make-gpu-buffer 256)) (gpu-compute! web-test-mix 256 1 web-test-out 2147483000 0.37) (define web-test-device (gpu-buffer-read! web-test-out)) (define web-test-twin (make-bytevector 1024 0)) (let ([run (twin-procedure web-test-mix)]) (do ([x 0 (+ x 1)]) ((= x 256)) (run x 0 256 1 web-test-twin 2147483000 0.37))) ${say('web-test-shader', '(list (bytevector-length web-test-device) (let loop ([i 0] [n 0]) (if (= i 256) n (loop (+ i 1) (if (= (bytevector-s32-native-ref web-test-device (* 4 i)) (bytevector-s32-native-ref web-test-twin (* 4 i))) n (+ n 1))))))')})`;
    const line = await repl(page, said, 'web-test-shader', form);
    return line === 'web-test-shader (1024 0)' ||
      `${line} (the bytes read, and how many words differ)\n${said.bad.join('\n')}`;
  });
  await page.close();
}

{
  const { page, said, boot } = await open('?arg=demo');
  await check('Boids 3D runs its compute shaders with no WebGPU error, and keeps drawing',
    async () => {
      if (!boot.includes('first frame')) return boot;
      if (!await replReady(page, said)) return 'the REPL never answered';
      const started = await repl(page, said, 'web-test-boids',
        `(begin (import (demo boids3d)) (boids3d) ${say('web-test-boids', "'started")})`);
      if (started !== 'web-test-boids started') return 'Boids 3D did not start: ' + started;
      await page.waitForTimeout(3000);
      const a = await frames(page);
      await page.waitForTimeout(2000);
      const b = await frames(page);
      const bad = said.bad.filter((l) => /WebGPU|left out|unbound|web_gpu_run|fence/.test(l));
      return (b - a >= 30 && bad.length === 0) || `${b - a} frames in 2 s\n${bad.join('\n')}`;
    });
  await page.close();
}

{
  const { page, said } = await open();
  await check("a file written in Schevana's home is kept on the server, in the user's home",
    async () => {
      if (!await replReady(page, said)) return 'the REPL never answered';
      const wrote = await repl(page, said, 'web-test-wrote', `(let ([d (string-append (getenv "HOME") "/.schevana.d")]) (unless (file-directory? d) (mkdir d)) (call-with-output-file (string-append d "/note.txt") (lambda (p) (display "kept" p)) 'replace) ${say('web-test-wrote', 'd')})`);
      if (!wrote) return 'the REPL never wrote the file';
      for (let i = 0; i < 20; i++) {
        if (homeFile('.schevana.d', 'note.txt')) return true;
        await page.waitForTimeout(250);
      }
      return 'not on the server after 5 s';
    });
  await check("a file written into the home over WebDAV, as a mounted home writes it, " +
              'reaches the running page', async () => {
    const put = await fetch(site + 'dav/from-outside.txt', { method: 'PUT', body: 'mounted',
      headers: { Authorization: 'Basic ' + Buffer.from('hannes:hannes').toString('base64') } });
    if (put.status !== 201) return 'PUT answered ' + put.status;
    for (let i = 0; i < 20; i++) {
      const line = await repl(page, said, 'web-test-outside', say('web-test-outside',
        `(let ([f (string-append (getenv "HOME") "/from-outside.txt")]) (and (file-exists? f) (call-with-input-file f get-line)))`), 2000);
      if (line === 'web-test-outside "mounted"') return true;
      await page.waitForTimeout(1000);
    }
    return 'not in the page after 20 s';
  });
  await check("the page's log reaches its server, which shows it to an admin", async () => {
    const rows = await (await page.request.get(site + 'clients.json')).json();
    const mine = rows.find((r) => r.user === 'hannes' && r.open);
    return (mine && mine.state === 'up' && mine.fps > 0) || JSON.stringify(rows);
  });
  await check("a change to Schevana's own code goes to the user's copy of the " +
              'library, in their home on the server', async () => {
    const done = await repl(page, said, 'web-test-change', say('web-test-change', `(self-change! '(schevana apps clock) "(open-window \\"Clock\\"" "(open-window \\"Clock, changed\\"")`), 120000);
    if (!done) return 'self-change! never answered';
    const changed = await repl(page, said, 'web-test-self', say('web-test-self', '(window-title (clock))'));
    if (changed !== 'web-test-self "Clock, changed"') return changed || 'no answer';
    for (let i = 0; i < 20; i++) {
      if (homeFile('.schevana.d', 'lib', 'schevana', 'apps', 'clock.sls')) return true;
      await page.waitForTimeout(250);
    }
    return 'no copy on the server after 5 s';
  });
  const second = await (await browser.newContext()).newPage();
  await check('signing in while that session reports asks first, and going on ' +
              'signs the other window out, which says so', async () => {
    const asked = await signIn(second, false);
    if (asked !== 'asked') return 'the form did not ask';
    await signIn(second, true);
    await page.waitForFunction(() => document.getElementById('gone').style.display === 'grid',
                               null, { timeout: 10000 });
    const text = await page.evaluate(() => document.getElementById('gone').innerText);
    return /signed in from another window/.test(text) || text;
  });
  await check('the new session boots with the home the other one kept', async () => {
    await second.goto(site);
    await second.waitForFunction(() => document.getElementById('boot').innerText.includes('first frame'),
                                 null, { timeout: 120000 });
    const lines = [];
    second.on('console', (m) => lines.push(m.text()));
    await second.mouse.click(400, 400);
    await second.waitForTimeout(3000);
    await second.keyboard.type(say('web-test-home', `(call-with-input-file (string-append (getenv "HOME") "/.schevana.d/note.txt") get-line)`), { delay: 2 });
    await second.keyboard.press('Enter');
    for (let i = 0; i < 40; i++) {
      const line = lines.find((l) => l.startsWith('web-test-home'));
      if (line) return line === 'web-test-home "kept"' || line;
      await second.waitForTimeout(250);
    }
    return 'no answer';
  });
  await check("and runs the user's copy of the code, not the tree's", async () => {
    const lines = [];
    second.on('console', (m) => lines.push(m.text()));
    await second.keyboard.type(say('web-test-copy', `(begin (for-each close-window! (filter (lambda (w) (eq? (window-app w) 'clock)) *windows*)) (window-title (clock)))`), { delay: 2 });
    await second.keyboard.press('Enter');
    for (let i = 0; i < 80; i++) {
      const line = lines.find((l) => l.startsWith('web-test-copy'));
      if (line) return line === 'web-test-copy "Clock, changed"' || line;
      await second.waitForTimeout(250);
    }
    return 'no answer';
  });
  await check('the launcher signs out, which ends the session and takes the page ' +
              'to the sign-in form', async () => {
    await second.mouse.click(640, 400);
    await second.keyboard.press('F1');
    await second.waitForTimeout(500);
    await second.keyboard.type('Sign out', { delay: 20 });
    await second.waitForTimeout(300);
    await second.keyboard.press('Enter');
    await second.waitForURL(/\/login$/, { timeout: 15000 });
    const who = await (await second.request.get(site + 'session')).json();
    return who.reason === 'login' || JSON.stringify(who);
  });
}

await browser.close();
server.kill();
rmSync(data, { recursive: true, force: true });
console.log(failed ? `${failed} check(s) FAILED` : 'all checks passed');
process.exit(failed ? 1 : 0);
