/* Direct mode, end to end, on a throwaway Chrome started with remote
 * debugging in a temporary data dir (the hub finds its DevToolsActivePort
 * there, as it does in the person's own Chrome): ⌥click marks an element and
 * the hub hears it, `beam here` binds to the tab the person used, `beam fetch`
 * talks to a fake WordPress REST API with the login nonce, and a write waits
 * for approval. Skipped when Chrome is not installed. */
'use strict';
const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, execFile } = require('child_process');
const { chromeBinary } = require('../server/chrome');
const { connect } = require('../server/managed');

if (!chromeBinary() || typeof WebSocket !== 'function') {
  console.log('- direct mode: skipped (no Chrome, or Node < 22)');
  process.exit(0);
}

const PORT = 11000 + (process.pid % 900);
const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'beam-direct-'));
const ENV = Object.assign({}, process.env, { BEAM_PORT: String(PORT), BEAM_HOME: HOME, BEAM_CHROME_DATA: HOME, BEAM_SESSION: 'dt' });
delete ENV.BEAM_PROFILE;
const BEAM = path.join(__dirname, '..', 'bin', 'beam');
const TOKEN = () => fs.readFileSync(path.join(HOME, 'token'), 'utf8').trim();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let fail = 0;
const ok = (name, cond, extra) => {
  if (!cond) fail++;
  console.log((cond ? '✓ ' : '✗ ') + name + (cond || extra == null ? '' : '  ' + String(extra).slice(0, 400)));
};

const PAGE = `<!doctype html><html><head><title>Pagina WP</title>
<link rel="alternate" type="application/json" href="/wp-json/wp/v2/pages/7"></head>
<body class="page-template-default page page-id-7">
<div class="wp-block-buttons"><div class="wp-block-button"><a id=cta class="wp-block-button__link" href="/altro"
 style="position:absolute;left:20px;top:20px;width:160px;height:40px;background:#123456;color:#fff;border-radius:4px">Scopri di più</a></div></div>
</body></html>`;

let posted = null;
const site = http.createServer((req, res) => {
  if (req.url.startsWith('/wp-admin/admin-ajax.php?action=rest-nonce')) { res.writeHead(200); return res.end('abc123def0'); }
  if (req.url.startsWith('/wp-json/wp/v2/pages/7')) {
    if (req.method === 'POST') {
      let b = '';
      req.on('data', (c) => { b += c; });
      return req.on('end', () => {
        posted = { nonce: req.headers['x-wp-nonce'], type: req.headers['content-type'], body: b };
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ id: 7, updated: true }));
      });
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    return res.end(JSON.stringify({ id: 7, content: { raw: '<!-- wp:button --><div class="wp-block-button"><a class="wp-block-button__link">Scopri di più</a></div><!-- /wp:button -->' } }));
  }
  res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
  res.end(PAGE);
});

function beam(args) {
  return new Promise((resolve) => {
    execFile(process.execPath, [BEAM].concat(args), { env: ENV, timeout: 60000 }, (err, stdout, stderr) => {
      resolve({ code: err ? err.code || 1 : 0, out: String(stdout) + String(stderr) });
    });
  });
}

function hub(pathname, body, headers) {
  return new Promise((resolve) => {
    const req = http.request({ host: '127.0.0.1', port: PORT, path: pathname, method: body ? 'POST' : 'GET',
      headers: Object.assign({ 'x-beam-token': TOKEN(), 'content-type': 'application/json' }, headers || {}) }, (res) => {
      let b = '';
      res.on('data', (c) => { b += c; });
      res.on('end', () => { try { resolve(JSON.parse(b)); } catch (e) { resolve(null); } });
    });
    req.on('error', () => resolve(null));
    req.end(body ? JSON.stringify(body) : undefined);
  });
}

let chrome = null, server = null;
const done = (code) => {
  try { server && server.kill(); } catch (e) {}
  /* the relay this test started */
  try { const s = require('net').createConnection(path.join(HOME, 'relay.sock')); s.on('error', () => {}); s.on('connect', () => s.end('{"relay":"quit"}\n')); } catch (e) {}
  try { chrome && chrome.kill('SIGKILL'); } catch (e) {}
  site.close();
  setTimeout(() => { try { fs.rmSync(HOME, { recursive: true, force: true }); } catch (e) {} process.exit(code); }, 300);
};
process.on('uncaughtException', (e) => { console.log('✗ ' + e.message); done(1); });

(async () => {
  await new Promise((r) => site.listen(0, '127.0.0.1', r));
  const url = 'http://127.0.0.1:' + site.address().port + '/';
  chrome = spawn(chromeBinary(), ['--headless=new', '--remote-debugging-port=0', '--user-data-dir=' + HOME,
    '--no-first-run', '--no-default-browser-check', '--window-size=1000,700', url], { stdio: 'ignore' });
  const portFile = path.join(HOME, 'DevToolsActivePort');
  for (let i = 0; i < 100 && !fs.existsSync(portFile); i++) await sleep(100);
  ok('the test Chrome has remote debugging on', fs.existsSync(portFile));

  server = spawn(process.execPath, [path.join(__dirname, '..', 'server', 'server.js')], { env: ENV, stdio: 'ignore' });
  for (let i = 0; i < 50; i++) { await sleep(100); if (fs.existsSync(path.join(HOME, 'token')) && await hub('/health')) break; }

  let r = await beam(['direct', 'connect']);
  ok('the hub connects to Chrome directly', /"connected": true/.test(r.out), r.out);
  let st = null;
  for (let i = 0; i < 30; i++) { st = await hub('/state'); if (st && st.direct && st.direct.picker) break; await sleep(200); }
  ok('the picker is on in every tab', st && st.direct && st.direct.picker, JSON.stringify(st && st.direct));

  /* the person: ⌥click on the button, in their own tab */
  const [port, wsPath] = fs.readFileSync(portFile, 'utf8').trim().split('\n');
  const me = await connect('ws://127.0.0.1:' + port.trim() + wsPath.trim());
  const page = (await me.call('Target.getTargets', {})).targetInfos.find((t) => t.type === 'page' && t.url.startsWith(url));
  const { sessionId } = await me.call('Target.attachToTarget', { targetId: page.targetId, flatten: true });
  await sleep(500);
  for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) {
    await me.call('Input.dispatchMouseEvent', { type, x: 60, y: 40, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: 1, modifiers: 1 }, sessionId);
  }
  await sleep(500);
  const where = await me.call('Runtime.evaluate', { expression: 'location.pathname + "|" + !!document.querySelector("beam-pick") + "|" + typeof window.__beamPick', returnByValue: true }, sessionId);
  ok('⌥click does not follow the link, and the page sees no Beam global', /^\/\|true\|undefined$/.test(where.result.value), where.result.value);

  r = await beam(['picked']);
  ok('beam picked lists the ⌥clicked element', /① a#cta «Scopri di più»/.test(r.out) && /css=#cta/.test(r.out), r.out);
  ok('… with its WordPress post, blocks and REST path', /post 7/.test(r.out) && /blocks button < buttons/.test(r.out) && /rest \/wp-json\/wp\/v2\/pages\/7/.test(r.out), r.out);
  st = await hub('/state');
  ok('/state carries the picks for the app', st && st.picks && st.picks.length === 1 && /Scopri/.test(st.picks[0].what), JSON.stringify(st && st.picks));

  r = await beam(['here']);
  ok('beam here binds to the tab the person used', /working in the person's own tab now: Pagina WP/.test(r.out) && /①/.test(r.out), r.out);
  ok('… and says how the person wants changes made', /how to change things \(the person's setting: auto\)/.test(r.out), r.out);
  r = await beam(['text', '--max', '200']);
  ok('later commands act in that tab', /Scopri di più/.test(r.out), r.out);

  r = await beam(['fetch', '/wp-json/wp/v2/pages/7?context=edit']);
  ok('beam fetch reads the page through REST', /^200 GET .*\/wp-json\/wp\/v2\/pages\/7\?context=edit/.test(r.out) && /wp:button/.test(r.out), r.out);
  const outFile = path.join(HOME, 'page.json');
  r = await beam(['fetch', '/wp-json/wp/v2/pages/7?context=edit', '--out', outFile]);
  ok('--out writes the whole body to a file', fs.existsSync(outFile) && JSON.parse(fs.readFileSync(outFile, 'utf8')).id === 7, r.out);

  /* a write waits for the person when they asked for approvals */
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({ guard: true, workMode: 'background' }));
  const poll = setInterval(() => hub('/state', null, { 'x-beam-app': '1' }), 300);
  await hub('/state', null, { 'x-beam-app': '1' });
  fs.writeFileSync(path.join(HOME, 'body.json'), JSON.stringify({ content: '<!-- wp:button {"style":{"border":{"radius":"30px"}}} /-->' }));
  const writing = beam(['fetch', '/wp-json/wp/v2/pages/7', '--body', '@' + path.join(HOME, 'body.json')]);
  let approval = null;
  for (let i = 0; i < 50 && !approval; i++) { await sleep(200); const s2 = await hub('/state', null, { 'x-beam-app': '1' }); approval = s2 && s2.approvals && s2.approvals[0]; }
  ok('a POST through the API waits for approval', approval && /^POST \/wp-json\/wp\/v2\/pages\/7/.test(approval.label), JSON.stringify(approval));
  ok('… and has not reached the site yet', posted === null);
  if (approval) await hub('/approve', { id: approval.id, allow: true });
  r = await writing;
  clearInterval(poll);
  ok('approved: it is sent as JSON with the WordPress nonce', r.code === 0 && posted && posted.nonce === 'abc123def0' &&
    /application\/json/.test(posted.type) && /radius/.test(posted.body), r.out + ' ' + JSON.stringify(posted));

  r = await beam(['here']);
  ok('the setting shows up: behind the scenes', /setting: behind the scenes/.test(r.out), r.out);

  r = await beam(['fetch', 'https://example.com/']);
  ok('beam fetch refuses another site', r.code !== 0 && /only talks to the site of the open page/.test(r.out), r.out);

  r = await beam(['picked', '--clear']);
  const marks = await me.call('Runtime.evaluate', { expression: 'document.querySelector("beam-pick") && document.querySelector("beam-pick").shadowRoot', returnByValue: true }, sessionId);
  ok('picked --clear forgets the picks', /nothing picked/.test(r.out), r.out);

  r = await beam(['end']);
  const still = (await me.call('Target.getTargets', {})).targetInfos.some((t) => t.targetId === page.targetId);
  ok('beam end lets the person\'s tab go, without closing it', /ended/.test(r.out) && still, r.out);

  /* a session's tab survives a hub restart: no new window, the old one is not left behind */
  const E2 = Object.assign({}, ENV, { BEAM_SESSION: 'dt2' });
  const beam2 = (args) => new Promise((resolve) => execFile(process.execPath, [BEAM].concat(args), { env: E2, timeout: 60000 },
    (err, stdout, stderr) => resolve({ code: err ? err.code || 1 : 0, out: String(stdout) + String(stderr) })));
  /* the person clicks in another tab of theirs, and a second chat works there */
  const { targetId: t2 } = await me.call('Target.createTarget', { url: url + 'uno' });
  const { sessionId: s2 } = await me.call('Target.attachToTarget', { targetId: t2, flatten: true });
  await sleep(700);
  for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) {
    await me.call('Input.dispatchMouseEvent', { type, x: 400, y: 300, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: 1 }, s2);
  }
  await sleep(300);
  r = await beam2(['here']);
  const pages = async () => (await me.call('Target.getTargets', {})).targetInfos.filter((t) => t.type === 'page');
  const before = await pages();
  ok('a second session works in its tab', /working in the person's own tab now/.test(r.out), r.out);
  server.kill();
  await sleep(500);
  server = spawn(process.execPath, [path.join(__dirname, '..', 'server', 'server.js')], { env: ENV, stdio: 'ignore' });
  for (let i = 0; i < 50; i++) { await sleep(100); if (await hub('/health')) break; }
  r = await beam2(['nav', url + 'due']);
  const after = await pages();
  ok('after a hub restart the session goes on in the same tab', after.length === before.length &&
    after.some((t) => t.targetId === t2 && t.url === url + 'due'),
    r.out + ' ' + after.map((t) => t.url).join(' '));
  const hubLog = fs.readFileSync(path.join(HOME, 'logs', 'hub.log'), 'utf8');
  ok('the restarted hub gets the same Chrome connection back from the relay (no new Allow)',
    /same connection through the relay/.test(hubLog), hubLog.slice(-600));
  await beam2(['end']);

  console.log(fail ? `\n${fail} failed` : '\nall tests passed');
  done(fail ? 1 : 0);
})();
