/* Managed profiles, end to end: a real hub starts a real headless Chrome on a
 * throwaway profile and drives a local page through the CLI. Checks that the
 * same agent answers (snap, fields), that clicks and keys are real input
 * events, that a confirm() is reported and answered, that a screenshot is
 * taken with nobody looking, and that the approval guard holds a "Salva"
 * click until the app says yes. Skipped when Chrome is not installed. */
'use strict';
const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, execFile } = require('child_process');
const { chromeBinary } = require('../server/chrome');

if (!chromeBinary() || typeof WebSocket !== 'function') {
  console.log('- managed profiles: skipped (no Chrome, or Node < 22)');
  process.exit(0);
}

const PORT = 10000 + (process.pid % 900);
const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'beam-managed-'));
const ENV = Object.assign({}, process.env, { BEAM_PORT: String(PORT), BEAM_HOME: HOME, BEAM_CHROME_DATA: HOME, BEAM_SESSION: 'mt' });
delete ENV.BEAM_PROFILE;
const BEAM = path.join(__dirname, '..', 'bin', 'beam');
const TOKEN = () => fs.readFileSync(path.join(HOME, 'token'), 'utf8').trim();

let fail = 0;
const ok = (name, cond, extra) => {
  if (!cond) fail++;
  console.log((cond ? '✓ ' : '✗ ') + name + (cond || extra == null ? '' : '  ' + String(extra).slice(0, 300)));
};

const PAGE = `<!doctype html><title>start</title>
<form onsubmit="event.preventDefault(); document.title='submitted:' + document.getElementById('nome').value.length">
<label for=nome>Nome</label><input id=nome name=nome>
<label for=pw>Password</label><input id=pw type=password name=pw>
<input type=submit value=Entra>
</form>
<button id=save onclick="document.title='saved:' + event.isTrusted">Salva</button>
<button id=del onclick="document.title = confirm('Eliminare davvero?') ? 'deleted' : 'kept'">Elimina</button>
<script>document.getElementById('nome').addEventListener('keydown', e => { window.lastKey = e.key + ':' + e.isTrusted; });</script>`;

const site = http.createServer((req, res) => { res.writeHead(200, { 'content-type': 'text/html' }); res.end(PAGE); });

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

const server = spawn(process.execPath, [path.join(__dirname, '..', 'server', 'server.js')], { env: ENV, stdio: 'ignore' });
const done = async (code) => {
  await beam(['managed', 'stop', 't1']);
  try { server.kill(); } catch (e) {}
  site.close();
  fs.rmSync(HOME, { recursive: true, force: true });
  process.exit(code);
};
process.on('uncaughtException', (e) => { console.log('✗ ' + e.message); done(1); });

(async () => {
  await new Promise((r) => site.listen(0, '127.0.0.1', r));
  const url = 'http://127.0.0.1:' + site.address().port + '/';
  for (let i = 0; i < 50; i++) {
    await new Promise((res) => setTimeout(res, 100));
    try { if (TOKEN() && (await hub('/health'))) break; } catch (e) {}
  }

  let r = await beam(['managed', 'new', 't1', 'test profile']);
  ok('a managed profile is created', r.code === 0 && fs.existsSync(path.join(HOME, 'managed', 't1')), r.out);

  r = await beam(['profiles']);
  ok('beam profiles lists it', /t1\s+off/.test(r.out), r.out);

  r = await beam(['open', url, '--profile', 't1', '--json']);
  ok('open starts a headless Chrome and loads the page', r.code === 0 && /"title": "start"/.test(r.out), r.out);

  r = await beam(['snap']);
  ok('the session follows the profile: snap with no --profile', /button "Salva"/.test(r.out) && /input:password "Password"/.test(r.out), r.out);

  r = await beam(['click', 'text=Salva']);
  ok('a click is a real one', /real click/.test(r.out), r.out);
  r = await beam(['info', '--json']);
  ok('the page saw isTrusted = true', /saved:true/.test(r.out), r.out);

  r = await beam(['press', 'Enter', 'css=#nome', '--text', 'Ciao mondo']);
  r = await beam(['info', '--json']);
  ok('press --text types for real and Enter submits the form', /submitted:10/.test(r.out), r.out);

  r = await beam(['click', 'text=Elimina']);
  ok('a confirm() is reported, not hung on', /confirm dialog is open/.test(r.out), r.out);
  r = await beam(['snap']);
  ok('commands wait for the answer', r.code !== 0 && /beam dialog/.test(r.out), r.out);
  r = await beam(['dialog', 'dismiss', '--json']);
  ok('beam dialog dismiss answers it', /"dismissed": true/.test(r.out), r.out);
  r = await beam(['info', '--json']);
  ok('and the page got false', /"title": "kept"/.test(r.out), r.out);

  r = await beam(['shot']);
  const file = r.out.trim().split('\n')[0];
  ok('a screenshot of a headless tab', fs.existsSync(file) && fs.statSync(file).size > 1000, r.out);
  try { fs.unlinkSync(file); } catch (e) {}

  /* the guard: no app polling → refused at once */
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({ guard: true }));
  await beam(['snap']);
  r = await beam(['click', '@3']);
  ok('guard on, app closed: a "Salva" click is refused', r.code !== 0 && /Beam app is not running/.test(r.out), r.out);

  /* the app polls, sees the approval, says yes */
  let poll = setInterval(() => hub('/state', null, { 'x-beam-app': '1' }), 300);
  await hub('/state', null, { 'x-beam-app': '1' });
  const clicking = beam(['click', '@3']);
  let approval = null;
  for (let i = 0; i < 50 && !approval; i++) {
    await new Promise((res) => setTimeout(res, 200));
    const st = await hub('/state', null, { 'x-beam-app': '1' });
    approval = st && st.approvals && st.approvals[0];
  }
  ok('the click waits in /state as an approval', approval && /Salva/.test(approval.label), JSON.stringify(approval));
  if (approval) await hub('/approve', { id: approval.id, allow: true });
  r = await clicking;
  ok('approved: the click goes through', r.code === 0 && /clicked/.test(r.out), r.out);

  const refusing = beam(['click', 'text=Salva']);
  approval = null;
  for (let i = 0; i < 50 && !approval; i++) {
    await new Promise((res) => setTimeout(res, 200));
    const st = await hub('/state', null, { 'x-beam-app': '1' });
    approval = st && st.approvals && st.approvals[0];
  }
  if (approval) await hub('/approve', { id: approval.id, allow: false });
  r = await refusing;
  ok('refused: the click does not happen', r.code !== 0 && /refused/.test(r.out), r.out);
  clearInterval(poll);

  const st = await hub('/state', null);
  ok('/state carries the activity log, with no typed values', st && st.events.length > 5 &&
    !JSON.stringify(st.events).includes('Ciao mondo'), st && JSON.stringify(st.events.slice(-3)));

  r = await beam(['end']);
  ok('beam end closes the session', /session mt ended/.test(r.out), r.out);

  console.log(fail ? `\n${fail} failed` : '\nall tests passed');
  await done(fail ? 1 : 0);
})();
