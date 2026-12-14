/* Beam — direct mode: the person's own Chrome, every profile, no extension.
 *
 * Chrome 144+ lets a running browser accept a DevTools connection once the
 * person turns it on in chrome://inspect/#remote-debugging; Chrome then
 * writes DevToolsActivePort in its user data dir and asks "Allow?" on each
 * new connection. The hub opens one connection and keeps it, so the person
 * answers once per Chrome (or hub) start. There is never more than one
 * request in flight: while Chrome's question is up, every command waits on
 * that same request (one dialog, however long it stays unanswered), and after
 * a refusal Beam does not ask again by itself for a while. The tabs each
 * session works in are written to ~/.beam/direct-sessions.json, so after a
 * reconnection (or a hub restart) a session goes on in its own tab instead
 * of opening a new window and leaving the old one behind.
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
const { relaySocket } = require('./relay');
const { log } = require('./log');
const { userDataDir, chromeProfiles, lastUsedProfile } = require('./chrome');
const kit = require('./pagekit');

const IDLE_MS = Number(process.env.BEAM_MANAGED_IDLE_MS || 10 * 60 * 1000);
const ALLOW_MS = Number(process.env.BEAM_ALLOW_MS || 60000);
const RETRY_MS = Number(process.env.BEAM_DIRECT_RETRY_MS || 2 * 60 * 1000);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/* the profile of the command being run, per command: commands overlap (the
   app lists sessions every few seconds, timeline pictures follow actions),
   and one shared field let a `sessions` in flight point an `open` at no profile */
const running = new AsyncLocalStorage();

class Direct extends Managed {
  constructor(home, port) {
    super(home);
    this.port = port;
    this.say = log(home, 'hub');
    this.b = null;
    this.connecting = null;     // the one connection request in flight, if any
    this.failedAt = 0;          // the last refusal or failure, for the pause below
    this.waiting = false;       // the Allow dialog is up in Chrome
    this.contexts = new Map();  // profile dir -> browserContextId
    this.marks = new Map();     // marker nonce -> profile dir
    this.dir = null;            // fallback outside a command; see `get dir`
    this.lastError = null;
    this.picks = [];            // elements the person ⌥clicked, oldest first
    this.activity = new Map();  // targetId -> when the person last used that tab
    this.pickerOn = () => true; // the hub replaces it (config.json "picker")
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
      picker: !!(this.b && this.b.picker),
      error: this.lastError
    };
  }

  /* --------------------------------------------------------- connection */

  /* `force`: the person asked (Collega ora in the app), so the pause after a
     refusal does not apply */
  async browser(force) {
    if (this.b && this.b.ws.readyState === 1) return this.b;
    if (!this.connecting) {
      /* the pause after a refusal ends early when Chrome restarted since (a new port file) */
      let restarted = false;
      try { restarted = fs.statSync(this.portFile()).mtimeMs > this.failedAt; } catch (e) {}
      if (!force && !restarted && Date.now() - this.failedAt < RETRY_MS && this.lastError) throw new Error(this.lastError);
      this.connecting = this.open().finally(() => { this.connecting = null; });
    }
    /* the request stays up until the person answers; a command waits a minute for it */
    const wait = this.connecting;
    return Promise.race([wait, sleep(ALLOW_MS).then(() => {
      if (this.connecting === wait) throw new Error('Chrome is asking to allow the connection: click Allow (Consenti) in Chrome, then retry');
      return wait;
    })]);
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
      const url = 'ws://127.0.0.1:' + port.trim() + p.trim();
      /* through the relay, which keeps the connection when the hub restarts;
         straight to Chrome if the relay cannot start */
      let sock = null;
      try { sock = await relaySocket(this.home, url); } catch (e) { sock = null; }
      b = await connect(url, sock || undefined);
      this.say(sock ? (sock.reused ? 'Chrome: same connection through the relay (no Allow asked)' : 'Chrome: new connection through the relay')
        : 'Chrome: direct connection (no relay)');
    } catch (e) {
      this.say('Chrome connection failed: ' + (e.message || e));
      this.failedAt = Date.now();
      this.lastError = String(e.message || e);
      if (/cannot reach/.test(this.lastError)) {
        this.lastError = 'Chrome did not allow the connection (or is not reachable): click Collega ora in the Beam app, ' +
          'then Allow (Consenti) in Chrome; remote debugging must be on in chrome://inspect/#remote-debugging';
      }
      throw new Error(this.lastError);
    } finally { this.waiting = false; }
    this.failedAt = 0;
    this.lastError = null;
    b.name = 'chrome';
    b.visible = true;
    b.sessions = new SavedSessions(this.home);
    b.tabIds = new Map();
    b.nextTab = 1;
    b.lastUsed = Date.now();
    b.ws.addEventListener('close', () => {
      /* a command still running on this old connection must not rewrite the file */
      b.sessions.dead = true;
      if (this.b === b) { this.b = null; this.contexts.clear(); }
    });
    /* a profile whose last window closes loses its context */
    b.on('Target.targetDestroyed', () => {});
    /* downloads go where the profile sends them anyway; Beam asks Chrome
       for the events, so `beam downloads` can say where a file went */
    this.watchDownloads(b, false);
    await this.downloadEvents(b, null, 'Default');
    /* the sessions of before first: a command must not find an empty map and
       open a window (and save a file) while they are being taken back */
    await this.readopt(b);
    this.b = b;
    if (this.pickerOn()) this.startPicker(b).catch(() => {});
    return b;
  }

  /* the sessions of before (this hub, or the one before a restart) go on in
     their own tabs; marker tabs left over by an interrupted lookup close */
  async readopt(b) {
    let targets = [];
    try { targets = (await b.call('Target.getTargets', {})).targetInfos; } catch (e) { return; }
    const marker = 'http://127.0.0.1:' + this.port + '/beam-mark/';
    for (const t of targets) {
      if (t.type === 'page' && t.url.startsWith(marker)) { try { await b.call('Target.closeTarget', { targetId: t.targetId }); } catch (e) {} }
    }
    const pages = new Set(targets.filter((t) => t.type === 'page').map((t) => t.targetId));
    for (const [name, saved] of b.sessions.stored()) {
      if (!pages.has(saved.targetId) || b.sessions.has(name)) continue;
      const s = { targetId: saved.targetId, dir: saved.dir, own: !!saved.own, lastUsed: saved.lastUsed || Date.now() };
      try { await this.attach(b, s); await this.remember(b, s); b.sessions.set(name, s); } catch (e) {}
    }
    b.sessions.save();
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
    if (this.b) {
      /* through the relay, Scollega drops Chrome there too */
      try { if (this.b.ws.closeChrome) this.b.ws.closeChrome(); else this.b.ws.close(); } catch (e) {}
    }
    this.b = null;
    this.contexts.clear();
  }

  /* ---------------------------------------------------------- picker */

  /* Every tab of the person's Chrome gets the picker (PICK_JS, in Beam's
     isolated world): ⌥click marks an element, and any click or key tells
     the hub which tab the person is on. New tabs and navigations get it too. */
  async startPicker(b) {
    if (b.picker) return;
    b.picker = new Map();       // targetId -> sessionId (null while attaching)
    b.pickerOff = new Map();    // targetId -> removes its binding listener
    const watch = (t) => {
      if (t.type !== 'page' || b.picker.has(t.targetId)) return;
      if (/^(chrome|devtools|chrome-extension|chrome-untrusted|edge):/.test(t.url || '')) return;
      this.watchPage(b, t.targetId);
    };
    b.offPicker = [
      b.on('Target.targetCreated', (p) => watch(p.targetInfo)),
      b.on('Target.targetInfoChanged', (p) => watch(p.targetInfo)),
      b.on('Target.targetDestroyed', (p) => {
        b.picker.delete(p.targetId);
        const off = b.pickerOff.get(p.targetId);
        if (off) { off(); b.pickerOff.delete(p.targetId); }
        this.activity.delete(p.targetId);
        this.picks = this.picks.filter((x) => x.targetId !== p.targetId);
      })
    ];
    await b.call('Target.setDiscoverTargets', { discover: true });
    for (const t of (await b.call('Target.getTargets', {})).targetInfos) watch(t);
  }

  async watchPage(b, targetId) {
    b.picker.set(targetId, null);
    try {
      const { sessionId } = await b.call('Target.attachToTarget', { targetId, flatten: true });
      b.picker.set(targetId, sessionId);
      b.pickerOff.set(targetId, b.on('Runtime.bindingCalled', (p) => { if (p.name === '__beamPick') this.onPickMessage(targetId, p.payload); }, sessionId));
      await b.call('Runtime.addBinding', { name: '__beamPick', executionContextName: 'beam-pick' }, sessionId);
      /* the binding's calls only arrive with Runtime on */
      await b.call('Runtime.enable', {}, sessionId);
      await b.call('Page.addScriptToEvaluateOnNewDocument', { source: kit.PICK_JS, worldName: 'beam-pick', runImmediately: true }, sessionId);
    } catch (e) { b.picker.delete(targetId); }
  }

  async stopPicker() {
    const b = this.b;
    if (!b || !b.picker) return;
    for (const off of (b.offPicker || []).concat([...b.pickerOff.values()])) { try { off(); } catch (e) {} }
    for (const sid of b.picker.values()) { if (sid) { try { await b.call('Target.detachFromTarget', { sessionId: sid }); } catch (e) {} } }
    b.picker = null;
    this.picks = [];
  }

  onPickMessage(targetId, payload) {
    let m;
    try { m = JSON.parse(payload); } catch (e) { return; }
    const now = Date.now();
    this.activity.set(targetId, now);
    if (m.type === 'reset') this.picks = this.picks.filter((x) => x.targetId !== targetId);
    else if (m.type === 'unpick') this.picks = this.picks.filter((x) => !(x.targetId === targetId && x.id === m.id));
    else if (m.type === 'pick' && m.pick) {
      /* a pick from ten minutes ago is not what "questo" means any more */
      this.picks = this.picks.filter((x) => now - x.t < 10 * 60000);
      this.picks.push(Object.assign(m.pick, { targetId, t: now }));
      if (this.picks.length > 12) this.picks.shift();
    }
    if (m.type !== 'active' && this.onPick) { try { this.onPick(); } catch (e) {} }
  }

  dirOfContext(ctx) {
    for (const [dir, c] of this.contexts) if (c === ctx) return dir;
    return null;
  }

  picksList() {
    return this.picks.map((p, i) => Object.assign({}, p, { n: i + 1, ago: Math.round((Date.now() - p.t) / 1000) }));
  }

  async clearPicks() {
    const b = this.b;
    const tabs = new Set(this.picks.map((p) => p.targetId));
    this.picks = [];
    if (!b || !b.picker) return;
    for (const t of tabs) {
      const sid = b.picker.get(t);
      if (sid) { try { await b.call('Runtime.evaluate', { expression: 'document.dispatchEvent(new Event("__beam_clear_picks"))' }, sid); } catch (e) {} }
    }
  }

  /* The tab the person is on: the one they last clicked or typed in (or
     ⌥clicked), and the Chrome profile it belongs to. A profile Beam has not
     met yet is recognised by its marker page (open profiles only). */
  async activeTab() {
    const b = await this.browser();
    if (!b.picker) await this.startPicker(b);
    const pages = (await b.call('Target.getTargets', {})).targetInfos.filter((t) => t.type === 'page');
    let best = null, at = 0;
    for (const t of pages) {
      const a = this.activity.get(t.targetId) || 0;
      if (a > at) { best = t; at = a; }
    }
    if (!best) {
      throw new Error('Beam does not know yet which tab the person is on: ask them to click once inside it ' +
        '(or ⌥click the element they mean), then run `beam here` again');
    }
    let dir = this.dirOfContext(best.browserContextId);
    /* the marker opens the Chrome app, so only for Chrome's own data dir */
    if (!dir && !process.env.BEAM_CHROME_DATA) {
      for (const d of openProfiles()) {
        if (this.contexts.has(d)) continue;
        try { await this.context(b, d); } catch (e) {}
        dir = this.dirOfContext(best.browserContextId);
        if (dir) break;
      }
    }
    return { target: best, dir: dir || lastUsedProfile() };
  }

  /* `beam here`: the session works in the person's own tab from now on
     (its window, if Beam had opened one, is closed) */
  async here(sname, tab) {
    const b = await this.browser();
    return running.run({ dir: tab.dir }, async () => {
      let s = b.sessions.get(sname);
      if (s && s.targetId !== tab.target.targetId) {
        if (s.own) { try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {} }
        b.sessions.delete(sname);
        s = null;
      }
      if (!s) {
        s = { targetId: tab.target.targetId, dir: tab.dir, own: false, lastUsed: Date.now() };
        await this.attach(b, s);
        b.sessions.set(sname, s);
      }
      s.dir = tab.dir;
      s.lastUsed = Date.now();
      await this.remember(b, s);
      return Object.assign(await this.info(b, s), { session: sname, profile: profileName(tab.dir), chrome: tab.dir, here: true,
        picks: this.picksList().filter((p) => p.targetId === tab.target.targetId) });
    });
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
    b.sessions.save();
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

/* b.sessions, written to disk on every change (and on reap, for lastUsed).
   Incognito sessions are not kept: their cookie jar goes with the hub. */
class SavedSessions extends Map {
  constructor(home) {
    super();
    this.file = path.join(home, 'direct-sessions.json');
  }
  stored() {
    try { return Object.entries(JSON.parse(fs.readFileSync(this.file, 'utf8'))); } catch (e) { return []; }
  }
  set(k, v) { super.set(k, v); this.save(); return this; }
  delete(k) { const r = super.delete(k); this.save(); return r; }
  save() {
    if (!this.file || this.dead) return;
    const out = {};
    for (const [k, s] of this) if (!s.incognito) out[k] = { targetId: s.targetId, dir: s.dir, own: !!s.own, lastUsed: s.lastUsed };
    try { fs.writeFileSync(this.file + '.tmp', JSON.stringify(out)); fs.renameSync(this.file + '.tmp', this.file); } catch (e) {}
  }
}

/* the profiles open in Chrome right now, per its Local State */
function openProfiles() {
  try {
    const ls = JSON.parse(fs.readFileSync(path.join(userDataDir(), 'Local State'), 'utf8'));
    const l = (ls.profile && ls.profile.last_active_profiles) || [];
    return l.length ? l : chromeProfiles().map((p) => p.dir);
  } catch (e) { return []; }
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
