/* Beam — direct mode: the person's own Chrome, every profile, no extension.
 *
 * Chrome 144+ lets a running browser accept a DevTools connection once the
 * person turns it on in chrome://inspect/#remote-debugging; Chrome then
 * writes DevToolsActivePort in its user data dir and asks "Allow?" on each
 * new connection. The hub opens one connection and keeps it, so the person
 * answers once per Chrome (or hub) start.
 *
 * One connection sees every open profile: each is a browser context. Which
 * context is which profile is learnt once per profile: Chrome is asked to
 * open the hub's marker page in that profile (`open --profile-directory`),
 * and the context the marker shows up in is that profile's. A profile that
 * is not open gets opened the same way.
 *
 * Everything else is the managed-profile code: the same agent in an isolated
 * world, real clicks and keys, dialogs, screenshots, network log, tab guard.
 * What differs: Beam never closes the browser, never moves its downloads
 * (they go to the profile's own folder), and only closes the tabs it opened. */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawn } = require('child_process');
const { AsyncLocalStorage } = require('async_hooks');
const { Managed, connect } = require('./managed');
const { userDataDir, chromeProfiles } = require('./chrome');

const IDLE_MS = Number(process.env.BEAM_MANAGED_IDLE_MS || 10 * 60 * 1000);
const ALLOW_MS = 60000;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/* the profile of the command being run, per command: commands overlap (the
   app lists sessions every few seconds, timeline pictures follow actions),
   and one shared field let a `sessions` in flight point an `open` at no profile */
const running = new AsyncLocalStorage();

class Direct extends Managed {
  constructor(home, port) {
    super(home);
    this.port = port;
    this.b = null;
    this.connecting = null;
    this.waiting = false;       // the Allow dialog is up in Chrome
    this.contexts = new Map();  // profile dir -> browserContextId
    this.marks = new Map();     // marker nonce -> profile dir
    this.dir = null;            // fallback outside a command; see `get dir`
    this.lastError = null;
  }

  portFile() { return path.join(userDataDir(), 'DevToolsActivePort'); }

  /* remote debugging is on in Chrome (the file is there) */
  available() {
    try { return fs.statSync(this.portFile()).isFile(); } catch (e) { return false; }
  }

  status() {
    return {
      available: this.available(),
      connected: !!(this.b && this.b.ws.readyState === 1),
      waiting: this.waiting,
      profiles: [...this.contexts.keys()],
      sessions: this.b ? [...this.b.sessions].map(([n, s]) => ({ session: n, profile: s.dir })) : [],
      error: this.lastError
    };
  }

  /* --------------------------------------------------------- connection */

  async browser() {
    if (this.b && this.b.ws.readyState === 1) return this.b;
    if (this.connecting) return this.connecting;
    this.connecting = this.open().finally(() => { this.connecting = null; });
    return this.connecting;
  }

  async open() {
    if (!this.available()) {
      throw new Error('Chrome is not open, or remote debugging is off in it: open chrome://inspect/#remote-debugging ' +
        'in Chrome and turn it on (once)');
    }
    const [port, p] = fs.readFileSync(this.portFile(), 'utf8').trim().split('\n');
    this.waiting = true;
    let b;
    try {
      b = await Promise.race([
        connect('ws://127.0.0.1:' + port.trim() + p.trim()),
        sleep(ALLOW_MS).then(() => { throw new Error('Chrome is asking to allow the connection: click Allow (Consenti) in Chrome, then retry'); })
      ]);
    } catch (e) {
      this.lastError = String(e.message || e);
      if (/cannot reach/.test(this.lastError)) {
        this.lastError = 'cannot reach Chrome: is it open, with remote debugging on in chrome://inspect/#remote-debugging?';
      }
      throw new Error(this.lastError);
    } finally { this.waiting = false; }
    this.lastError = null;
    b.name = 'chrome';
    b.visible = true;
    b.sessions = new Map();
    b.tabIds = new Map();
    b.nextTab = 1;
    b.lastUsed = Date.now();
    b.ws.addEventListener('close', () => {
      if (this.b === b) { this.b = null; this.contexts.clear(); }
    });
    /* a profile whose last window closes loses its context */
    b.on('Target.targetDestroyed', () => {});
    /* downloads go where the profile sends them anyway; Beam asks Chrome
       for the events, so `beam downloads` can say where a file went */
    this.watchDownloads(b, false);
    await this.downloadEvents(b, null, 'Default');
    this.b = b;
    return b;
  }

  /* "default" over DevTools leaves the file half-saved, waiting; "allow"
     saves it, in the folder the profile already uses (its Preferences, else
     ~/Downloads). While Beam is connected Chrome does not ask where to save. */
  async downloadEvents(b, ctx, dir) {
    const p = { behavior: 'allow', downloadPath: downloadDir(dir), eventsEnabled: true };
    if (ctx) p.browserContextId = ctx;
    try { await b.call('Browser.setDownloadBehavior', p); } catch (e) {}
  }

  disconnect() {
    if (this.b) { try { this.b.ws.close(); } catch (e) {} }
    this.b = null;
    this.contexts.clear();
  }

  /* Beam never closes the person's browser */
  async stopBrowser() { this.disconnect(); }

  async reap() {
    const b = this.b;
    if (!b) return;
    const now = Date.now();
    for (const [name, s] of b.sessions) {
      if (now - s.lastUsed <= IDLE_MS) continue;
      if (s.own) { try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {} }
      b.sessions.delete(name);
    }
  }

  /* ----------------------------------------------------------- profiles */

  /* the hub serves the marker page: /beam-mark/<nonce> */
  markerUrl(nonce) { return 'http://127.0.0.1:' + this.port + '/beam-mark/' + nonce; }

  /* `keep`: leave the marker tab open and hand back its id in this.probe, so
     the caller can open its own window before the profile's last window
     closes (Chrome unloads a profile, and drops its context, soon after) */
  async context(b, dir, keep) {
    const have = this.contexts.get(dir);
    if (have) {
      const { targetInfos } = await b.call('Target.getTargets', {});
      /* a page, not a leftover worker: workers outlive the profile's last
         window for a few seconds, and createTarget then fails on the context */
      if (targetInfos.some((t) => t.browserContextId === have && t.type === 'page')) return have;
      this.contexts.delete(dir);
    }
    const nonce = crypto.randomBytes(8).toString('hex');
    const url = this.markerUrl(nonce);
    this.marks.set(nonce, dir);
    /* -g: Chrome does not come to the front for it */
    const child = spawn('open', ['-g', '-na', '/Applications/Google Chrome.app', '--args', '--profile-directory=' + dir, url],
      { detached: true, stdio: 'ignore' });
    child.on('error', () => {});
    child.unref();
    let hit = null;
    for (let i = 0; i < 80 && !hit; i++) {
      await sleep(250);
      hit = (await b.call('Target.getTargets', {})).targetInfos.find((t) => t.url === url);
    }
    this.marks.delete(nonce);
    if (!hit) throw new Error('Chrome did not open the profile ' + dir);
    this.contexts.set(dir, hit.browserContextId);
    await this.downloadEvents(b, hit.browserContextId, dir);
    /* the marker's window is only a probe */
    if (keep) this.probe = hit.targetId;
    else { try { await b.call('Target.closeTarget', { targetId: hit.targetId }); } catch (e) {} }
    return hit.browserContextId;
  }

  async dropProbe(b) {
    const t = this.probe;
    this.probe = null;
    if (t) { try { await b.call('Target.closeTarget', { targetId: t }); } catch (e) {} }
  }

  /* a window of its own in the profile `dir`. The context id Beam remembers
     can be stale (the person closed that profile's last window, or `beam end`
     did): then the profile is looked up again and the window retried once. */
  async newWindow(b, dir) {
    for (let attempt = 0; ; attempt++) {
      const ctx = await this.context(b, dir, true);
      try {
        const { targetId } = await b.call('Target.createTarget',
          { url: 'about:blank', browserContextId: ctx, newWindow: true, background: true });
        await this.dropProbe(b);
        return targetId;
      } catch (e) {
        await this.dropProbe(b);
        if (attempt || !/browser context/i.test(String(e && e.message || e))) throw e;
        this.contexts.delete(dir);
      }
    }
  }

  /* ---------------------------------------------------- managed overrides */

  has() { return this.available(); }
  need() {}

  async tabFor(b, name, url, opts) {
    opts = opts || {};
    let s = b.sessions.get(name);
    if (s && s.dir !== this.dir) {
      if (s.own) { try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {} }
      b.sessions.delete(name);
      s = null;
    }
    if (s && opts.incognito != null && !!s.incognito !== !!opts.incognito) {
      if (s.own) { try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {} }
      if (s.context) { try { await b.call('Target.disposeBrowserContext', { browserContextId: s.context }); } catch (e) {} }
      b.sessions.delete(name);
      s = null;
    }
    /* --new / --window: a fresh window; the session's old one is closed
       (only if Beam opened it), so no window is left behind unowned */
    if (s && opts.fresh) {
      if (s.own) { try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {} }
      if (s.incognito && s.context) {
        /* a new window in the same Incognito cookie jar */
        const { targetId } = await b.call('Target.createTarget',
          { url: 'about:blank', browserContextId: s.context, newWindow: true, background: true });
        s = Object.assign({}, s, { targetId, own: true, lastUsed: Date.now() });
        await this.attach(b, s);
        b.sessions.set(name, s);
      } else { b.sessions.delete(name); s = null; }
    } else if (s) {
      const { targetInfos } = await b.call('Target.getTargets', {});
      if (!targetInfos.some((t) => t.targetId === s.targetId)) { b.sessions.delete(name); s = null; }
    }
    if (!s) {
      let targetId, incog = null;
      if (opts.incognito) {
        ({ browserContextId: incog } = await b.call('Target.createBrowserContext', { disposeOnDetach: false }));
        ({ targetId } = await b.call('Target.createTarget',
          { url: 'about:blank', browserContextId: incog, newWindow: true, background: true }));
      } else {
        targetId = await this.newWindow(b, this.dir);
      }
      s = { targetId, dir: this.dir, own: true, incognito: !!incog, context: incog, lastUsed: Date.now() };
      await this.attach(b, s);
      b.sessions.set(name, s);
    }
    if (url) await this.navigate(b, s, url);
    return s;
  }

  get dir() { const d = running.getStore(); return d !== undefined ? d.dir : this._dir; }
  set dir(v) { this._dir = v; }

  /* `dir` is the Chrome profile directory the hub routed the command to */
  async dispatch(dir, cmd) {
    return running.run({ dir }, () => this.dispatchIn(dir, cmd));
  }

  async dispatchIn(dir, cmd) {
    const b = await this.browser();
    const sname = cmd.session != null && cmd.session !== '' ? String(cmd.session) : 'default';

    if (cmd.op === 'tabs') {
      const ctx = await this.context(b, dir);
      const { targetInfos } = await b.call('Target.getTargets', {});
      const cur = b.sessions.get(sname);
      const owners = new Map([...b.sessions].map(([n, s]) => [s.targetId, n]));
      return targetInfos.filter((t) => t.type === 'page' && t.browserContextId === ctx).map((t) => ({
        tab: this.tabNo(b, t.targetId), active: t.attached, current: !!(cur && cur.targetId === t.targetId),
        beam: owners.get(t.targetId) || false, title: t.title, url: t.url
      }));
    }
    if (cmd.op === 'use') {
      const want = Number(cmd.tab);
      const hit = [...b.tabIds].find(([, n]) => n === want);
      if (!hit) throw new Error('no tab ' + cmd.tab + ' (`beam tabs` lists them)');
      const taken = [...b.sessions].find(([n, s]) => s.targetId === hit[0] && n !== sname);
      if (taken && !cmd.force) throw new Error('tab ' + cmd.tab + ' belongs to the session ' + taken[0] + ' (--force to take it)');
      const s = { targetId: hit[0], dir, own: false, lastUsed: Date.now() };
      await this.attach(b, s);
      b.sessions.set(sname, s);
      await this.remember(b, s);
      if (cmd.focus) await b.call('Target.activateTarget', { targetId: s.targetId });
      return Object.assign(await this.info(b, s), { session: sname });
    }
    if (cmd.op === 'close' || cmd.op === 'end') {
      const s = b.sessions.get(sname);
      if (!s) return cmd.op === 'end' ? { ended: false, session: sname } : { closed: null };
      /* a tab the person had open (`beam use`) is let go, not closed */
      if (s.own || cmd.op === 'close') { try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {} }
      if (s.context) { try { await b.call('Target.disposeBrowserContext', { browserContextId: s.context }); } catch (e) {} }
      b.sessions.delete(sname);
      return cmd.op === 'end' ? { ended: true, session: sname, closed: s.own ? this.tabNo(b, s.targetId) : null }
        : { closed: this.tabNo(b, s.targetId) };
    }
    if (cmd.op === 'focus') {
      const s = await this.session(b, sname);
      await b.call('Target.activateTarget', { targetId: s.targetId });
      spawn('open', ['-a', '/Applications/Google Chrome.app'], { detached: true, stdio: 'ignore' }).unref();
      return Object.assign(await this.info(b, s), { focused: true, session: sname });
    }
    if (cmd.op === 'sessions') {
      const rows = [];
      for (const [n, s] of b.sessions) {
        let i = {};
        try { i = await this.info(b, s); } catch (e) {}
        rows.push({ session: n, profile: profileName(s.dir), chrome: s.dir, tab: i.tab, incognito: s.incognito, title: i.title, url: i.url, current: n === sname });
      }
      return rows;
    }
    if (cmd.op === 'ping') {
      return { pong: true, direct: true, browser: (await b.call('Browser.getVersion', {})).product, profile: dir };
    }
    /* everything else: as in a managed profile, on this session's tab */
    const s = b.sessions.get(sname);
    if (s && s.dir !== dir && cmd.op !== 'open') {
      throw new Error('session ' + sname + ' is in the profile ' + s.dir + ', not ' + dir + ': `beam end` it first');
    }
    return this.dispatchManaged(b, sname, cmd);
  }

  /* the rest is Managed.dispatch: browser() and need() above make it use this connection */
  async dispatchManaged(b, sname, cmd) {
    b.lastUsed = Date.now();
    const r = await super.dispatch('chrome', cmd);
    /* --focus / --window: the window comes forward, and Chrome with it */
    if (cmd.op === 'open' && cmd.focus) {
      spawn('open', ['-a', '/Applications/Google Chrome.app'], { detached: true, stdio: 'ignore' }).unref();
    }
    if (r && typeof r === 'object' && r.managed === 'chrome') {
      delete r.managed;
      Object.assign(r, { profile: profileName(this.dir), direct: true });
    }
    return r;
  }
}

function downloadDir(dir) {
  try {
    const prefs = JSON.parse(fs.readFileSync(path.join(userDataDir(), dir || 'Default', 'Preferences'), 'utf8'));
    const d = prefs.download && prefs.download.default_directory;
    if (d && fs.existsSync(d)) return d;
  } catch (e) {}
  return path.join(os.homedir(), 'Downloads');
}

function profileName(dir) {
  const p = chromeProfiles().find((x) => x.dir === dir);
  return p ? p.name : dir;
}

module.exports = { Direct, profileName };
