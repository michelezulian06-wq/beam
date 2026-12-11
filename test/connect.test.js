/* Direct mode asks Chrome once: while the "Allow remote debugging?" question
 * is up (here: a server that accepts the connection and never answers the
 * handshake), every command waits on that one request instead of opening
 * another, and a refusal is not asked again by itself. */
'use strict';
const net = require('net');
const fs = require('fs');
const os = require('os');
const path = require('path');

if (typeof WebSocket !== 'function') { console.log('- connect: skipped (Node < 22)'); process.exit(0); }

const HOME = fs.mkdtempSync(path.join(os.tmpdir(), 'beam-connect-'));
process.env.BEAM_CHROME_DATA = HOME;
process.env.BEAM_ALLOW_MS = '300';
const { Direct } = require('../server/direct');

let fail = 0;
const ok = (name, cond, extra) => {
  if (!cond) fail++;
  console.log((cond ? '✓ ' : '✗ ') + name + (cond || extra == null ? '' : '  ' + String(extra).slice(0, 300)));
};

(async () => {
  const socks = [];
  let mode = 'hang';
  const srv = net.createServer((s) => { socks.push(s); if (mode === 'refuse') s.destroy(); });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  fs.writeFileSync(path.join(HOME, 'DevToolsActivePort'), srv.address().port + '\n/devtools/browser/x\n');
  const d = new Direct(HOME, 1);
  const errs = [];
  for (let i = 0; i < 4; i++) {
    try { await d.browser(); } catch (e) { errs.push(String(e.message)); }
  }
  ok('commands while Chrome asks wait on one request', socks.length === 1, socks.length + ' connections');
  ok('… and say to click Allow', errs.length === 4 && errs.every((e) => /click Allow/.test(e)), errs.join(' | '));
  /* the person says no */
  mode = 'refuse';
  socks[0].destroy();
  await new Promise((r) => setTimeout(r, 200));
  try { await d.browser(); } catch (e) {}
  ok('after a refusal a command does not ask again', socks.length === 1, socks.length + ' connections');
  try { await d.browser(true); } catch (e) {}
  ok('Collega ora asks again', socks.length === 2, socks.length + ' connections');
  srv.close();
  fs.rmSync(HOME, { recursive: true, force: true });
  console.log(fail ? `\n${fail} failed` : '\nall tests passed');
  process.exit(fail ? 1 : 0);
})();
