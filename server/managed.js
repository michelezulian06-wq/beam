/* Beam — managed profiles: Chrome instances the hub starts and drives over the
 * DevTools protocol, with no extension.
 *
 * Each one is its own user-data-dir under ~/.beam/managed/<name>. The person
 * logs in once (`beam managed login <name> <url>` opens a normal window,
 * with no debugging port, so sign-in pages see an ordinary browser); after
 * that the hub starts it headless on demand, and the cookies are there.
 *
 * The page side is the same agent.js the extension injects: it is evaluated
 * in an isolated world named "beam", so @n refs, snap, fields, set and do
 * behave exactly as in the person's own Chrome. What changes is everything
 * the extension cannot do: clicks and keys are real input events
 * (isTrusted), dialogs are seen and answered, downloads land in ~/Downloads,
 * screenshots work on a tab nobody is looking at. */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');
const { chromeBinary } = require('./chrome');
const kit = require('./pagekit');

const EXT = path.join(__dirname, '..', 'extension');
const NAME_RE = /^[A-Za-z0-9._-]{1,40}$/;
const IDLE_MS = Number(process.env.BEAM_MANAGED_IDLE_MS || 10 * 60 * 1000);
const LOAD_MS = 20000;
const READ_OPS = ['info', 'snap', 'outline', 'fields', 'text', 'html'];
const WRITE_OPS = ['click', 'hover', 'fill', 'set', 'select', 'check', 'press', 'upload', 'drag', 'drop', 'do'];
/* the actions that answer with what changed on the page (hover only reveals) */
const DIFF_OPS = ['click', 'fill', 'set', 'select', 'check', 'press', 'upload', 'drag', 'drop', 'do'];
const SETTLE_MS = 3000;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
/* page sources, kept in memory; read again only when the file changes */
const srcCache = new Map();
const src = (f) => {
  const file = path.join(EXT, f);
  const m = fs.statSync(file).mtimeMs;
  const c = srcCache.get(f);
  if (c && c.m === m) return c.text;
  const text = fs.readFileSync(file, 'utf8');
  const v = /var VERSION = (\d+);/.exec(text);
  srcCache.set(f, { m, text, version: v ? Number(v[1]) : null });
  return text;
};
const srcVersion = (f) => { src(f); return srcCache.get(f).version; };

/* key definitions for real key events: name -> [code, keyCode, text] */
const KEYS = {
  Enter: ['Enter', 13, '\r'], Tab: ['Tab', 9, ''], Escape: ['Escape', 27, ''], Backspace: ['Backspace', 8, ''],
  Delete: ['Delete', 46, ''], Space: ['Space', 32, ' '], ' ': ['Space', 32, ' '],
  ArrowUp: ['ArrowUp', 38, ''], ArrowDown: ['ArrowDown', 40, ''], ArrowLeft: ['ArrowLeft', 37, ''], ArrowRight: ['ArrowRight', 39, ''],
  Home: ['Home', 36, ''], End: ['End', 35, ''], PageUp: ['PageUp', 33, ''], PageDown: ['PageDown', 34, ''],
  Shift: ['ShiftLeft', 16, ''], Control: ['ControlLeft', 17, ''], Alt: ['AltLeft', 18, ''], Meta: ['MetaLeft', 91, '']
};
const MODS = { Alt: 1, Control: 2, Ctrl: 2, Meta: 4, Cmd: 4, Command: 4, Shift: 8 };

class Managed {
  constructor(home) {
    this.root = path.join(home, 'managed');
    this.home = home;
    this.live = new Map();     // name -> browser state
    this.logins = new Map();   // name -> child process of a login window
    setInterval(() => this.reap().catch(() => {}), 30000).unref();
  }

  /* ------------------------------------------------------------ profiles */

  names() {
    try {
      return fs.readdirSync(this.root, { withFileTypes: true })
        .filter((d) => d.isDirectory() && NAME_RE.test(d.name)).map((d) => d.name).sort();
    } catch (e) { return []; }
  }

  has(name) {
    const n = String(name || '').replace(/^managed:/, '');
    return NAME_RE.test(n) && this.names().includes(n);
  }

  dirOf(name) { return path.join(this.root, name); }

  settings(name) {
    try { return JSON.parse(fs.readFileSync(path.join(this.dirOf(name), 'beam.json'), 'utf8')); }
    catch (e) { return {}; }
  }

  saveSettings(name, patch) {
    const s = Object.assign(this.settings(name), patch);
    fs.writeFileSync(path.join(this.dirOf(name), 'beam.json'), JSON.stringify(s, null, 2));
    return s;
  }

  list() {
    return this.names().map((name) => {
      const b = this.live.get(name);
      const set = this.settings(name);
      return {
        profile: name, id: 'managed:' + name, managed: true,
        state: this.logins.has(name) ? 'login' : b ? (b.visible ? 'visible' : 'headless') : 'off',
        visible: !!set.visible, note: set.note || '',
        sessions: b ? [...b.sessions.keys()] : []
      };
    });
  }

  create(name, note) {
    if (!NAME_RE.test(String(name || ''))) throw new Error('a managed profile name is letters, digits, . _ - (max 40)');
    if (this.has(name)) throw new Error('managed profile ' + name + ' already exists');
    fs.mkdirSync(this.dirOf(name), { recursive: true, mode: 0o700 });
    this.saveSettings(name, { created: new Date().toISOString(), note: note || '' });
    return { created: name, dir: this.dirOf(name) };
  }

  async remove(name) {
    this.need(name);
    await this.stop(name);
    fs.rmSync(this.dirOf(name), { recursive: true, force: true });
    return { removed: name };
  }

  need(name) {
    if (!this.has(name)) throw new Error('no managed profile named ' + name + ' (`beam managed new ' + name + '` creates it)');
  }

  /* A normal Chrome window on the profile, with no debugging port: the
     person logs in by hand, then presses Done in the app (or `beam managed
     stop`). Commands wait for that, so nothing drives a half-done login. */
  async login(name, url) {
    this.need(name);
    await this.stopBrowser(name);
    const bin = chromeBinary();
    if (!bin) throw new Error('Chrome not found: set BEAM_CHROME to its binary');
    const args = ['--user-data-dir=' + this.dirOf(name), '--no-first-run', '--no-default-browser-check'];
    if (url) args.push(url);
    const child = spawn(bin, args, { detached: true, stdio: 'ignore' });
    child.on('error', () => {});
    child.on('exit', () => { if (this.logins.get(name) === child) this.logins.delete(name); });
    child.unref();
    this.logins.set(name, child);
    return { login: name, url: url || null, note: 'log in in the window that opened, then `beam managed stop ' + name + '` (or Done in the Beam app)' };
  }

  async stop(name) {
    const was = this.logins.get(name);
    if (was) {
      this.logins.delete(name);
      await new Promise((resolve) => {
        const t = setTimeout(resolve, 5000);
        was.once('exit', () => { clearTimeout(t); resolve(); });
        try { was.kill('SIGTERM'); } catch (e) { clearTimeout(t); resolve(); }
      });
    }
    await this.stopBrowser(name);
    return { stopped: name };
  }

  async stopBrowser(name) {
    const b = this.live.get(name);
    if (!b) return;
    this.live.delete(name);
    try { await b.call('Browser.close', {}, null, 3000); } catch (e) {}
    try { b.ws.close(); } catch (e) {}
    await new Promise((resolve) => {
      if (!b.proc || b.proc.exitCode != null) return resolve();
      const t = setTimeout(() => { try { b.proc.kill('SIGKILL'); } catch (e) {} resolve(); }, 4000);
      b.proc.once('exit', () => { clearTimeout(t); resolve(); });
    });
  }

  async reap() {
    const now = Date.now();
    for (const [name, b] of this.live) {
      for (const [sname, s] of b.sessions) {
        if (now - s.lastUsed > IDLE_MS) {
          try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {}
          b.sessions.delete(sname);
        }
      }
      if (!b.sessions.size && now - b.lastUsed > IDLE_MS) await this.stopBrowser(name);
    }
  }

  /* ------------------------------------------------------------- browser */

  async browser(name) {
    const have = this.live.get(name);
    if (have && have.ws.readyState === 1) return have;
    if (have) this.live.delete(name);
    if (this.logins.has(name)) {
      throw new Error('managed profile ' + name + ' is open for login: finish there, then `beam managed stop ' +
        name + '` (or Done in the Beam app)');
    }
    if (typeof WebSocket !== 'function') throw new Error('managed profiles need Node 22 or newer (global WebSocket)');
    const bin = chromeBinary();
    if (!bin) throw new Error('Chrome not found: set BEAM_CHROME to its binary');

    const dir = this.dirOf(name);
    const portFile = path.join(dir, 'DevToolsActivePort');
    try { fs.unlinkSync(portFile); } catch (e) {}
    const visible = !!this.settings(name).visible;
    const args = ['--user-data-dir=' + dir, '--remote-debugging-port=0', '--no-first-run',
      '--no-default-browser-check', '--disable-features=Translate,MediaRouter', '--window-size=1280,900'];
    if (!visible) args.push('--headless=new');
    args.push('about:blank');
    const proc = spawn(bin, args, { stdio: 'ignore' });
    let exited = null;
    proc.on('exit', (code) => { exited = code; });
    proc.on('error', (e) => { exited = String(e.message); });

    let wsPath = null;
    for (let i = 0; i < 150 && !wsPath; i++) {
      await sleep(100);
      if (exited != null) {
        throw new Error('Chrome exited while starting the managed profile ' + name +
          ' (is it already open in another window? close it, or `beam managed stop ' + name + '`)');
      }
      try {
        const [port, p] = fs.readFileSync(portFile, 'utf8').trim().split('\n');
        if (port && p) wsPath = 'ws://127.0.0.1:' + port.trim() + p.trim();
      } catch (e) {}
    }
    if (!wsPath) { try { proc.kill('SIGKILL'); } catch (e) {} throw new Error('Chrome did not open its debugging port'); }

    const b = await connect(wsPath);
    b.name = name;
    b.proc = proc;
    b.visible = visible;
    b.sessions = new Map();
    b.tabIds = new Map();  // targetId -> small number, so `beam use 3` works
    b.nextTab = 1;
    b.lastUsed = Date.now();
    b.contexts = new Set();
    proc.on('exit', () => { if (this.live.get(name) === b) this.live.delete(name); });
    try {
      await b.call('Browser.setDownloadBehavior', {
        behavior: 'allowAndName', downloadPath: path.join(os.homedir(), 'Downloads'), eventsEnabled: true
      });
    } catch (e) {}
    this.watchDownloads(b, true);
    this.live.set(name, b);
    return b;
  }

  /* Every download of this browser, newest last (at most 30): which session's
     tab started it, its state, and the file it ended up in. `renamed`: the
     browser saves under the guid (allowAndName, managed profiles) and Beam
     gives the file its name back; otherwise Chrome names it as it always
     does and the path comes from the event, or from ~/Downloads. */
  watchDownloads(b, renamed) {
    b.downloads = [];
    const dl = path.join(os.homedir(), 'Downloads');
    b.on('Browser.downloadWillBegin', (p) => {
      const owner = b.sessions ? [...b.sessions].find(([, s]) => s.targetId === p.frameId) : null;
      const rec = { guid: p.guid, name: p.suggestedFilename, url: String(p.url || '').slice(0, 300), state: 'started',
        t: Date.now(), session: owner ? owner[0] : null, profile: owner && owner[1].dir ? owner[1].dir : b.name };
      b.downloads.push(rec);
      if (b.downloads.length > 30) b.downloads.shift();
    });
    b.on('Browser.downloadProgress', (p) => {
      const rec = b.downloads.find((d) => d.guid === p.guid);
      if (!rec) return;
      if (p.totalBytes) rec.bytes = p.totalBytes;
      if (p.state === 'inProgress') { rec.state = 'inProgress'; return; }
      rec.state = p.state;
      rec.ms = Date.now() - rec.t;
      if (p.state === 'completed') {
        if (renamed) {
          const from = path.join(dl, p.guid);
          let to = path.join(dl, rec.name || p.guid);
          if (fs.existsSync(to)) to = to.replace(/(\.[^.]*)?$/, '-' + Date.now() + '$1');
          try { fs.renameSync(from, to); rec.file = to; } catch (e) { rec.file = from; }
        } else {
          rec.file = p.filePath || findDownload(dl, rec.name, rec.t);
        }
      }
      if (this.onDownload && rec.state !== 'inProgress') { try { this.onDownload(rec); } catch (e) {} }
    });
  }

  /* `beam downloads [--wait N]`: this session's downloads (all, if it has
     none), newest first. --wait: until nothing is downloading and one has
     ended in the last minute, or N seconds have gone by. */
  async downloads(b, sname, cmd) {
    const list = () => {
      const all = b.downloads || [];
      const mine = all.filter((d) => d.session === sname);
      return (mine.length ? mine : all).slice().reverse();
    };
    const wait = Number(cmd.wait) || 0;
    const t0 = Date.now();
    const busy = (l) => l.some((d) => d.state === 'started' || d.state === 'inProgress');
    const recent = (l) => l.some((d) => d.state !== 'started' && d.state !== 'inProgress' && d.t >= t0 - 60000);
    while (wait && Date.now() - t0 < wait * 1000) {
      const l = list();
      if (!busy(l) && recent(l)) break;
      await sleep(250);
    }
    const l = list().slice(0, Number(cmd.max) || 10);
    return { downloads: l.map((d) => ({ name: d.name, state: d.state, file: d.file, bytes: d.bytes, url: d.url,
      session: d.session, ago: Math.round((Date.now() - d.t) / 1000) })),
      waiting: wait && busy(l) ? 'still downloading after ' + wait + ' s' : undefined };
  }

  /* `beam fetch`: a request to the site of the session's page, from that
     page (Beam's isolated world), so it carries the person's login cookies —
     the "behind the scenes" way: a site's API instead of its editor. Only
     the page's own origin. On WordPress (/wp-json/ or ?rest_route=) the REST
     nonce of the logged-in user is fetched and sent, so writes work. */
  async fetchIn(b, s, cmd) {
    const body = cmd.body == null ? undefined : typeof cmd.body === 'string' ? cmd.body : JSON.stringify(cmd.body);
    let json = false;
    if (body != null) { try { JSON.parse(body); json = true; } catch (e) {} }
    const spec = {
      url: String(cmd.url || ''), method: String(cmd.method || (body != null ? 'POST' : 'GET')).toUpperCase(),
      body, json, wp: cmd.wp == null ? null : !!cmd.wp, max: Number(cmd.max) || 20000
    };
    if (!spec.url) throw new Error('beam fetch <path or url of this site>');
    const expr = `(async (o) => {
      const u = new URL(o.url, location.href);
      if (u.origin !== location.origin) throw new Error('beam fetch only talks to the site of the open page (' + location.origin + '): open a page of ' + u.origin + ' first');
      const h = {};
      if (o.json) h['content-type'] = 'application/json';
      const wp = o.wp != null ? o.wp : /\\/wp-json\\/|[?&]rest_route=/.test(u.pathname + u.search);
      let nonce = false;
      if (wp) {
        try {
          const r = await fetch(location.origin + '/wp-admin/admin-ajax.php?action=rest-nonce', { credentials: 'include' });
          const t = (await r.text()).trim();
          if (r.ok && /^[0-9a-f]{6,20}$/i.test(t)) { h['X-WP-Nonce'] = t; nonce = true; }
        } catch (e) {}
      }
      const r = await fetch(u.href, { method: o.method, headers: h, credentials: 'include',
        body: o.method === 'GET' || o.method === 'HEAD' ? undefined : o.body });
      const body = await r.text();
      return { status: r.status, ok: r.ok, method: o.method, url: r.url, type: (r.headers.get('content-type') || '').split(';')[0],
        length: body.length, body: body.length > o.max ? body.slice(0, o.max) : body, cut: body.length > o.max,
        wpNonce: wp ? nonce : undefined };
    })(${JSON.stringify(spec)})`;
    return this.iso(b, s, expr);
  }

  /* A small picture of the session's tab, for the Beam app's timeline: the
     visible part of the page, about 640 px wide. Never while a dialog is up
     (the capture would wait for it). */
  async thumb(b, s) {
    if (!s || s.dialog) return null;
    const m = await b.call('Page.getLayoutMetrics', {}, s.sid);
    const vp = m.cssVisualViewport || m.visualViewport || {};
    const w = vp.clientWidth || 1200, h = vp.clientHeight || 800;
    const scale = Math.min(1, 640 / w);
    const { data } = await b.call('Page.captureScreenshot', { format: 'jpeg', quality: 55, captureBeyondViewport: false,
      clip: { x: vp.pageX || 0, y: vp.pageY || 0, width: w, height: h, scale } }, s.sid);
    return Object.assign({ jpeg: data }, await this.info(b, s));
  }

  tabNo(b, targetId) {
    if (!b.tabIds.has(targetId)) b.tabIds.set(targetId, b.nextTab++);
    return b.tabIds.get(targetId);
  }

  async attach(b, s) {
    const { sessionId } = await b.call('Target.attachToTarget', { targetId: s.targetId, flatten: true });
    s.sid = sessionId;
    s.dialog = null;
    await b.call('Page.enable', {}, sessionId);
    /* a navigation that follows one of our commands is ours: the tab guard
       moves its bookmark; one that comes later is the person's */
    const ours = (url) => { if (Date.now() - (s.lastCmd || 0) < 10000) s.curUrl = url; };
    b.on('Page.frameNavigated', (p) => { if (!p.frame.parentId) ours(p.frame.url + (p.frame.urlFragment || '')); }, sessionId);
    b.on('Page.navigatedWithinDocument', (p) => ours(p.url), sessionId);
    try {
      /* requests in flight, so an action can wait for the page to go quiet
         (no log and no bodies here: that is `beam network`) */
      s.inflight = new Map();
      const done = (p) => s.inflight.delete(p.requestId);
      b.on('Network.requestWillBeSent', (p) => {
        if (/^(data|blob|chrome-extension):/.test(p.request.url) || p.type === 'WebSocket' || p.type === 'EventSource') return;
        s.inflight.set(p.requestId, Date.now());
        if (s.inflight.size > 200) for (const [k, t] of s.inflight) if (Date.now() - t > 30000) s.inflight.delete(k);
      }, sessionId);
      b.on('Network.loadingFinished', done, sessionId);
      b.on('Network.loadingFailed', done, sessionId);
      await b.call('Network.enable', { maxTotalBufferSize: 0, maxResourceBufferSize: 0 }, sessionId);
      /* a headless Chrome says so in its user agent; sites treat that as a bot */
      const { userAgent } = await b.call('Browser.getVersion', {});
      if (/HeadlessChrome/.test(userAgent)) {
        await b.call('Network.setUserAgentOverride', { userAgent: userAgent.replace('HeadlessChrome', 'Chrome') }, sessionId);
      }
    } catch (e) {}
  }

  async tabFor(b, name, url, opts) {
    opts = opts || {};
    let s = b.sessions.get(name);
    if (s && opts.incognito != null && !!s.incognito !== !!opts.incognito) {
      try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {}
      b.sessions.delete(name);
      s = null;
    }
    let wasIncognito = !!(s && s.incognito);
    /* --new / --window: a fresh window, the old one closed */
    if (s && opts.fresh) {
      try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {}
      b.sessions.delete(name);
      s = null;
    } else if (s) {
      const { targetInfos } = await b.call('Target.getTargets', {});
      if (!targetInfos.some((t) => t.targetId === s.targetId)) s = null;
    }
    if (!s) {
      const spec = { url: 'about:blank', newWindow: true, background: true };
      let ctx = null;
      if (opts.incognito || wasIncognito) {
        ({ browserContextId: ctx } = await b.call('Target.createBrowserContext', { disposeOnDetach: false }));
        spec.browserContextId = ctx;
      }
      const { targetId } = await b.call('Target.createTarget', spec);
      s = { targetId, incognito: !!ctx, context: ctx, lastUsed: Date.now() };
      await this.attach(b, s);
      b.sessions.set(name, s);
    }
    if (url) await this.navigate(b, s, url);
    return s;
  }

  async session(b, name) {
    const s = b.sessions.get(name);
    if (!s) throw new Error('no tab bound: beam open <url> --profile ' + b.name);
    return s;
  }

  async navigate(b, s, url) {
    const t0 = Date.now();
    const loaded = b.waitFor('Page.loadEventFired', s.sid, LOAD_MS);
    const r = await b.call('Page.navigate', { url }, s.sid);
    if (r.errorText) {
      loaded.cancel();
      /* a link that downloads a file "aborts" the navigation: that is a download, not an error */
      if (/ERR_ABORTED/.test(r.errorText)) {
        for (let i = 0; i < 10; i++) {
          const d = (b.downloads || []).filter((x) => x.t >= t0 - 500).pop();
          if (d) { s.navDownload = d.name; return; }
          await sleep(100);
        }
      }
      throw new Error('navigation failed: ' + r.errorText + ' ' + url);
    }
    if (r.loaderId) await loaded; else loaded.cancel();
  }

  async info(b, s) {
    const { targetInfo } = await b.call('Target.getTargetInfo', { targetId: s.targetId });
    return { tab: this.tabNo(b, s.targetId), url: targetInfo.url, title: targetInfo.title };
  }

  /* ---------------------------------------------------------- page side */

  /* frame index (0 = top, then document order) -> CDP frame id */
  async frames(b, s) {
    const { frameTree } = await b.call('Page.getFrameTree', {}, s.sid);
    const out = [];
    (function walk(node, parent) {
      const i = out.length;
      out.push({ frame: i, parent, id: node.frame.id, url: node.frame.url });
      (node.childFrames || []).forEach((c) => walk(c, i));
    })(frameTree, null);
    return out;
  }

  async evaluate(b, s, expression, contextId) {
    const params = { expression, awaitPromise: true, returnByValue: true };
    if (contextId) params.contextId = contextId;
    const r = await b.call('Runtime.evaluate', params, s.sid, LOAD_MS + 15000);
    if (r.exceptionDetails) {
      const d = r.exceptionDetails;
      throw new Error((d.exception && d.exception.description) || d.text || 'page error');
    }
    return r.result && r.result.value;
  }

  /* agent.js + the command in one evaluation, in the isolated world "beam"
     of that frame (the same world on every call, so refs survive) */
  async run(b, s, cmd, frameIndex) {
    if (s.dialog) throw new Error(dialogMsg(s.dialog));
    const list = await this.frames(b, s);
    const fi = frameIndex == null ? 0 : Number(frameIndex);
    const f = list[fi];
    if (!f) throw new Error('no frame ' + frameIndex + ' (beam frames lists them)');
    const { executionContextId } = await b.call('Page.createIsolatedWorld',
      { frameId: f.id, worldName: 'beam', grantUniveralAccess: false }, s.sid);
    /* the main-world shim and the agent stay in the page between commands:
       their sources travel only when this document does not have them yet */
    if (fi === 0) {
      try {
        const want = srcVersion('shim.js');
        const has = await this.evaluate(b, s, 'window.__beamShim === ' + JSON.stringify(want));
        if (!has) await this.evaluate(b, s, src('shim.js'));
      } catch (e) {}
    }
    const c = Object.assign({}, cmd);
    delete c.frame; delete c.session; delete c.id; delete c.timeout;
    const call = '\n;(async (c) => {' +
      'if (!window.__beam || window.__beam.version !== ' + JSON.stringify(srcVersion('agent.js')) + ') return { missing: true };' +
      'try { return { ok: true, r: await window.__beam.run(c) }; }' +
      'catch (e) { return { ok: false, e: String(e && e.message || e), partial: e && e.partial }; } })(' +
      JSON.stringify(c) + ')';
    let g = await this.withDialog(b, s, this.evaluate(b, s, call, executionContextId));
    if (!g.dialog && g.value && g.value.missing) {
      g = await this.withDialog(b, s, this.evaluate(b, s, src('agent.js') + call, executionContextId));
    }
    if (g.dialog) return { done: cmd.op, dialog: g.dialog, note: dialogMsg(g.dialog) };
    const out = g.value;
    if (!out) throw new Error('no answer from the page');
    if (!out.ok) {
      const err = new Error(out.e + (out.partial ? ' — partial: ' + JSON.stringify(out.partial) : ''));
      throw err;
    }
    if (fi && out.r && typeof out.r === 'object') tag(out.r, fi);
    return out.r;
  }

  async everyFrame(b, s, cmd) {
    const list = await this.frames(b, s);
    const parts = [], skipped = [];
    for (const f of list) {
      try { parts.push({ frame: f.frame, data: await this.run(b, s, cmd, f.frame) }); }
      catch (e) { skipped.push({ frame: f.frame, error: String(e.message || e) }); }
    }
    if (!parts.length) throw new Error('no frame answered');
    const withSkipped = (o) => (skipped.length ? Object.assign(o, { skipped }) : o);
    const top = parts[0].data;
    if (cmd.op === 'snap') {
      return withSkipped({
        url: top.url, title: top.title,
        elements: parts.reduce((n, p) => n + (p.data.elements || 0), 0),
        outline: parts.map((p) => (p.frame ? '── frame ' + p.frame + ' · ' + p.data.url + ' ──\n' : '') + p.data.outline).join('\n\n')
      });
    }
    if (cmd.op === 'fields') {
      return withSkipped({ url: top.url, count: parts.reduce((n, p) => n + (p.data.count || 0), 0), fields: parts.flatMap((p) => p.data.fields || []) });
    }
    if (cmd.op === 'text' || cmd.op === 'html') {
      const key = cmd.op;
      return withSkipped({
        url: top.url, chars: parts.reduce((n, p) => n + (p.data.chars || 0), 0),
        [key]: parts.map((p) => (p.frame ? '── frame ' + p.frame + ' ──\n' : '') + (p.data[key] || '')).join('\n\n')
      });
    }
    return parts.map((p) => ({ frame: p.frame, result: p.data }));
  }

  /* A confirm() or prompt() opened by what we just did blocks the page, and
     the call that caused it with it. Whichever comes first: the answer, or
     the dialog (an alert is accepted on the spot, so its call finishes). */
  async withDialog(b, s, p) {
    const d = b.waitFor('Page.javascriptDialogOpening', s.sid, 600000);
    try {
      const r = await Promise.race([p, d.then((x) => ({ __dialog: x }))]);
      if (r && r.__dialog) {
        if (r.__dialog.type === 'alert' || r.__dialog.type === 'beforeunload') return { value: await p };
        p.catch(() => {});
        return { dialog: { type: r.__dialog.type, message: r.__dialog.message } };
      }
      return { value: r };
    } finally { d.cancel(); }
  }

  /* ------------------------------------------------------- real input */

  async mouseClick(b, s, x, y) {
    const base = { x, y, button: 'left', clickCount: 1 };
    await b.call('Input.dispatchMouseEvent', Object.assign({ type: 'mouseMoved' }, base, { button: 'none' }), s.sid);
    await b.call('Input.dispatchMouseEvent', Object.assign({ type: 'mousePressed', buttons: 1 }, base), s.sid);
    const g = await this.withDialog(b, s,
      b.call('Input.dispatchMouseEvent', Object.assign({ type: 'mouseReleased', buttons: 0 }, base), s.sid));
    return g.dialog || null;
  }

  async click(b, s, cmd) {
    const xy = /^xy=(\d+(?:\.\d+)?),(\d+(?:\.\d+)?)$/.exec(String(cmd.target || ''));
    if (cmd.frame != null && Number(cmd.frame) !== 0) return this.run(b, s, cmd, cmd.frame);
    let x, y;
    if (xy) { x = Number(xy[1]); y = Number(xy[2]); }
    else {
      let r;
      try { r = await this.run(b, s, { op: 'rect', target: cmd.target }); }
      catch (e) {
        /* no size on screen (a control that only exists for scripts): the
           agent's own click still reaches its handlers */
        if (/no size on screen/.test(e.message)) return this.run(b, s, cmd);
        throw e;
      }
      const at = parseAt(cmd.at);
      x = at ? r.x + at[0] : r.x + r.w / 2;
      y = at ? r.y + at[1] : r.y + r.h / 2;
    }
    const dialog = await this.mouseClick(b, s, x, y);
    if (!dialog) await sleep(60);
    const out = { clicked: String(cmd.target), x: Math.round(x), y: Math.round(y), trusted: true };
    if (dialog) Object.assign(out, { dialog, note: dialogMsg(dialog) });
    return out;
  }

  async key(b, s, spec) {
    const parts = String(spec).split('+');
    const name = parts.pop() || '+';
    let modifiers = 0;
    for (const m of parts) modifiers |= MODS[m] || 0;
    const def = KEYS[name];
    const ev = def
      ? { key: name === 'Space' ? ' ' : name, code: def[0], windowsVirtualKeyCode: def[1], text: modifiers ? '' : def[2] }
      : { key: name, code: name.length === 1 ? (/[a-z]/i.test(name) ? 'Key' + name.toUpperCase() : /\d/.test(name) ? 'Digit' + name : '') : name,
        windowsVirtualKeyCode: name.length === 1 ? name.toUpperCase().charCodeAt(0) : 0, text: modifiers ? '' : (name.length === 1 ? name : '') };
    const g = await this.withDialog(b, s,
      b.call('Input.dispatchKeyEvent', Object.assign({ type: ev.text ? 'keyDown' : 'rawKeyDown', modifiers }, ev), s.sid));
    if (g.dialog) return g.dialog;
    await b.call('Input.dispatchKeyEvent', Object.assign({ type: 'keyUp', modifiers }, ev, { text: undefined }), s.sid);
    return null;
  }

  async press(b, s, cmd) {
    if (s.dialog) throw new Error(dialogMsg(s.dialog));
    if (cmd.target) await this.click(b, s, { target: cmd.target, frame: cmd.frame });
    if (cmd.text) await b.call('Input.insertText', { text: String(cmd.text) }, s.sid);
    const dialog = cmd.key ? await this.key(b, s, cmd.key) : null;
    if (!dialog) await sleep(60);
    const out = { pressed: cmd.key || null, typed: cmd.text ? String(cmd.text).length + ' characters' : undefined, trusted: true };
    if (dialog) Object.assign(out, { dialog, note: dialogMsg(dialog) });
    return out;
  }

  /* ----------------------------------------------------------- shots */

  async shot(b, s, cmd) {
    const format = cmd.png ? 'png' : 'jpeg';
    /* at 1 css px a pixel: Claude shrinks anything past 1568 px anyway, so the Retina
       double size cost 4× the bytes for nothing; a cleaner jpeg keeps small text readable */
    const params = { format, captureBeyondViewport: false };
    if (format === 'jpeg') params.quality = cmd.quality || 72;
    let extra = {};
    if (cmd.target) {
      const r = await this.run(b, s, { op: 'rect', target: cmd.target });
      const sc = await this.evaluate(b, s, '[scrollX, scrollY]');
      params.clip = { x: r.x + sc[0], y: r.y + sc[1], width: r.w, height: r.h, scale: cmd.hires ? r.dpr : 1 };
    } else if (cmd.marks) {
      const m = await this.run(b, s, { op: 'marks', sel: cmd.sel, max: cmd.max });
      await this.evaluate(b, s, drawMarks(m.boxes));
      extra = { marked: m.boxes.length, title: m.title, url: m.url, elements: m.elements, outline: m.outline };
    }
    if (!params.clip && !cmd.hires) {
      const m = await b.call('Page.getLayoutMetrics', {}, s.sid);
      const vp = m.cssVisualViewport || m.visualViewport || {};
      const w = vp.clientWidth || 1200, h = vp.clientHeight || 800;
      params.clip = { x: vp.pageX || 0, y: vp.pageY || 0, width: w, height: h, scale: Math.min(1, 1568 / Math.max(w, h)) };
    }
    let data;
    try { ({ data } = await b.call('Page.captureScreenshot', params, s.sid)); }
    finally { if (cmd.marks) { try { await this.evaluate(b, s, 'document.getElementById("__beam_marks")?.remove()'); } catch (e) {} } }
    const dataUrl = 'data:image/' + format + ';base64,' + data;
    return Object.assign({ dataUrl, bytes: dataUrl.length }, extra);
  }

  /* ------------------------------------------------------ tab guard */

  /* A tab can be used by the person between two commands. Before writing,
     the url must still be the one the last command left; if it is not,
     stop (--force goes on anyway), as the extension does. */
  async guardUrl(b, s, cmd) {
    if (cmd.force || !s.curUrl || WRITE_OPS.indexOf(cmd.op) < 0) return;
    if (cmd.op === 'do' && !(cmd.steps || []).some((x) => WRITE_OPS.indexOf(x.op) >= 0)) return;
    let url;
    try { url = (await b.call('Target.getTargetInfo', { targetId: s.targetId })).targetInfo.url; } catch (e) { return; }
    if (url === s.curUrl) return;
    throw new Error('the tab was changed from outside: it is now ' + url + ' instead of ' + s.curUrl +
      '. `beam nav <url>` to go back, or repeat with --force if that is what you want.');
  }

  async remember(b, s) {
    try { s.curUrl = (await b.call('Target.getTargetInfo', { targetId: s.targetId })).targetInfo.url; } catch (e) {}
  }

  /* ------------------------------------------------- page, isolated */

  /* one expression in Beam's isolated world of the top frame */
  async iso(b, s, expr) {
    const list = await this.frames(b, s);
    const { executionContextId } = await b.call('Page.createIsolatedWorld',
      { frameId: list[0].id, worldName: 'beam', grantUniveralAccess: false }, s.sid);
    return this.evaluate(b, s, expr, executionContextId);
  }

  async state(b, s) {
    if (s.dialog) return null;
    try {
      return await Promise.race([this.iso(b, s, kit.STATE_JS), sleep(4000).then(() => null)]);
    } catch (e) { return null; }
  }

  /* Runs an action and answers with what it changed: the state before, the
     action, then the page left to settle (a navigation it started is waited
     for; otherwise two equal reads 250 ms apart, at most SETTLE_MS). */
  async withChanges(b, s, cmd, act) {
    if (cmd.diff === false || cmd.dry || DIFF_OPS.indexOf(cmd.op) < 0 || (cmd.frame != null && cmd.frame !== 0 && cmd.frame !== '0')) return act();
    const before = await this.state(b, s);
    const netFrom = s.netSeq || 0;
    let mainId = null;
    try { mainId = (await this.frames(b, s))[0].id; } catch (e) {}
    let navigating = false, loaded = false;
    const off1 = b.on('Page.frameStartedLoading', (p) => { if (!mainId || p.frameId === mainId) navigating = true; }, s.sid);
    const off2 = b.on('Page.loadEventFired', () => { loaded = true; }, s.sid);
    let out;
    const t0 = Date.now();
    try { out = await act(); }
    catch (e) { off1(); off2(); throw e; }
    try {
      if (out && out.dialog) return out;
      const after = await this.settle(b, s, t0, () => navigating, () => loaded);
      let changes = kit.diffState(before, after);
      /* nothing yet: a toast or a re-render a moment later is common */
      if (changes && changes.nothing) {
        await sleep(200);
        const later = await this.state(b, s);
        if (later) changes = kit.diffState(before, later);
      }
      const dls = (b.downloads || []).filter((d) => d.t >= t0 - 50);
      if (changes && dls.length) {
        changes.downloads = dls.map((d) => ({ name: d.name, state: d.state, file: d.file }));
        delete changes.nothing;
      }
      if (changes && s.net) {
        const reqs = [...s.net.values()].filter((r) => r.n > netFrom && (r.type === 'xmlhttprequest' || r.type === 'main_frame' ||
          r.method !== 'GET' || r.error || (r.status && r.status >= 400)));
        if (reqs.length) {
          changes.requests = reqs.slice(-12).map((r) => ({ n: r.n, method: r.method, url: r.url.slice(0, 160), status: r.status, error: r.error }));
          delete changes.nothing;
        }
      }
      if (changes && out && typeof out === 'object' && !Array.isArray(out)) out.effect = changes;
      else if (changes) out = { result: out, effect: changes };
      return out;
    } finally { off1(); off2(); }
  }

  /* After an action: a navigation it started is waited for (load event),
     then the requests the action started must be over for QUIET_MS (those
     older than BUSY_MS, like long polls, do not count), at most SETTLE_MS. */
  async settle(b, s, t0, navigating, loaded) {
    const QUIET_MS = 100, BUSY_MS = 2500, STEP = 25;
    await sleep(STEP);
    if (navigating() && !loaded()) {
      while (!loaded() && Date.now() - t0 < LOAD_MS) await sleep(50);
    }
    const t1 = Date.now();
    let quietAt = 0;
    while (Date.now() - t1 < SETTLE_MS) {
      const now = Date.now();
      /* a navigation that starts late (a script that redirects) counts too */
      if (navigating() && !loaded()) { quietAt = 0; if (now - t0 < LOAD_MS) { await sleep(50); continue; } }
      const busy = s.inflight ? [...s.inflight.values()].some((t) => t >= t0 - 50 && now - t < BUSY_MS) : false;
      if (busy) quietAt = 0;
      else if (!quietAt) quietAt = now;
      else if (now - quietAt >= QUIET_MS) break;
      await sleep(STEP);
    }
    return this.state(b, s);
  }

  /* ------------------------------------------------------- handoff */

  /* the Continua / Annulla bar; it is put back after a navigation */
  async banner(b, s, cmd) {
    return this.iso(b, s, kit.bannerJs(cmd.text, cmd.remove === true));
  }

  /* ------------------------------------------------------- console */

  /* console messages, uncaught errors and Chrome's own log lines (failed
     loads, CSP, deprecations) of the session's tab. Off until the first
     `beam console`; --reload clears it and reloads, to catch the page load. */
  async console(b, s, cmd) {
    if (!s.cons) {
      s.cons = [];
      const push = (e) => { s.cons.push(e); if (s.cons.length > 500) s.cons.shift(); };
      const argText = (a) => a.type === 'string' ? a.value : a.value !== undefined ? JSON.stringify(a.value)
        : a.description || a.type;
      b.on('Runtime.consoleAPICalled', (p) => {
        const f = p.stackTrace && p.stackTrace.callFrames && p.stackTrace.callFrames[0];
        push({ t: Date.now(), level: p.type === 'warning' ? 'warn' : p.type === 'error' || p.type === 'assert' ? 'error' : p.type,
          source: 'console', text: (p.args || []).map(argText).join(' ').slice(0, 800),
          at: f ? f.url + ':' + (f.lineNumber + 1) : '' });
      }, s.sid);
      b.on('Runtime.exceptionThrown', (p) => {
        const d = p.exceptionDetails || {};
        push({ t: Date.now(), level: 'error', source: 'exception',
          text: String((d.exception && d.exception.description) || d.text || 'error').split('\n').slice(0, 3).join(' | ').slice(0, 800),
          at: d.url ? d.url + ':' + (d.lineNumber + 1) : '' });
      }, s.sid);
      b.on('Log.entryAdded', (p) => {
        const e = p.entry || {};
        push({ t: Date.now(), level: e.level === 'warning' ? 'warn' : e.level, source: e.source,
          text: String(e.text || '').slice(0, 800), at: e.url ? e.url + (e.lineNumber != null ? ':' + (e.lineNumber + 1) : '') : '' });
      }, s.sid);
      await b.call('Runtime.enable', {}, s.sid);
      await b.call('Log.enable', {}, s.sid);
    }
    if (cmd.reload) {
      s.cons.length = 0;
      const loaded = b.waitFor('Page.loadEventFired', s.sid, LOAD_MS);
      await b.call('Page.reload', {}, s.sid);
      await loaded;
      await sleep(Number(cmd.wait) || 1500);
    }
    const rank = { error: 3, warn: 2, info: 1, log: 1 };
    let rows = s.cons.slice();
    const total = rows.length;
    if (cmd.level) { const min = rank[String(cmd.level).replace(/^warning$/, 'warn')] || 0; rows = rows.filter((r) => (rank[r.level] || 0) >= min); }
    if (cmd.filter) { const f = String(cmd.filter).toLowerCase(); rows = rows.filter((r) => (r.text + ' ' + r.at).toLowerCase().includes(f)); }
    rows = rows.slice(-(Number(cmd.last) || 60));
    const out = { count: rows.length, total, errors: s.cons.filter((r) => r.level === 'error').length,
      warnings: s.cons.filter((r) => r.level === 'warn').length, messages: rows.map(({ t, ...r }) => r) };
    if (cmd.clear) { s.cons.length = 0; out.cleared = true; }
    return out;
  }

  /* ------------------------------------------------------- cookies */

  /* the cookies the page's own url and its frames and requests get, and its
     local/session storage. Never the whole profile's cookie jar. */
  async cookies(b, s, cmd) {
    const info = await this.info(b, s);
    const urls = new Set([info.url]);
    for (const f of await this.frames(b, s)) if (/^https?:/.test(f.url)) urls.add(f.url);
    if (s.net) for (const r of s.net.values()) if (/^https?:/.test(r.url)) { try { urls.add(new URL(r.url).origin + '/'); } catch (e) {} }
    const { cookies } = await b.call('Network.getCookies', { urls: [...urls].slice(0, 200) }, s.sid);
    const host = (() => { try { return new URL(info.url).hostname; } catch (e) { return ''; } })();
    let storage = null;
    try { storage = await this.iso(b, s, kit.storageJs(cmd.values === true)); } catch (e) {}
    return { url: info.url, cookies: kit.cookieRows(cookies, host, cmd.values === true), storage };
  }

  /* `beam cookies audit <url>`: a fresh Incognito window with no cookies,
     the page loaded, what it sets and calls before any consent; then the
     banner's accept clicked for real and what it adds. The window and its
     cookie jar are thrown away at the end. */
  async cookieAudit(b, cmd) {
    if (!cmd.url) throw new Error('beam cookies audit <url>');
    const wait = Number(cmd.wait) || 4000;
    const { browserContextId: ctx } = await b.call('Target.createBrowserContext', { disposeOnDetach: false });
    const { targetId } = await b.call('Target.createTarget', { url: 'about:blank', browserContextId: ctx, newWindow: true, background: true });
    const t = { targetId, own: true, incognito: true, context: ctx, lastUsed: Date.now() };
    const reqs = [];
    try {
      await this.attach(b, t);
      await b.call('Network.enable', {}, t.sid);
      b.on('Network.requestWillBeSent', (p) => { reqs.push({ url: String(p.request.url), phase: t.phase }); }, t.sid);
      t.phase = 'before';
      const loaded = b.waitFor('Page.loadEventFired', t.sid, LOAD_MS);
      const nav = await b.call('Page.navigate', { url: cmd.url }, t.sid);
      if (nav.errorText) { loaded.cancel(); throw new Error('navigation failed: ' + nav.errorText); }
      try { await loaded; } catch (e) {}
      await sleep(wait);
      const snapshot = async () => {
        const { cookies } = await b.call('Storage.getCookies', { browserContextId: ctx });
        let storage = null;
        try { storage = await this.iso(b, t, kit.storageJs(false)); } catch (e) {}
        return { cookies, storage };
      };
      const host = new URL(cmd.url).hostname;
      const mine = kit.site(host);
      const before = await snapshot();
      const out = { url: cmd.url, waited: wait };
      const summarize = (list) => {
        const third = [...new Set(list.map((r) => { try { return new URL(r.url).hostname; } catch (e) { return ''; } })
          .filter((h) => h && /^https?:/.test('https://' + h) && kit.site(h) !== mine))].sort();
        const consent = list.map((r) => kit.consentHit(r.url)).filter((x) => x && (x.gcs || /collect/.test(x.path)));
        return { thirdPartyHosts: third, googleHits: consent.slice(0, 20) };
      };
      out.beforeConsent = Object.assign({
        cookies: kit.cookieRows(before.cookies, host, false), storage: before.storage
      }, summarize(reqs.filter((r) => r.phase === 'before')));
      out.beforeConsent.trackers = out.beforeConsent.cookies.filter((c) => c.tracker).map((c) => c.name);
      if (cmd.accept !== false) {
        let target = cmd.accept && cmd.accept !== true ? String(cmd.accept) : null;
        let found = null;
        if (!target) {
          found = await this.iso(b, t, kit.FIND_ACCEPT_JS);
          if (found) target = 'css=' + found.sel;
        }
        if (!target) out.accept = { clicked: false, note: 'no consent banner button found: pass --accept <target>' };
        else {
          t.phase = 'after';
          await this.click(b, t, { target });
          out.accept = { clicked: true, target, text: found ? found.text : undefined };
          await sleep(wait);
          const after = await snapshot();
          const key = (c) => c.name + '|' + c.domain;
          const had = new Set(before.cookies.map(key));
          const added = after.cookies.filter((c) => !had.has(key(c)));
          out.afterConsent = Object.assign({ addedCookies: kit.cookieRows(added, host, false), storage: after.storage },
            summarize(reqs.filter((r) => r.phase === 'after')));
        }
      }
      return out;
    } finally {
      try { await b.call('Target.closeTarget', { targetId }); } catch (e) {}
      try { await b.call('Target.disposeBrowserContext', { browserContextId: ctx }); } catch (e) {}
    }
  }

  /* ------------------------------------------------------- network */

  /* The requests of the session's tab: method, url, type, status, time.
     No bodies, no headers. The first `beam network` turns it on. */
  async network(b, s, cmd) {
    if (!s.net) {
      /* bodies stay in Chrome's buffer for `--body`, up to these sizes */
      await b.call('Network.enable', { maxTotalBufferSize: 30e6, maxResourceBufferSize: 3e6, maxPostDataSize: 200000 }, s.sid);
      s.net = new Map();
      s.netSeq = 0;
      const TYPES = { Document: 'main_frame', XHR: 'xmlhttprequest', Fetch: 'xmlhttprequest', Script: 'script',
        Stylesheet: 'stylesheet', Image: 'image', Font: 'font', Media: 'media', Ping: 'ping', Other: 'other' };
      b.on('Network.requestWillBeSent', (p) => {
        s.net.set(p.requestId, { n: ++s.netSeq, id: p.requestId, method: p.request.method, url: String(p.request.url).slice(0, 2000),
          type: TYPES[p.type] || String(p.type || 'other').toLowerCase(), t: p.timestamp, status: null,
          reqHeaders: p.request.headers, postData: p.request.postData, hasPost: !!p.request.hasPostData });
        if (s.net.size > 500) s.net.delete(s.net.keys().next().value);
      }, s.sid);
      b.on('Network.responseReceived', (p) => {
        const r = s.net.get(p.requestId);
        if (r) { r.status = p.response.status; r.cache = !!p.response.fromDiskCache; r.mime = p.response.mimeType; r.resHeaders = p.response.headers; }
      }, s.sid);
      b.on('Network.loadingFinished', (p) => { const r = s.net.get(p.requestId); if (r) r.ms = Math.round((p.timestamp - r.t) * 1000); }, s.sid);
      b.on('Network.loadingFailed', (p) => { const r = s.net.get(p.requestId); if (r) { r.error = p.errorText; r.ms = Math.round((p.timestamp - r.t) * 1000); } }, s.sid);
      return { count: 0, total: 0, tab: this.tabNo(b, s.targetId), requests: [],
        note: 'network log on for this tab from now: act on the page, then `beam network` again' };
    }
    let rows = [...s.net.values()];
    const total = rows.length;
    const short = { xhr: 'xmlhttprequest', doc: 'main_frame', js: 'script', css: 'stylesheet', img: 'image' };
    if (cmd.filter) rows = rows.filter((r) => r.url.includes(String(cmd.filter)));
    if (cmd.type) { const want = String(cmd.type).split(',').map((x) => short[x] || x); rows = rows.filter((r) => want.includes(r.type)); }
    if (cmd.method) rows = rows.filter((r) => r.method === String(cmd.method).toUpperCase());
    if (cmd.failed) rows = rows.filter((r) => r.error || (r.status && r.status >= 400));
    if (cmd.body != null && cmd.body !== false) {
      /* one request in full: --body <n>, or the last one the filters leave */
      const want = cmd.body === true ? null : Number(String(cmd.body).replace(/^#/, ''));
      const r = want ? [...s.net.values()].find((x) => x.n === want) : rows[rows.length - 1];
      if (!r) throw new Error(want ? 'no request #' + want + ' in the log' : 'no request matches');
      return this.requestDetail(b, s, r, cmd);
    }
    rows = rows.slice(-(Number(cmd.last) || 50));
    const out = { count: rows.length, total, tab: this.tabNo(b, s.targetId),
      requests: rows.map((r) => ({ n: r.n, method: r.method, url: r.url, type: r.type, status: r.status, ms: r.ms, cache: r.cache, error: r.error })) };
    if (cmd.clear) { s.net.clear(); out.cleared = true; }
    return out;
  }

  /* a request with its headers, form data and response body. Cookies,
     tokens and passwords are shown only as their length. */
  async requestDetail(b, s, r, cmd) {
    const SECRET_H = /^(cookie|set-cookie|authorization|proxy-authorization|x-api-key|x-auth-token|x-csrf-token|x-wp-nonce)$/i;
    const SECRET_K = /pass|pwd|secret|token|nonce|session|auth|key$|card|cvv|iban/i;
    const heads = (h) => Object.fromEntries(Object.entries(h || {}).map(([k, v]) =>
      [k, SECRET_H.test(k) && !cmd.secrets ? '<' + String(v).length + ' chars>' : String(v).slice(0, 300)]));
    let post = r.postData;
    if (post == null && r.hasPost) { try { post = (await b.call('Network.getRequestPostData', { requestId: r.id }, s.sid)).postData; } catch (e) {} }
    let form = null;
    const ct = String(Object.entries(r.reqHeaders || {}).find(([k]) => /^content-type$/i.test(k))?.[1] || '');
    if (post != null && /x-www-form-urlencoded/.test(ct)) {
      form = {};
      for (const [k, v] of new URLSearchParams(post)) form[k] = SECRET_K.test(k) && !cmd.secrets ? '<' + v.length + ' chars>' : v.slice(0, 500);
      post = undefined;
    } else if (post != null) {
      post = String(post);
      if (!cmd.secrets) post = post.replace(/("?(?:[\w-]*(?:pass|pwd|secret|token|nonce)[\w-]*)"?\s*[:=]\s*"?)([^"&,}\s]+)/gi, (m, a, v) => a + '<' + v.length + ' chars>');
      post = post.slice(0, 4000);
    }
    let body = null;
    const max = Number(cmd.max) || 4000;
    if (r.status != null && !r.error) {
      try {
        const g = await b.call('Network.getResponseBody', { requestId: r.id }, s.sid);
        if (g.base64Encoded) body = '<binary, ' + Math.round(g.body.length * 0.75) + ' bytes>';
        else body = g.body.length > max ? g.body.slice(0, max) + '\n… (' + g.body.length + ' characters, --max to see more)' : g.body;
      } catch (e) { body = '<not available: ' + String(e.message || e).replace(/^Network\.getResponseBody: /, '') + '>'; }
    }
    return { request: { n: r.n, method: r.method, url: r.url, type: r.type, status: r.status, ms: r.ms, error: r.error, mime: r.mime,
      requestHeaders: heads(r.reqHeaders), form, postData: post, responseHeaders: heads(r.resHeaders), body } };
  }

  /* -------------------------------------------------------- dispatch */

  async dispatch(name, cmd, files) {
    this.need(name);
    const b = await this.browser(name);
    b.lastUsed = Date.now();
    const sname = cmd.session != null && cmd.session !== '' ? String(cmd.session) : 'default';
    const s0 = b.sessions.get(sname);
    /* the app's timeline picture is not a use of the tab */
    if (cmd.op === 'thumb') return s0 ? this.thumb(b, s0) : null;
    if (s0) { s0.lastUsed = Date.now(); s0.lastCmd = Date.now(); }
    /* a confirm or prompt holds the page: any call into it would hang until it
       is answered, so say so at once */
    if (s0 && s0.dialog && !DIALOG_FREE.has(cmd.op)) {
      if (cmd.op === 'state') return { url: (await this.info(b, s0).catch(() => ({}))).url, dialog: s0.dialog, note: dialogMsg(s0.dialog) };
      throw new Error(dialogMsg(s0.dialog));
    }

    switch (cmd.op) {
      case 'ping':
        return { pong: true, managed: name, browser: (await b.call('Browser.getVersion', {})).product, headless: !b.visible };

      case 'open': {
        if (!cmd.url) throw new Error('missing url');
        const s = await this.tabFor(b, sname, cmd.url, { fresh: cmd.new === true, incognito: cmd.incognito === true ? true : undefined });
        await this.remember(b, s);
        if (cmd.focus && b.visible) await b.call('Target.activateTarget', { targetId: s.targetId });
        return Object.assign(await this.info(b, s), { session: sname, managed: name, incognito: s.incognito }, downloaded(s));
      }
      case 'nav': {
        const s = await this.session(b, sname);
        await this.navigate(b, s, cmd.url);
        await this.remember(b, s);
        return Object.assign({ url: (await this.info(b, s)).url }, downloaded(s));
      }
      case 'reload': {
        const s = await this.session(b, sname);
        const loaded = b.waitFor('Page.loadEventFired', s.sid, LOAD_MS);
        await b.call('Page.reload', {}, s.sid);
        await loaded;
        return { url: (await this.info(b, s)).url };
      }
      case 'back': case 'forward': {
        const s = await this.session(b, sname);
        const h = await b.call('Page.getNavigationHistory', {}, s.sid);
        const e = h.entries[h.currentIndex + (cmd.op === 'back' ? -1 : 1)];
        if (!e) throw new Error('no page to go ' + cmd.op + ' to');
        const loaded = b.waitFor('Page.loadEventFired', s.sid, LOAD_MS);
        await b.call('Page.navigateToHistoryEntry', { entryId: e.id }, s.sid);
        /* a page restored from the back/forward cache fires no load event:
           it is done when it shows the entry's url, fully loaded */
        let settled = false;
        const ready = (async () => {
          const until = Date.now() + LOAD_MS;
          while (!settled && Date.now() < until) {
            await sleep(100);
            try {
              const r = await b.call('Runtime.evaluate', { expression: 'location.href + "\\n" + document.readyState', returnByValue: true }, s.sid, 2000);
              const [href, st] = String(r.result.value || '').split('\n');
              if (href === e.url && st === 'complete') return;
            } catch (err) {}
          }
        })();
        await Promise.race([loaded.catch(() => {}), ready]);
        settled = true;
        loaded.cancel();
        return { url: (await this.info(b, s)).url };
      }
      case 'tabs': {
        const { targetInfos } = await b.call('Target.getTargets', {});
        const cur = s0 && s0.targetId;
        const owners = new Map([...b.sessions].map(([n, s]) => [s.targetId, n]));
        return targetInfos.filter((t) => t.type === 'page').map((t) => ({
          tab: this.tabNo(b, t.targetId), active: false, current: t.targetId === cur,
          beam: owners.get(t.targetId) || false, title: t.title, url: t.url
        }));
      }
      case 'sessions': {
        const rows = [];
        for (const [n, s] of b.sessions) {
          let i = {};
          try { i = await this.info(b, s); } catch (e) {}
          rows.push({ session: n, tab: i.tab, incognito: s.incognito, title: i.title, url: i.url, current: n === sname });
        }
        return rows;
      }
      case 'use': {
        const want = Number(cmd.tab);
        const hit = [...b.tabIds].find(([, n]) => n === want);
        if (!hit) throw new Error('no tab ' + cmd.tab + ' (beam tabs --profile ' + name + ')');
        const s = { targetId: hit[0], lastUsed: Date.now() };
        await this.attach(b, s);
        b.sessions.set(sname, s);
        return Object.assign(await this.info(b, s), { session: sname });
      }
      case 'focus': {
        const s = await this.session(b, sname);
        if (!b.visible) return Object.assign(await this.info(b, s), { focused: false, note: 'headless: `beam managed show ' + name + '` to see its windows' });
        await b.call('Target.activateTarget', { targetId: s.targetId });
        return Object.assign(await this.info(b, s), { focused: true });
      }
      case 'close': case 'end': {
        const s = b.sessions.get(sname);
        if (!s) return cmd.op === 'end' ? { ended: false, session: sname } : { closed: null };
        try { await b.call('Target.closeTarget', { targetId: s.targetId }); } catch (e) {}
        if (s.context) { try { await b.call('Target.disposeBrowserContext', { browserContextId: s.context }); } catch (e) {} }
        b.sessions.delete(sname);
        return cmd.op === 'end' ? { ended: true, session: sname, closed: this.tabNo(b, s.targetId) } : { closed: this.tabNo(b, s.targetId) };
      }
      case 'frames': {
        const s = await this.session(b, sname);
        return (await this.frames(b, s)).map((f) => ({ frame: f.frame, parent: f.parent, url: f.url, injectable: true }));
      }
      case 'dialog': {
        const s = await this.session(b, sname);
        if (!s.dialog) return { dialog: null };
        const d = s.dialog;
        const accept = cmd.action !== 'dismiss';
        await b.call('Page.handleJavaScriptDialog', { accept, promptText: cmd.text != null ? String(cmd.text) : undefined }, s.sid);
        s.dialog = null;
        return { dialog: d.type, message: d.message, [accept ? 'accepted' : 'dismissed']: true };
      }
      case 'downloads':
        return this.downloads(b, sname, cmd);
      case 'shot': return this.shot(b, await this.session(b, sname), cmd);
      case 'click': case 'press': {
        const s = await this.session(b, sname);
        await this.guardUrl(b, s, cmd);
        const out = await this.withChanges(b, s, cmd, () => (cmd.op === 'click' ? this.click(b, s, cmd) : this.press(b, s, cmd)));
        await this.remember(b, s);
        return out;
      }
      case 'state': {
        /* the compact state the action reports are made of */
        const s = await this.session(b, sname);
        const st = await this.iso(b, s, kit.STATE_JS);
        if (!cmd.fields) delete st.fields;
        return st;
      }
      case 'banner':
        return this.banner(b, await this.session(b, sname), cmd);
      case 'console':
        return this.console(b, await this.session(b, sname), cmd);
      case 'cookies':
        if (cmd.action === 'audit') return this.cookieAudit(b, cmd);
        return this.cookies(b, await this.session(b, sname), cmd);
      case 'viewport': {
        const s = await this.session(b, sname);
        if (cmd.width != null) {
          await b.call('Emulation.setDeviceMetricsOverride', {
            width: Number(cmd.width), height: Number(cmd.height || 900), deviceScaleFactor: 0, mobile: Number(cmd.width) < 500
          }, s.sid);
        }
        const v = await this.evaluate(b, s, '[innerWidth, innerHeight, outerWidth, outerHeight]');
        return { width: v[0], height: v[1], zoom: 1, window: { width: v[2], height: v[3] },
          asked: cmd.width != null ? { width: Number(cmd.width), height: cmd.height == null ? null : Number(cmd.height) } : undefined };
      }
      case 'upload': case 'drop': {
        const s = await this.session(b, sname);
        const c = Object.assign({}, cmd);
        if (cmd.op === 'upload' && !cmd.b64 && cmd.url) Object.assign(c, await download(cmd.url, cmd.name, cmd.mime));
        if (cmd.op === 'drop') c.files = (cmd.files || []).concat(await Promise.all((cmd.urls || []).map((u) => download(u))));
        return this.withChanges(b, s, cmd, () => this.run(b, s, c, cmd.frame));
      }
      case 'network':
        return this.network(b, await this.session(b, sname), cmd);
      case 'fetch':
        return this.fetchIn(b, await this.session(b, sname), cmd);
      default: {
        const s = await this.session(b, sname);
        if ((cmd.frame === 'all' || cmd.frame === true)) {
          if (READ_OPS.indexOf(cmd.op) < 0) throw new Error('--frame all is for reading only; to act, name one frame (beam frames)');
          return this.everyFrame(b, s, cmd);
        }
        await this.guardUrl(b, s, cmd);
        const out = await this.withChanges(b, s, cmd, () => this.run(b, s, cmd, cmd.frame));
        await this.remember(b, s);
        return out;
      }
    }
  }
}

/* --------------------------------------------------------------- helpers */

/* the url was a file: say so (once) instead of a failed navigation */
function downloaded(s) {
  const n = s.navDownload;
  if (!n) return {};
  s.navDownload = null;
  return { download: n, note: 'the link downloads a file instead of opening a page: `beam downloads --wait` gives its path' };
}

const DIALOG_FREE = new Set(['dialog', 'end', 'close', 'sessions', 'tabs', 'info', 'use', 'ping', 'focus']);

function dialogMsg(d) {
  return 'a ' + d.type + ' dialog is open: "' + String(d.message).slice(0, 200) +
    '". Answer it with `beam dialog accept` or `beam dialog dismiss` (--text for a prompt)';
}

function parseAt(at) {
  if (at == null || at === true) return null;
  const m = /^(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)$/.exec(String(at));
  return m ? [Number(m[1]), Number(m[2])] : null;
}

function tag(out, fid) {
  if (typeof out.outline === 'string') out.outline = out.outline.replace(/@(\d+)\b/g, '@' + fid + ':$1');
  if (typeof out.revealed === 'string') out.revealed = out.revealed.replace(/@(\d+)\b/g, '@' + fid + ':$1');
  if (Array.isArray(out.fields)) out.fields.forEach((f) => { f.ref = String(f.ref).replace(/^@/, '@' + fid + ':'); });
}

/* the @n labels, drawn by the page itself for the time of one capture */
function drawMarks(boxes) {
  return '(() => { const b = ' + JSON.stringify(boxes || []) + ';' +
    'const root = document.createElement("div"); root.id = "__beam_marks";' +
    'root.style.cssText = "position:fixed;inset:0;pointer-events:none;z-index:2147483647";' +
    'for (const x of b) {' +
    ' const r = document.createElement("div");' +
    ' r.style.cssText = `position:absolute;left:${x.x}px;top:${x.y}px;width:${x.w}px;height:${x.h}px;outline:2px solid #e5484d;`;' +
    ' const l = document.createElement("span"); l.textContent = "@" + x.ref;' +
    ' l.style.cssText = "position:absolute;left:-2px;top:-16px;background:#e5484d;color:#fff;font:600 11px/14px -apple-system,sans-serif;padding:0 3px;border-radius:3px";' +
    ' r.appendChild(l); root.appendChild(r); }' +
    '(document.body || document.documentElement).appendChild(root); return b.length; })()';
}

/* Chrome named the file itself (direct mode, the person's own settings):
   the newest file in the downloads folder with that name, or with Chrome's
   " (1)" ending, written after the download began */
function findDownload(dir, name, since) {
  if (!name) return undefined;
  const ext = path.extname(name), base = name.slice(0, name.length - ext.length);
  let best = null;
  try {
    for (const f of fs.readdirSync(dir)) {
      if (f !== name && !(f.startsWith(base + ' (') && f.endsWith(')' + ext))) continue;
      const st = fs.statSync(path.join(dir, f));
      if (st.mtimeMs < since - 2000) continue;
      if (!best || st.mtimeMs > best.t) best = { f: path.join(dir, f), t: st.mtimeMs };
    }
  } catch (e) {}
  return best ? best.f : undefined;
}

async function download(url, name, mime) {
  const r = await fetch(url);
  if (!r.ok) throw new Error('download failed: HTTP ' + r.status + ' ' + url);
  const buf = Buffer.from(await r.arrayBuffer());
  return {
    b64: buf.toString('base64'),
    name: name || new URL(url).pathname.split('/').pop() || 'file',
    mime: mime || r.headers.get('content-type') || 'application/octet-stream'
  };
}

/* A small CDP client over Node's own WebSocket: calls by id, events by
   method (and flat session id). */
/* `sock`: a ready-made WebSocket look-alike (the relay's), else a real one to url */
function connect(url, sock) {
  return new Promise((resolve, reject) => {
    const ws = sock || new WebSocket(url);
    const pending = new Map();
    const listeners = [];
    let seq = 0;
    const b = {
      ws,
      call(method, params, sessionId, ms) {
        return new Promise((res, rej) => {
          if (ws.readyState !== 1) return rej(new Error('the managed browser is gone'));
          const id = ++seq;
          const t = setTimeout(() => { pending.delete(id); rej(new Error(method + ' did not answer')); }, ms || 30000);
          pending.set(id, { res, rej, t, method });
          const msg = { id, method, params: params || {} };
          if (sessionId) msg.sessionId = sessionId;
          ws.send(JSON.stringify(msg));
        });
      },
      on(method, fn, sessionId) {
        const l = { method, fn, sessionId };
        listeners.push(l);
        return () => { const i = listeners.indexOf(l); if (i >= 0) listeners.splice(i, 1); };
      },
      /* resolves on the event, rejects after ms; .cancel() forgets it */
      waitFor(method, sessionId, ms) {
        let off, t;
        const p = new Promise((res, rej) => {
          off = b.on(method, (params) => { clearTimeout(t); off(); res(params); }, sessionId);
          t = setTimeout(() => { off(); rej(new Error('the page did not finish loading within ' + ms + ' ms')); }, ms);
        });
        p.cancel = () => { clearTimeout(t); off(); p.catch(() => {}); };
        return p;
      }
    };
    ws.onopen = () => resolve(b);
    ws.onerror = () => reject(new Error('cannot reach the managed browser'));
    ws.onclose = () => {
      for (const p of pending.values()) { clearTimeout(p.t); p.rej(new Error('the managed browser closed')); }
      pending.clear();
    };
    ws.onmessage = (ev) => {
      let m;
      try { m = JSON.parse(ev.data); } catch (e) { return; }
      if (m.id && pending.has(m.id)) {
        const p = pending.get(m.id);
        pending.delete(m.id);
        clearTimeout(p.t);
        if (m.error) p.rej(new Error(p.method + ': ' + m.error.message));
        else p.res(m.result);
        return;
      }
      /* answered by the person in the window: the page is free again */
      if (m.method === 'Page.javascriptDialogClosed' && m.sessionId) {
        for (const s of (b.sessions || new Map()).values()) if (s.sid === m.sessionId) s.dialog = null;
      }
      if (m.method === 'Page.javascriptDialogOpening' && m.sessionId) {
        /* alerts and leave-page prompts are answered here; a confirm or a
           prompt is a decision, so it waits for `beam dialog` */
        const p = m.params;
        if (p.type === 'alert' || p.type === 'beforeunload') {
          b.call('Page.handleJavaScriptDialog', { accept: true }, m.sessionId).catch(() => {});
        }
        for (const s of (b.sessions || new Map()).values()) {
          if (s.sid === m.sessionId) {
            if (p.type === 'confirm' || p.type === 'prompt') s.dialog = { type: p.type, message: p.message };
            else s.lastAlert = { type: p.type, message: p.message };
          }
        }
      }
      for (const l of listeners.slice()) {
        if (l.method === m.method && (!l.sessionId || l.sessionId === m.sessionId)) l.fn(m.params || {});
      }
    };
  });
}

module.exports = { Managed, connect, dialogMsg };
