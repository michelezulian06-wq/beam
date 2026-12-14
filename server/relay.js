/* Beam — the relay that keeps the DevTools connection to the person's Chrome.
 *
 * Chrome asks "Allow?" (Consenti) on every new DevTools connection to the
 * person's own browser. The hub restarts at every update, and each restart
 * used to be a new connection, so a new question. This small process holds
 * the one connection instead: the hub talks to it over a Unix socket
 * (~/.beam/relay.sock, readable only by the person), and when the hub
 * restarts the new one gets the same connection back — no question.
 *
 * Protocol, one JSON object per line:
 *   hub → relay  {"relay":"hello","url":"ws://…"}   reply {"relay":"ready","reused":bool,"version":n}
 *                                                    or {"relay":"error","message":…} and the socket closes
 *   hub → relay  {"relay":"close-chrome"}           drops the Chrome connection (Scollega)
 *   hub → relay  {"relay":"quit"}                   ends the relay
 *   then plain CDP messages both ways. Ids are renumbered, so a late answer
 *   meant for the hub before a restart never reaches the new one.
 *
 * One hub at a time: a new one takes over, the old one is closed. When a hub
 * goes, the sessions it attached are detached and target discovery is turned
 * off, so the next hub finds Chrome as on a fresh connection.
 *
 * It must keep working while its files are replaced by an update: it loads
 * nothing after start. */
'use strict';
const net = require('net');
const fs = require('fs');
const os = require('os');
const path = require('path');

const RELAY_VERSION = 1;
const HOME = process.env.BEAM_HOME || path.join(os.homedir(), '.beam');
const SOCK = path.join(HOME, 'relay.sock');
/* with no hub: Chrome kept this long, then the relay ends */
const ORPHAN_MS = Number(process.env.BEAM_RELAY_ORPHAN_MS || 2 * 60 * 60 * 1000);
/* with no hub and no Chrome connection */
const IDLE_MS = Number(process.env.BEAM_RELAY_IDLE_MS || (process.env.BEAM_CHROME_DATA ? 20000 : 10 * 60 * 1000));

function sockPath(home) { return path.join(home || HOME, 'relay.sock'); }

/* ------------------------------------------------------------ the relay */

function runRelay() {
  const { log } = require('./log');
  const say = log(HOME, 'relay');
  let chrome = null;          // {ws, url}
  let client = null;          // {sock, attached:Set}
  let seq = 0;
  const pending = new Map();  // relay id -> {client, id, method}
  let lonelySince = Date.now();

  function send(c, obj) {
    if (!c || c.sock.destroyed) return;
    try { c.sock.write(JSON.stringify(obj) + '\n'); } catch (e) {}
  }

  function chromeSend(obj) {
    if (chrome && chrome.ws.readyState === 1) chrome.ws.send(JSON.stringify(obj));
  }

  /* what a hub left behind: its sessions, and discovery */
  function cleanUp(c) {
    for (const sid of c.attached) chromeSend({ id: ++seq, method: 'Target.detachFromTarget', params: { sessionId: sid } });
    c.attached.clear();
    if (c.discover) chromeSend({ id: ++seq, method: 'Target.setDiscoverTargets', params: { discover: false } });
    for (const [rid, p] of pending) if (p.client === c) pending.delete(rid);
  }

  function dropChrome(why) {
    if (!chrome) return;
    const ws = chrome.ws;
    chrome = null;
    try { ws.close(); } catch (e) {}
    say('Chrome connection closed: ' + why);
    pending.clear();
    if (client) { try { client.sock.end(); } catch (e) {} }
  }

  function openChrome(url) {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(url);
      let done = false;
      ws.onopen = () => { done = true; chrome = { ws, url }; say('connected to Chrome'); resolve(); };
      ws.onerror = () => { if (!done) { done = true; reject(new Error('cannot reach the managed browser')); } };
      ws.onclose = () => { if (chrome && chrome.ws === ws) dropChrome('Chrome closed it'); };
      ws.onmessage = (ev) => {
        let m;
        try { m = JSON.parse(ev.data); } catch (e) { return; }
        if (m.id != null) {
          const p = pending.get(m.id);
          if (!p) return;
          pending.delete(m.id);
          const sid = p.method === 'Target.attachToTarget' && m.result && m.result.sessionId;
          /* attached for a hub that is gone: let it go at once */
          if (p.client !== client) { if (sid) chromeSend({ id: ++seq, method: 'Target.detachFromTarget', params: { sessionId: sid } }); return; }
          if (sid) p.client.attached.add(sid);
          m.id = p.id;
          return send(client, m);
        }
        if (!client) return;
        if (m.method === 'Target.attachedToTarget' && m.params && m.params.sessionId) client.attached.add(m.params.sessionId);
        if (m.method === 'Target.detachedFromTarget' && m.params && m.params.sessionId) client.attached.delete(m.params.sessionId);
        send(client, m);
      };
    });
  }

  async function hello(c, msg) {
    const url = String(msg.url || '');
    if (chrome && chrome.ws.readyState === 1 && chrome.url === url) {
      say('hub took over the connection (no new Allow)');
      return send(c, { relay: 'ready', reused: true, version: RELAY_VERSION });
    }
    if (chrome) dropChrome('Chrome restarted (new address)');
    try {
      await openChrome(url);
      if (c !== client) return;
      send(c, { relay: 'ready', reused: false, version: RELAY_VERSION });
    } catch (e) {
      say('connection refused: ' + e.message);
      send(c, { relay: 'error', message: e.message });
      try { c.sock.end(); } catch (er) {}
    }
  }

  function onLine(c, line) {
    if (!line) return;
    let m;
    try { m = JSON.parse(line); } catch (e) { return; }
    if (m.relay) {
      if (m.relay === 'hello') return hello(c, m);
      if (m.relay === 'close-chrome') return dropChrome('the hub asked (Scollega)');
      if (m.relay === 'quit') { say('asked to quit'); dropChrome('quit'); return shutdown(); }
      if (m.relay === 'ping') return send(c, { relay: 'pong', version: RELAY_VERSION, chrome: !!chrome });
      return;
    }
    if (c !== client || !chrome) return;
    if (m.method === 'Target.setDiscoverTargets') c.discover = !!(m.params && m.params.discover);
    if (m.method === 'Target.detachFromTarget' && m.params && m.params.sessionId) c.attached.delete(m.params.sessionId);
    const rid = ++seq;
    pending.set(rid, { client: c, id: m.id, method: m.method });
    m.id = rid;
    chromeSend(m);
  }

  const server = net.createServer((sock) => {
    const c = { sock, attached: new Set(), discover: false };
    if (client) {
      const old = client;
      cleanUp(old);
      try { old.sock.end(); } catch (e) {}
    }
    client = c;
    let buf = '';
    sock.setEncoding('utf8');
    sock.on('data', (d) => {
      buf += d;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i);
        buf = buf.slice(i + 1);
        onLine(c, line);
      }
    });
    sock.on('error', () => {});
    sock.on('close', () => {
      if (client !== c) return;
      cleanUp(c);
      client = null;
      lonelySince = Date.now();
    });
  });

  function shutdown() {
    try { server.close(); } catch (e) {}
    try { fs.unlinkSync(SOCK); } catch (e) {}
    process.exit(0);
  }

  setInterval(() => {
    /* its folder is gone (a test's, or ~/.beam removed): nobody can reach it */
    if (!fs.existsSync(SOCK)) { dropChrome('socket removed'); return shutdown(); }
    if (client) return;
    const alone = Date.now() - lonelySince;
    if (chrome && alone > ORPHAN_MS) { dropChrome('no hub for ' + Math.round(alone / 60000) + ' min'); }
    if (!chrome && alone > IDLE_MS) { say('idle, quitting'); shutdown(); }
  }, 30000).unref();

  process.on('SIGTERM', () => { dropChrome('SIGTERM'); shutdown(); });
  process.on('uncaughtException', (e) => { say('crash: ' + (e && e.stack || e)); process.exit(1); });

  fs.mkdirSync(HOME, { recursive: true });
  try { fs.unlinkSync(SOCK); } catch (e) {}
  const old = process.umask(0o077);
  server.listen(SOCK, () => {
    process.umask(old);
    try { fs.chmodSync(SOCK, 0o600); } catch (e) {}
    say('relay ' + RELAY_VERSION + ' listening, pid ' + process.pid);
  });
  server.on('error', (e) => { say('cannot listen: ' + e.message); process.exit(1); });
}

/* ------------------------------------------------------ the hub's side */

/* A WebSocket look-alike over the relay socket: managed.connect() uses it as
   it would use the real one (readyState, send, close, on*, addEventListener). */
class RelaySocket {
  constructor(home, url) {
    this.readyState = 0;
    this.reused = false;
    this.handlers = { close: [] };
    this.onopen = this.onerror = this.onclose = this.onmessage = null;
    this.buf = '';
    const sock = this.sock = net.createConnection(sockPath(home));
    sock.setEncoding('utf8');
    sock.on('connect', () => sock.write(JSON.stringify({ relay: 'hello', url }) + '\n'));
    sock.on('data', (d) => {
      this.buf += d;
      let i;
      while ((i = this.buf.indexOf('\n')) >= 0) {
        const line = this.buf.slice(0, i);
        this.buf = this.buf.slice(i + 1);
        this.line(line);
      }
    });
    sock.on('error', (e) => { this.failed = e; });
    sock.on('close', () => {
      const was = this.readyState;
      this.readyState = 3;
      if (was === 0 && this.onerror) this.onerror(this.failed || new Error('relay closed'));
      if (this.onclose) this.onclose();
      for (const f of this.handlers.close) { try { f(); } catch (e) {} }
    });
  }
  line(line) {
    if (!line) return;
    if (this.readyState === 0) {
      let m;
      try { m = JSON.parse(line); } catch (e) { return; }
      if (m.relay === 'ready') {
        this.readyState = 1;
        this.reused = !!m.reused;
        this.relayVersion = m.version;
        if (this.onopen) this.onopen();
      }
      return;
    }
    if (this.onmessage) this.onmessage({ data: line });
  }
  send(s) { if (this.readyState === 1) this.sock.write(s + '\n'); }
  /* the hub going away: the relay keeps Chrome */
  close() { try { this.sock.end(); } catch (e) {} }
  /* Scollega: the relay drops Chrome too */
  closeChrome() {
    try { this.sock.write(JSON.stringify({ relay: 'close-chrome' }) + '\n'); } catch (e) {}
    this.close();
  }
  addEventListener(type, fn) { (this.handlers[type] = this.handlers[type] || []).push(fn); }
}

/* is a relay listening? */
function ping(home, ms) {
  return new Promise((resolve) => {
    const s = net.createConnection(sockPath(home));
    let buf = '';
    const t = setTimeout(() => { s.destroy(); resolve(null); }, ms || 800);
    s.setEncoding('utf8');
    s.on('connect', () => s.write('{"relay":"ping"}\n'));
    s.on('data', (d) => {
      buf += d;
      const i = buf.indexOf('\n');
      if (i < 0) return;
      clearTimeout(t);
      s.destroy();
      try { resolve(JSON.parse(buf.slice(0, i))); } catch (e) { resolve(null); }
    });
    s.on('error', () => { clearTimeout(t); resolve(null); });
  });
}

/* the relay, started if it is not there; null when it cannot start */
async function ensureRelay(home) {
  let p = await ping(home);
  if (p) return p;
  const { spawn } = require('child_process');
  const env = Object.assign({}, process.env, { BEAM_HOME: home });
  const child = spawn(process.execPath, [__filename], { detached: true, stdio: 'ignore', env });
  child.on('error', () => {});
  child.unref();
  for (let i = 0; i < 25; i++) {
    await new Promise((r) => setTimeout(r, 80));
    p = await ping(home, 300);
    if (p) return p;
  }
  return null;
}

/* a WebSocket-like connection to Chrome through the relay, or null (no relay) */
async function relaySocket(home, url) {
  if (process.env.BEAM_RELAY === '0') return null;
  const p = await ensureRelay(home);
  if (!p) return null;
  return new RelaySocket(home, url);
}

module.exports = { relaySocket, ping, ensureRelay, RELAY_VERSION, sockPath };

if (require.main === module) runRelay();
