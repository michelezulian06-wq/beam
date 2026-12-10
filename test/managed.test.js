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
<a id=dl href="/file.txt">Scarica il file</a>
<script>document.getElementById('nome').addEventListener('keydown', e => { window.lastKey = e.key + ':' + e.isTrusted; });</script>`;

/* the download lands in the real ~/Downloads (managed profiles save there): a
   name of its own, removed at the end */
const DL_NAME = 'beam-test-' + process.pid + '.txt';
const site = http.createServer((req, res) => {
  if (req.url === '/file.txt') {
    res.writeHead(200, { 'content-type': 'text/plain', 'content-disposition': 'attachment; filename="' + DL_NAME + '"' });
    return res.end('ciao dal test\n');
  }
  res.writeHead(200, { 'content-type': 'text/html' }); res.end(PAGE);
});

function raw(pathname) {
  return new Promise((resolve) => {
    http.get({ host: '127.0.0.1', port: PORT, path: pathname, headers: { 'x-beam-token': TOKEN() } }, (res) => {
      const parts = [];
      res.on('data', (c) => parts.push(c));
      res.on('end', () => resolve({ status: res.statusCode, type: res.headers['content-type'], body: Buffer.concat(parts) }));
    }).on('error', () => resolve(null));
  });
}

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

  /* downloads: the click says so, `downloads --wait` gives the file */
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({ guard: false }));
  r = await beam(['click', 'text=Scarica il file']);
  ok('a click that downloads says → download', /→ download: beam-test-/.test(r.out), r.out);
  r = await beam(['downloads', '--wait', '20']);
  const dlFile = (/(\/\S*beam-test-\d+[^\s]*\.txt)/.exec(r.out) || [])[1];
  ok('downloads --wait gives the finished file', /✓ beam-test-/.test(r.out) && dlFile && fs.existsSync(dlFile) &&
    fs.readFileSync(dlFile, 'utf8').includes('ciao dal test'), r.out);
  if (dlFile) { try { fs.unlinkSync(dlFile); } catch (e) {} }
  let stD = await hub('/state', null);
  ok('the download is in the activity log, with its file', stD && stD.events.some((e) => e.op === 'download' && e.file), stD && JSON.stringify(stD.events.slice(-2)));

  /* timeline pictures, taken after the answer */
  await beam(['nav', url]);
  await new Promise((res) => setTimeout(res, 1500));
  stD = await hub('/state', null);
  const pic = stD && stD.events.slice().reverse().find((e) => e.thumb);
  const img = pic && await raw('/thumb/' + pic.n);
  ok('an action leaves a picture for the timeline', img && img.status === 200 && img.type === 'image/jpeg' && img.body.length > 500 &&
    img.body[0] === 0xff && img.body[1] === 0xd8, pic ? img && img.status : 'no event with a picture');

  /* pause: only the app sets it, and it stops every page command */
  let pz = await hub('/pause', { on: true });
  ok('the CLI cannot pause Beam', pz && pz.ok === false, JSON.stringify(pz));
  pz = await hub('/pause', { on: true }, { 'x-beam-app': '1' });
  r = await beam(['snap']);
  ok('paused: commands are refused', pz && pz.paused === true && r.code !== 0 && /paused/.test(r.out), r.out);
  await hub('/pause', { on: false }, { 'x-beam-app': '1' });
  r = await beam(['snap']);
  ok('resumed: commands go through', r.code === 0, r.out);

  /* a profile the person blocked, then one that asks first */
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({ access: { 'managed:t1': 'block' } }));
  r = await beam(['snap']);
  ok('a blocked profile refuses commands', r.code !== 0 && /blocked Beam from the profile/.test(r.out), r.out);
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({ access: { 'managed:t1': 'ask' } }));
  poll = setInterval(() => hub('/state', null, { 'x-beam-app': '1' }), 300);
  await hub('/state', null, { 'x-beam-app': '1' });
  const asking = beam(['snap']);
  approval = null;
  for (let i = 0; i < 50 && !approval; i++) {
    await new Promise((res) => setTimeout(res, 200));
    const s2 = await hub('/state', null, { 'x-beam-app': '1' });
    approval = s2 && s2.approvals && s2.approvals[0];
  }
  ok('a profile that asks first waits for the person', approval && approval.kind === 'access', JSON.stringify(approval));
  if (approval) await hub('/approve', { id: approval.id, allow: true });
  r = await asking;
  const again = await beam(['snap']);
  ok('allowed once: the session goes on without asking again', r.code === 0 && again.code === 0, r.out + again.out);
  clearInterval(poll);
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({}));

  /* Claude Code in the app asks the person through beam_permit */
  const permitCall = (input) => new Promise((resolve) => {
    const env = Object.assign({}, ENV, { BEAM_PERMIT: '1' });
    const p = spawn(process.execPath, [path.join(__dirname, '..', 'bin', 'beam-mcp')], { env });
    let o = '';
    p.stdout.on('data', (d) => {
      o += d;
      const line = o.split('\n').find((l) => l.includes('"id":7'));
      if (line) { p.kill(); resolve(JSON.parse(JSON.parse(line).result.content[0].text)); }
    });
    p.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 7, method: 'tools/call', params: { name: 'beam_permit', arguments: input } }) + '\n');
  });
  const answer = async (allow) => {
    let ap = null;
    for (let i = 0; i < 50 && !ap; i++) {
      await new Promise((res) => setTimeout(res, 200));
      const s2 = await hub('/state', null, { 'x-beam-app': '1' });
      ap = s2 && s2.approvals && s2.approvals.find((x) => x.kind === 'tool');
    }
    if (ap) await hub('/approve', { id: ap.id, allow });
    return ap;
  };
  poll = setInterval(() => hub('/state', null, { 'x-beam-app': '1' }), 300);
  await hub('/state', null, { 'x-beam-app': '1' });
  let verdict = await permitCall({ tool_name: 'Bash', input: { command: 'ls -la ~/Desktop | head -5 && git log --oneline -3 2>/dev/null' } });
  ok('reading needs no card: shell commands that only look', verdict.behavior === 'allow', JSON.stringify(verdict));
  verdict = await permitCall({ tool_name: 'Edit', input: { file_path: '/Users/x/progetto/style.css', old_string: 'a', new_string: 'b' } });
  ok('… nor editing a local file', verdict.behavior === 'allow', JSON.stringify(verdict));
  let asked = permitCall({ tool_name: 'Bash', input: { command: 'git push origin main' } });
  const card = await answer(true);
  verdict = await asked;
  ok('a risky command becomes a card in the app', card && card.label === 'git push origin main' && card.what === 'Bash', JSON.stringify(card));
  ok('… and "Consenti" lets it run, input unchanged', verdict.behavior === 'allow' && verdict.updatedInput.command === 'git push origin main', JSON.stringify(verdict));
  asked = permitCall({ tool_name: 'Bash', input: { command: 'curl -X POST -d x=1 https://example.com/' } });
  await answer(false);
  verdict = await asked;
  ok('"Rifiuta" denies it, with a reason for Claude', verdict.behavior === 'deny' && /refused/.test(verdict.message), JSON.stringify(verdict));
  clearInterval(poll);
  await new Promise((res) => setTimeout(res, 11000));
  verdict = await permitCall({ tool_name: 'Edit', input: { file_path: '/Users/x/.zshrc', old_string: 'a', new_string: 'b' } });
  ok('with the app closed it is denied at once', verdict.behavior === 'deny' && /not open/.test(verdict.message), JSON.stringify(verdict));

  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({ profileNotes: { 'managed:t1': 'the test shop:  orders and invoices' } }));
  r = await beam(['profiles']);
  ok('a profile description shows in beam profiles', /use it for: the test shop: orders and invoices/.test(r.out), r.out);
  fs.writeFileSync(path.join(HOME, 'config.json'), JSON.stringify({}));

  r = await beam(['end']);
  ok('beam end closes the session', /session mt ended/.test(r.out), r.out);

  console.log(fail ? `\n${fail} failed` : '\nall tests passed');
  await done(fail ? 1 : 0);
})();
