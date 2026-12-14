#!/usr/bin/env node
/* Beam — local hub between the CLI and the Chrome extension.
 * HTTP for the CLI, WebSocket (hand-rolled, zero dependencies) for Chrome.
 * Binds to 127.0.0.1 only. It executes nothing: it just relays messages.
 *
 * Two doors, two locks:
 *   /cmd  (HTTP)      requires the shared token in `x-beam-token`, and refuses
 *                     any request that carries a cross-site fetch metadata —
 *                     a web page cannot drive your browser through this port.
 *   upgrade (WS)      only accepts an Origin of chrome-extension://…, so a page
 *                     cannot impersonate the extension and hijack the command
 *                     stream. The socket is not adopted until a `hello` frame.
 *                     Pin a single extension with BEAM_EXTENSION_ID.
 *
 * One socket per Chrome profile. Each copy of the extension sends a
 * `profileId` it made up and keeps in its own storage, plus the name the
 * person gave it in the Beam panel. A command goes to the profile it names
 * (`profile`), else to the one its session was opened in, else to the profile
 * that connected first. A new socket with the same profileId is a
 * service-worker restart and replaces the old one.
 */
'use strict';
const http = require('http');
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');

const { execFile } = require('child_process');
const { chromeProfiles, resolveProfile, openProfile, lastUsedProfile } = require('./chrome');
const { Managed } = require('./managed');
const { Direct, profileName } = require('./direct');

const VERSION = require(path.join(__dirname, '..', 'package.json')).version;
const BUILD = require('./build').hubHash();
const STARTED = Date.now();
const PORT = Number(process.env.BEAM_PORT || 8777);
const GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const EXT_ID = process.env.BEAM_EXTENSION_ID || '';
const HOME = process.env.BEAM_HOME || path.join(os.homedir(), '.beam');

const conns = new Map();    // profile key -> {key, sock, info, alive, since}
const pending = new Map();  // id -> {resolve, timer, conn}
const bySite = new Set();    // sessions whose profile came from config.json "sites"
const bound = new Map();    // session name -> profile key it was opened in ('managed:<name>' for those)
let seq = 0;

const managed = new Managed(HOME);
const direct = new Direct(HOME, PORT);
const say = direct.say;

/* a download that ended shows up in the app's timeline, with its file */
function downloadEvent(rec) {
  events.push({ n: ++evSeq, t: Date.now(), session: rec.session || '—', profile: profileName(rec.profile || '') || '',
    op: 'download', what: String(rec.name || '').slice(0, 200), status: rec.state === 'completed' ? 'ok' : 'error',
    ms: rec.ms, file: rec.file, error: rec.state === 'completed' ? undefined : 'download ' + rec.state });
  if (events.length > 500) events.splice(0, events.length - 500);
}
managed.onDownload = downloadEvent;
direct.onDownload = downloadEvent;

/* ⌥click in the person's Chrome ("picker": false in config.json turns it off) */
direct.pickerOn = () => config().picker !== false && config().direct !== false;

/* How the person wants Claude to change things: "visual" (in the page or
   editor, step by step), "background" (through the site's API, no editor),
   or "auto" (Claude picks). Set in the app; shown by `here` and `picked`. */
function workMode() {
  const m = config().workMode;
  return m === 'visual' || m === 'background' ? m : 'auto';
}

/* With the picker on, the hub connects to Chrome by itself — at start, and
   when Chrome restarts (DevToolsActivePort changes) — so ⌥click works
   before the first command. Chrome asks "Allow?" each time. */
let portSeen = 0;
async function autoConnect() {
  if (!direct.pickerOn() || !direct.available()) return;
  let m = 0;
  try { m = fs.statSync(direct.portFile()).mtimeMs; } catch (e) { return; }
  const st = direct.status();
  if (st.connected) {
    portSeen = m;
    if (!st.picker && direct.b) direct.startPicker(direct.b).catch(() => {});
    return;
  }
  if (m === portSeen || st.waiting || direct.connecting) return;
  portSeen = m;
  /* Chrome (re)started: one request; while it is up no other one starts */
  try { await direct.browser(true); } catch (e) {}
}
setInterval(() => {
  if (!direct.pickerOn() && direct.status().picker) { direct.stopPicker().catch(() => {}); return; }
  autoConnect();
}, 15000);

/* direct mode: the person's own Chrome over DevTools, when they turned
   remote debugging on in it; "direct": false in config.json turns it off */
const useDirect = () => config().direct !== false && direct.available();

/* ---------------------------------------------------------------- config */

/* ~/.beam/config.json, written by the Beam app (or by hand). Read again when
   it changes, so a toggle in the app applies to the next command.
   { "guard": false, "approvalTimeout": 180, "autoLaunch": true,
     "profileMap": { "michele": "Profile 1" },
     "defaultProfile": "produzione",
     "sites": { "search.google.com": "michele", "*.example.com": "work" },
     "profileNotes": { "Profile 1": "account dell'agenzia: siti dei clienti" } } */
let cfgCache = { mtime: 0, data: {} };
function config() {
  const file = path.join(HOME, 'config.json');
  try {
    const st = fs.statSync(file);
    if (st.mtimeMs !== cfgCache.mtime) cfgCache = { mtime: st.mtimeMs, data: JSON.parse(fs.readFileSync(file, 'utf8')) || {} };
  } catch (e) { cfgCache = { mtime: 0, data: {} }; }
  return cfgCache.data;
}

/* The profile config.json's "sites" gives the host of `url`: an exact host,
   or "*.example.com" for it and its subdomains ("example.com" also covers
   "www.example.com"). The longest matching rule wins. */
function siteProfile(url, cfg) {
  const sites = (cfg && cfg.sites) || {};
  let host;
  try { host = new URL(/^[a-z][a-z0-9+.-]*:/i.test(url) ? url : 'https://' + url).hostname.toLowerCase(); }
  catch (e) { return null; }
  let best = null, len = -1;
  for (const rule of Object.keys(sites)) {
    const r = rule.trim().toLowerCase().replace(/^\*\./, '');
    const hit = host === r || host === 'www.' + r || (rule.trim().startsWith('*.') && host.endsWith('.' + r));
    if (hit && r.length > len) { best = sites[rule]; len = r.length; }
  }
  return best ? String(best) : null;
}

/* ------------------------------------------------------------ activity log */

/* What the dashboard shows: every command, its target and how it ended.
   Never the values typed into a page (fill, set and login log no value). */
const events = [];
let evSeq = 0;

function summary(cmd) {
  switch (cmd.op) {
    case 'open': case 'nav': return String(cmd.url || '');
    case 'drag': return cmd.target + ' → ' + cmd.to;
    case 'set': return Object.keys(cmd.map || {}).length + ' fields' + (cmd.dry ? ' (dry)' : '');
    case 'do': return (cmd.steps || []).length + ' steps: ' + (cmd.steps || []).map((s) => s.op).join(', ');
    case 'press': return String(cmd.key || '') + (cmd.text ? ' + text' : '');
    case 'managed': return [cmd.action, cmd.name].filter(Boolean).join(' ');
    case 'fetch': return String(cmd.method || 'GET').toUpperCase() + ' ' + String(cmd.url || '');
    default: return String(cmd.target || cmd.sel || cmd.url || cmd.tab || '');
  }
}

function logStart(cmd) {
  const ev = {
    n: ++evSeq, t: Date.now(), session: cmd.session || 'default', profile: cmd.profile || '',
    op: cmd.op, what: summary(cmd).slice(0, 300), status: 'running'
  };
  events.push(ev);
  if (events.length > 500) events.splice(0, events.length - 500);
  return ev;
}

function logEnd(ev, out) {
  ev.ms = Date.now() - ev.t;
  ev.status = out && out.ok ? 'ok' : 'error';
  if (out && !out.ok) ev.error = String(out.error || '').slice(0, 300);
  /* the log keeps what went wrong or took long, not every command */
  if (ev.status === 'error') say('✗ ' + ev.op + ' [' + ev.session + (ev.profile ? ' · ' + ev.profile : '') + '] ' + ev.what.slice(0, 120) + ' → ' + ev.error);
  else if (ev.ms > 20000) say('slow ' + ev.op + ' [' + ev.session + '] ' + ev.ms + ' ms');
  const r = out && out.result;
  if (r && typeof r === 'object' && !Array.isArray(r)) {
    if (r.url && /^(open|nav|reload|back|forward|info)$/.test(ev.op)) ev.url = String(r.url).slice(0, 300);
    if (r.title) ev.title = String(r.title).slice(0, 120);
    if (r.login) ev.what = r.login + ' · ' + (r.account || '');
    if (r.dialog) ev.note = r.dialog.type + ': ' + String(r.dialog.message || '').slice(0, 120);
  }
}

/* -------------------------------------------------------- timeline pictures */

/* After an action that can change the page, a small picture of the tab for
   the app's timeline (direct and managed modes; "thumbs": false in
   config.json turns it off). Taken after the answer has gone back, so it
   costs the agent nothing; kept in memory only, the last 150. */
const THUMB_OPS = new Set(['here', 'open', 'nav', 'reload', 'back', 'forward', 'click', 'press', 'fill', 'set', 'do', 'select',
  'check', 'upload', 'drop', 'drag', 'login', 'handoff', 'dialog', 'viewport']);
const thumbs = new Map();   // event n -> jpeg Buffer
const evRoute = new WeakMap();

function takeThumb(ev, cmd) {
  const r = evRoute.get(ev);
  if (!r || r.conn || !THUMB_OPS.has(ev.op) || config().thumbs === false) return;
  setTimeout(async () => {
    const x = await sendTo(r, { op: 'thumb', session: cmd.session }, 5000);
    if (!x.ok || !x.result || !x.result.jpeg) return;
    thumbs.set(ev.n, Buffer.from(x.result.jpeg, 'base64'));
    ev.thumb = true;
    if (!ev.url && x.result.url) ev.url = String(x.result.url).slice(0, 300);
    if (!ev.title && x.result.title) ev.title = String(x.result.title).slice(0, 120);
    for (const k of thumbs.keys()) { if (thumbs.size <= 150) break; thumbs.delete(k); }
  }, 150);
}

/* ------------------------------------------------------------------ pause */

/* The app's "Ferma" (button, menu bar, ⌃⌥⌘P): until the person resumes,
   every command that would touch a page is refused, and whatever is waiting
   for an approval is refused too. Only the app sets it. */
let paused = null;          // { since } while paused
const PAUSE_FREE = new Set(['profiles', 'sessions', 'end', 'ping', 'downloads', 'picked']);
const PAUSED_MSG = 'Beam is paused: the person pressed Stop in the Beam app. Stop here, do not retry, and ask them what to do';

function setPaused(on) {
  if (on && !paused) {
    paused = { since: Date.now() };
    for (const a of approvals.values()) a.resolve(false);
  } else if (!on) paused = null;
  return { paused: !!paused };
}

/* ---------------------------------------------------- per-profile permissions */

/* config.json "access": { "<Chrome dir> | managed:<name>": "allow" | "ask" | "block" }
   and "profileGuard": { same keys: true | false } (save/publish approvals for
   that profile, whatever the global switch says). Set from the app's Profiles. */
const allowedSessions = new Set();  // "<key>|<session>" the person let in

function policyKey(r) {
  if (r.direct) return r.direct;
  if (r.managed) return 'managed:' + r.managed;
  return null;
}

async function access(r, cmd, ev) {
  const key = policyKey(r);
  if (!key || cmd.op === 'end' || cmd.op === 'sessions') return null;
  const mode = ((config().access || {})[key]) || 'allow';
  const who = routeLabel(r);
  if (mode === 'block') {
    return { ok: false, error: 'the person blocked Beam from the profile "' + who + '" in the Beam app: use another profile, or ask them' };
  }
  if (mode !== 'ask') return null;
  const session = cmd.session || 'default';
  if (allowedSessions.has(key + '|' + session)) return null;
  if (Date.now() - appSeen > 10000) {
    return { ok: false, error: 'the profile "' + who + '" asks the person first, and the Beam app is not running: open it, or use another profile' };
  }
  const wait = Number(config().approvalTimeout || 180);
  const a = { id: ++apSeq, t: Date.now(), kind: 'access', session, profile: who, op: cmd.op,
    label: who, what: ev ? ev.what : '', url: cmd.url ? String(cmd.url).slice(0, 200) : undefined };
  if (ev) ev.status = 'waiting';
  const verdict = await new Promise((resolve) => {
    a.resolve = resolve;
    a.timer = setTimeout(() => resolve(null), wait * 1000);
    approvals.set(a.id, a);
  });
  approvals.delete(a.id);
  clearTimeout(a.timer);
  if (ev) ev.status = 'running';
  if (verdict === true) { allowedSessions.add(key + '|' + session); return null; }
  return { ok: false, error: verdict === false
    ? 'the person did not let Beam use the profile "' + who + '": do not retry, ask them which profile to use'
    : 'no answer within ' + wait + ' s to use the profile "' + who + '"' };
}

/* ------------------------------------------------------------- approvals */

/* With the guard on, a click whose target reads like a save, a publish, a
   delete or a payment waits until the person approves it in the Beam app.
   Best effort: the label comes from the last snap of that session, or from
   the target itself (text=Salva). A press of Enter is not held. */
const COMMIT_RE = /\b(salva\w*|save\w*|pubblica\w*|publish\w*|update|aggiorna\w*|invia\w*|submit\w*|send|elimina\w*|delete\w*|remove|rimuovi\w*|cestin\w*|trash|conferma\w*|confirm\w*|place order|ordina|paga\w*|pay|acquista|buy|checkout|richiedi indicizzazione|request indexing)\b/i;
const approvals = new Map();
let apSeq = 0;
let appSeen = 0;            // last time the Beam app asked for /state

const refCache = new Map(); // profile key | session -> Map(ref -> description)

function cacheKey(r, cmd) {
  return (r.conn ? r.conn.key : r.direct ? 'chrome:' + r.direct : 'managed:' + r.managed) + '|' + (cmd.session || 'default');
}

function cacheRefs(r, cmd, out) {
  if (!out || !out.ok || !out.result || typeof out.result !== 'object') return;
  const res = out.result;
  const key = cacheKey(r, cmd);
  const pre = cmd.frame != null && cmd.frame !== 'all' && cmd.frame !== true && Number(cmd.frame) ? Number(cmd.frame) + ':' : '';
  if (typeof res.outline === 'string' && (cmd.op === 'snap' || cmd.op === 'shot')) {
    const m = new Map();
    for (const line of res.outline.split('\n')) {
      const g = /^@((?:\d+:)?\d+) (.*)$/.exec(line);
      if (g) m.set(g[1].includes(':') ? g[1] : pre + g[1], g[2]);
    }
    refCache.set(key, m);
  } else if (cmd.op === 'fields' && Array.isArray(res.fields)) {
    const m = refCache.get(key) || new Map();
    for (const f of res.fields) {
      const id = String(f.ref || '').replace(/^@/, '');
      m.set(id.includes(':') ? id : pre + id, f.type + ' "' + (f.label || '') + '"');
    }
    refCache.set(key, m);
  }
}

async function targetLabel(r, cmd, target, frame) {
  const t = String(target || '');
  const ref = /^@(?:(\d+):)?(\d+)$/.exec(t);
  if (ref) {
    const f = ref[1] || (frame != null && Number(frame) ? String(Number(frame)) : '');
    const m = refCache.get(cacheKey(r, cmd));
    return (m && m.get(f ? f + ':' + ref[2] : ref[2])) || null;
  }
  const named = /^(text|label|title|name)=([\s\S]+)$/.exec(t);
  if (named) return named[2];
  const css = /^css=([\s\S]+)$/.exec(t);
  if (css) {
    const h = await sendTo(r, { op: 'html', sel: css[1], max: 400, session: cmd.session, frame }, 8000);
    return h.ok && h.result ? String(h.result.html || '').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').slice(0, 200) : null;
  }
  if (/^xy=/.test(t)) return null;
  return t;
}

async function guard(r, cmd, ev) {
  const cfg = config();
  const key = policyKey(r);
  const own = key && cfg.profileGuard && typeof cfg.profileGuard[key] === 'boolean' ? cfg.profileGuard[key] : null;
  if (!(own != null ? own : cfg.guard)) return null;
  const steps = cmd.op === 'do' ? (cmd.steps || []) : [cmd];
  let hit = null;
  /* a write through the site's API is a save like any other */
  if (cmd.op === 'fetch' && !/^(GET|HEAD)$/i.test(String(cmd.method || 'GET'))) {
    hit = String(cmd.method).toUpperCase() + ' ' + String(cmd.url || '').slice(0, 140);
  }
  for (const st of hit ? [] : steps) {
    if (st.op !== 'click') continue;
    const lab = await targetLabel(r, cmd, st.target, st.frame != null ? st.frame : cmd.frame);
    if (lab && COMMIT_RE.test(lab)) { hit = lab.slice(0, 160); break; }
  }
  if (!hit) return null;
  if (Date.now() - appSeen > 10000) {
    return { ok: false, error: 'this click looks like a save or a publish ("' + hit + '") and the approval guard is on, ' +
      'but the Beam app is not running: open it to approve, or turn the guard off' };
  }
  const wait = Number(cfg.approvalTimeout || 180);
  const a = { id: ++apSeq, t: Date.now(), session: cmd.session || 'default', profile: routeLabel(r),
    op: cmd.op, label: hit, what: ev ? ev.what : '' };
  if (ev) ev.status = 'waiting';
  const verdict = await new Promise((resolve) => {
    a.resolve = resolve;
    a.timer = setTimeout(() => resolve(null), wait * 1000);
    approvals.set(a.id, a);
  });
  approvals.delete(a.id);
  clearTimeout(a.timer);
  if (ev) ev.status = 'running';
  if (verdict === true) return null;
  return { ok: false, error: verdict === false
    ? 'the person refused this action in the Beam app ("' + hit + '"): do not retry it, ask them what to do'
    : 'not approved within ' + wait + ' s in the Beam app ("' + hit + '")' };
}

/* -------------------------------------------------------------- permit */

/* Claude Code in the app (claude -p) cannot show its own permission prompt:
   it asks through the beam_permit MCP tool, which lands here and waits for
   the person in the app, like a save approval. */
async function permit(cmd) {
  if (paused) return { allow: false, message: 'Beam is paused by the person: nothing runs until they resume' };
  if (Date.now() - appSeen > 10000) return { allow: false, message: 'the Beam app is not open, so the person cannot be asked' };
  const wait = Number(config().approvalTimeout || 180);
  const a = { id: ++apSeq, t: Date.now(), kind: 'tool', session: cmd.session || 'default', profile: undefined,
    op: 'permit', label: String(cmd.what || cmd.tool || '').slice(0, 600), what: String(cmd.tool || '') };
  const verdict = await new Promise((resolve) => {
    a.resolve = resolve;
    a.timer = setTimeout(() => resolve(null), wait * 1000);
    approvals.set(a.id, a);
  });
  approvals.delete(a.id);
  clearTimeout(a.timer);
  if (verdict === true) return { allow: true };
  return { allow: false, message: verdict === false
    ? 'the person refused this in the Beam app: do not retry it, find another way or ask them'
    : 'no answer within ' + wait + ' s in the Beam app' };
}

/* -------------------------------------------------------------- handoff */

/* `beam handoff "<reason>"`: the session's window comes forward with a bar
   in the page (Continua / Annulla), the Beam app shows the same card and a
   notification, and the command waits for the person: a captcha, a 2FA
   code, a login, a choice only they can make. The bar is put back after
   every navigation; the first answer, from the page or the app, wins. */
async function handoff(r, cmd, ev) {
  const reason = String(cmd.reason || 'serve un tuo intervento in questa pagina').slice(0, 240);
  /* the CLI's fetch gives up on an answer after 300 s */
  const wait = Math.min(Number(cmd.wait) || Number(config().handoffTimeout) || 280, 290);
  const base = { session: cmd.session, frame: cmd.frame };
  const f = await sendTo(r, Object.assign({ op: 'focus' }, base), 15000);
  if (!f.ok) return f;
  if (f.result && f.result.focused === false) {
    return { ok: false, error: 'this session runs headless: nobody can see it. ' + (f.result.note || '') };
  }
  const page = !r.conn;
  const a = { id: ++apSeq, t: Date.now(), kind: 'handoff', session: cmd.session || 'default', profile: routeLabel(r),
    op: 'handoff', label: reason, url: f.result && f.result.url, what: ev ? ev.what : '' };
  if (ev) ev.status = 'waiting';
  if (Date.now() - appSeen > 10000) {
    /* no app to show the card: a system notification still calls the person */
    execFile('/usr/bin/osascript', ['-e', 'display notification ' + JSON.stringify(reason + ' — poi premi Continua nella pagina') +
      ' with title "Beam ha bisogno di te" sound name "Glass"'], () => {});
  }
  let poll = null;
  const verdict = await new Promise((resolve) => {
    a.resolve = resolve;
    a.timer = setTimeout(() => resolve(null), wait * 1000);
    approvals.set(a.id, a);
    if (page) {
      const tick = async () => {
        if (!approvals.has(a.id)) return;
        const x = await sendTo(r, Object.assign({ op: 'banner', text: reason }, base), 8000);
        if (x.ok && x.result && x.result.clicked) return resolve(x.result.clicked === 'continue');
        poll = setTimeout(tick, 1000);
      };
      tick();
    }
  });
  approvals.delete(a.id);
  clearTimeout(a.timer);
  clearTimeout(poll);
  if (page) await sendTo(r, Object.assign({ op: 'banner', remove: true }, base), 8000);
  if (ev) ev.status = 'running';
  const now = await sendTo(r, Object.assign({ op: 'info' }, base), 8000);
  const where = now.ok && now.result ? { url: now.result.url, title: now.result.title } : {};
  if (verdict === true) return { ok: true, result: Object.assign({ handoff: 'continued', reason }, where) };
  return { ok: false, error: verdict === false
    ? 'the person pressed Annulla ("' + reason + '"): stop here and ask them how to go on'
    : 'no answer within ' + wait + ' s ("' + reason + '"): run `beam handoff` again, or ask the person in the chat' };
}

/* ---------------------------------------------------------------- login */

/* Credentials live in the macOS Keychain, as generic passwords whose service
   is "beam:<host>" (the Beam app adds them). Only the host of the page that
   is open can be asked for: a page cannot make Beam type another site's
   password. The password goes from the Keychain to the page and nowhere else. */
function security(args) {
  return new Promise((resolve) => {
    execFile('/usr/bin/security', args, { timeout: 10000 }, (err, stdout) => resolve(err ? null : String(stdout)));
  });
}

async function keychain(host, account) {
  const parts = host.split('.');
  const hosts = [];
  for (let i = 0; i <= parts.length - 2; i++) hosts.push(parts.slice(i).join('.'));
  for (const h of hosts) {
    const svc = 'beam:' + h;
    const attrs = await security(['find-generic-password', '-s', svc].concat(account ? ['-a', account] : []));
    if (attrs == null) continue;
    const m = /"acct"<blob>="([^"]*)"/.exec(attrs);
    const acct = m ? m[1] : account;
    const pw = await security(['find-generic-password', '-s', svc, '-a', acct, '-w']);
    if (pw != null) return { host: h, account: acct, password: pw.replace(/\n$/, '') };
  }
  return null;
}

async function login(r, cmd, ms) {
  const base = { session: cmd.session, frame: cmd.frame };
  const info = await sendTo(r, Object.assign({ op: 'info' }, base), ms);
  if (!info.ok) return info;
  let host;
  try { host = new URL(info.result.url).hostname; } catch (e) { return { ok: false, error: 'no page open to log into' }; }
  const cred = await keychain(host, cmd.account);
  if (!cred) {
    return { ok: false, error: 'no credentials for ' + host + (cmd.account ? ' (' + cmd.account + ')' : '') +
      ' in the Keychain: add them in the Beam app (Credenziali). Do not ask the person to type the password in the chat.' };
  }
  const f = await sendTo(r, Object.assign({ op: 'fields' }, base), ms);
  if (!f.ok) return f;
  const vis = (f.result.fields || []).filter((x) => !x.hidden);
  const pwi = vis.findIndex((x) => x.secret || x.type === 'input:password');
  const pw = pwi >= 0 ? vis[pwi] : null;
  const texts = vis.map((x, i) => [x, i]).filter(([x, i]) => /^input:(text|email|tel)$/.test(x.type) && (pwi < 0 || i < pwi));
  const userRe = /user|email|e-mail|mail|login|utente|account|identifier|username/i;
  const named = texts.find(([x]) => userRe.test([x.name, x.label, x.id].join(' ')));
  const user = named ? named[0] : pw && texts.length ? texts[texts.length - 1][0] : null;
  if (!pw && !user) return { ok: false, error: 'no login form on ' + host + ': open the sign-in page first' };
  const map = {};
  if (user) map['css=' + user.selector] = cred.account;
  if (pw) map['css=' + pw.selector] = cred.password;
  const set = await sendTo(r, Object.assign({ op: 'set', map }, base), ms);
  if (!set.ok) return { ok: false, error: 'could not fill the login form' };
  if (set.result && set.result.errors && set.result.errors.length) {
    return { ok: false, error: 'could not fill the login form: ' + set.result.errors.length + ' field(s) refused' };
  }
  let submitted = false;
  if (cmd.submit) {
    const p = await sendTo(r, Object.assign({ op: 'press', key: 'Enter', target: 'css=' + (pw || user).selector }, base), ms);
    submitted = !!p.ok;
  }
  return { ok: true, result: {
    login: cred.host, account: cred.account,
    filled: [user ? 'username' : null, pw ? 'password' : null].filter(Boolean), submitted,
    next: pw ? undefined : 'only the username step is on this page: go on to the password step, then `beam login` again'
  } };
}

/* ----------------------------------------------------------------- token */

/* One token per machine, generated on first run, readable only by the user.
   The CLI reads the same file: no configuration, no secret in the process list. */
function loadToken() {
  const dir = process.env.BEAM_HOME || path.join(os.homedir(), '.beam');
  const file = path.join(dir, 'token');
  try {
    const t = fs.readFileSync(file, 'utf8').trim();
    if (t) return t;
  } catch (e) { /* first run */ }
  const t = crypto.randomBytes(24).toString('hex');
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(file, t + '\n', { mode: 0o600 });
  return t;
}

const TOKEN = loadToken();

function authorized(req) {
  /* A browser labels every page-initiated request: an Origin on anything that
     can carry one, and Sec-Fetch-Site on all of them. Neither can be forged by
     a script, and the CLI sends neither — so a document-initiated request is
     refused before the token is even compared. (Sec-Fetch-Mode is not checked:
     Node's own fetch() sends `cors`.) */
  if (req.headers.origin) return false;
  const site = req.headers['sec-fetch-site'];
  if (site && site !== 'none') return false;
  const got = String(req.headers['x-beam-token'] || '');
  if (got.length !== TOKEN.length) return false;
  return crypto.timingSafeEqual(Buffer.from(got), Buffer.from(TOKEN));
}

/* ------------------------------------------------------------- websocket */

function wsSend(socket, data, opcode = 1) {
  const payload = Buffer.from(data);
  const len = payload.length;
  let head;
  if (len < 126) {
    head = Buffer.alloc(2);
    head[1] = len;
  } else if (len < 65536) {
    head = Buffer.alloc(4);
    head[1] = 126;
    head.writeUInt16BE(len, 2);
  } else {
    head = Buffer.alloc(10);
    head[1] = 127;
    head.writeBigUInt64BE(BigInt(len), 2);
  }
  head[0] = 0x80 | opcode;
  socket.write(Buffer.concat([head, payload]));
}

function attachWs(socket) {
  let buf = Buffer.alloc(0);
  let frag = [];
  let identified = false;
  const helloTimer = setTimeout(() => {
    if (!identified) socket.destroy();
  }, 3000);

  function onMessage(text) {
    let msg;
    try { msg = JSON.parse(text); } catch { return; }
    if (!identified) {
      if (msg.type !== 'hello') return;
      identified = true;
      clearTimeout(helloTimer);
      adopt(socket, msg.info || {});
      return;
    }
    const conn = connOf(socket);
    if (msg.type === 'hello') {
      /* the person renamed the profile in the panel; the key stays */
      if (conn) { Object.assign(conn.info, msg.info || {}); conn.alive = true; }
      return;
    }
    if (msg.id && pending.has(msg.id) && conn && pending.get(msg.id).conn === conn) {
      const p = pending.get(msg.id);
      pending.delete(msg.id);
      clearTimeout(p.timer);
      p.resolve(msg);
    }
  }

  socket.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    for (;;) {
      if (buf.length < 2) return;
      const fin = (buf[0] & 0x80) !== 0;
      const opcode = buf[0] & 0x0f;
      const masked = (buf[1] & 0x80) !== 0;
      let len = buf[1] & 0x7f;
      let off = 2;
      if (len === 126) {
        if (buf.length < 4) return;
        len = buf.readUInt16BE(2); off = 4;
      } else if (len === 127) {
        if (buf.length < 10) return;
        len = Number(buf.readBigUInt64BE(2)); off = 10;
      }
      let mask = null;
      if (masked) {
        if (buf.length < off + 4) return;
        mask = buf.slice(off, off + 4); off += 4;
      }
      if (buf.length < off + len) return;
      let payload = buf.slice(off, off + len);
      if (mask) {
        payload = Buffer.from(payload);
        for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
      }
      buf = buf.slice(off + len);

      if (opcode === 8) { socket.end(); return; }
      if (opcode === 9) { wsSend(socket, payload, 10); continue; }
      if (opcode === 10) { const c = connOf(socket); if (c) c.alive = true; continue; }
      if (opcode === 0) {
        frag.push(payload);
        if (fin) { onMessage(Buffer.concat(frag).toString('utf8')); frag = []; }
        continue;
      }
      if (!fin) { frag = [payload]; continue; }
      onMessage(payload.toString('utf8'));
    }
  });

  socket.on('error', () => {});
  socket.on('close', () => {
    clearTimeout(helloTimer);
    const c = connOf(socket);
    if (c) drop(c, 'the extension closed the connection');
  });
}

function connOf(socket) {
  for (const c of conns.values()) if (c.sock === socket) return c;
  return null;
}

/* Extensions older than profiles send no profileId: their runtime id stands in. */
const keyOf = (info) => String(info.profileId || info.id || '');
const nameOf = (c) => String(c.info.profile || '').trim();
const label = (c) => nameOf(c) || (c.key ? '#' + c.key : 'chrome');

/* Same key is a service-worker restart: the new socket takes the slot, keeps
   its place in the order, and whatever was waiting on the old one fails now
   instead of timing out (the extension answers on the socket a command came
   in on). Put the new socket in before ending the old: a sync 'close' would
   otherwise drop it. */
function adopt(socket, info) {
  const key = keyOf(info);
  const old = conns.get(key);
  const conn = { key, sock: socket, info: Object.assign({}, info), alive: true, since: old ? old.since : Date.now() };
  conns.set(key, conn);
  if (old && old.sock !== socket) {
    failPending(old, 'the extension reconnected while the command was running');
    try { old.sock.end(); } catch (e) {}
  }
}

function failPending(conn, why) {
  for (const [id, p] of pending) {
    if (p.conn !== conn) continue;
    clearTimeout(p.timer);
    pending.delete(id);
    p.resolve({ ok: false, error: why });
  }
}

/* A half-open socket — the browser was force-quit, the machine slept, the
   service worker died without a FIN — used to sit here forever, and every
   command would wait out its full timeout. Now it is dropped and whatever was
   in flight fails immediately, with an error that says what to do. */
function drop(conn, why) {
  try { conn.sock.destroy(); } catch (e) {}
  if (conns.get(conn.key) === conn) conns.delete(conn.key);
  failPending(conn, why + ': open the Beam panel in Chrome and press Reconnect');
}

function live() {
  for (const c of [...conns.values()]) {
    if (c.sock.destroyed || !c.sock.writable) drop(c, 'the connection to the extension died');
  }
  return [...conns.values()].sort((a, b) => a.since - b.since);
}

const NOT_CONNECTED = 'extension not connected: open Chrome and check that Beam is enabled in chrome://extensions';

/* A name the person gave in the panel (any case), or the id `beam profiles` prints. */
function find(want) {
  const all = live();
  const w = String(want).trim().replace(/^#/, '');
  const lw = w.toLowerCase();
  const byKey = all.filter((c) => c.key === w);
  if (byKey.length) return { conn: byKey[0] };
  const byName = all.filter((c) => nameOf(c).toLowerCase() === lw);
  if (byName.length === 1) return { conn: byName[0] };
  if (byName.length > 1) {
    return { error: byName.length + ' connected profiles are named "' + w + '": rename one in the Beam panel, ' +
      'or pass its id (' + byName.map((c) => '#' + c.key).join(', ') + ')' };
  }
  return { error: 'no connected Chrome profile is named "' + w + '"' +
    (all.length ? ' (connected: ' + all.map(label).join(', ') + ')' : '') +
    '. Open Chrome on that profile, enable Beam there, and give the profile that name in the Beam panel' };
}

/* explicit profile, else the session's, else the first one connected.
   A profile that is not connected yet may be a managed one (driven over
   DevTools), or one of the person's own Chrome profiles: then Chrome is
   opened on it and the command waits for its copy of Beam to connect. */
async function route(cmd) {
  const session = cmd.session != null && cmd.session !== '' ? String(cmd.session) : 'default';
  /* `open` with no --profile: config.json's "sites" picks it from the url,
     and its pick is kept as the session's profile like a --profile would be */
  if ((cmd.profile == null || cmd.profile === '') && cmd.op === 'open' && cmd.url && !cmd.incognito) {
    const cfg = config();
    const p = siteProfile(cmd.url, cfg);
    if (p) { cmd.profile = p; cmd.siteRule = true; }
    /* a session a site rule moved elsewhere comes back to the default
       profile for a site with no rule */
    else if (bySite.has(session) && cfg.defaultProfile) cmd.profile = String(cfg.defaultProfile);
  }
  if (cmd.op === 'open' && cmd.profile != null && cmd.profile !== '') {
    if (cmd.siteRule) bySite.add(session); else bySite.delete(session);
  }
  if (cmd.op === 'end') bySite.delete(session);
  if (cmd.profile != null && cmd.profile !== '' && cmd.profile !== true) {
    const want = String(cmd.profile);
    if (useDirect() && !managed.has(want)) {
      const cp = resolveProfile(want, config());
      if (cp) { bound.set(session, 'chrome:' + cp.dir); return { direct: cp.dir }; }
    }
    const r = find(want);
    if (r.conn) { bound.set(session, r.conn.key); return r; }
    if (managed.has(want)) {
      const name = want.replace(/^managed:/, '');
      bound.set(session, 'managed:' + name);
      return { managed: name };
    }
    const cfg = config();
    const cp = cfg.autoLaunch === false ? null : resolveProfile(want, cfg);
    if (!cp) return r;
    const before = new Set(live().map((c) => c.key));
    try { openProfile(cp.dir); } catch (e) { return { error: String(e.message || e) }; }
    for (let i = 0; i < 80; i++) {
      await new Promise((res) => setTimeout(res, 250));
      const again = find(want);
      if (again.conn) { bound.set(session, again.conn.key); return again; }
      const fresh = live().filter((c) => !before.has(c.key));
      /* the Beam panel of that profile has another name, or none: the copy
         that connected right after the launch is the one */
      if (fresh.length === 1) { bound.set(session, fresh[0].key); return { conn: fresh[0] }; }
    }
    return { error: 'Chrome opened the profile "' + cp.name + '" (' + cp.dir + '), but Beam did not connect from it: ' +
      'enable the extension in that profile, then retry' };
  }
  const all = live();
  if (bound.has(session) && cmd.op !== 'sessions') {
    const key = bound.get(session);
    if (key.startsWith('chrome:')) return { direct: key.slice(7) };
    if (key.startsWith('managed:')) {
      const name = key.slice(8);
      if (managed.has(name)) return { managed: name };
      return { error: 'session ' + session + ' was in the managed profile ' + name + ', which no longer exists: `beam end`' };
    }
    const c = conns.get(key);
    if (c && all.includes(c)) return { conn: c };
    return { error: 'session ' + session + ' was opened in the Chrome profile ' + key +
      ', which is no longer connected: reopen that profile, or `beam end` the session' };
  }
  if (useDirect()) {
    const cfg = config();
    const cp = cfg.defaultProfile ? resolveProfile(cfg.defaultProfile, cfg) : null;
    return { direct: cp ? cp.dir : lastUsedProfile() };
  }
  if (!all.length) return { error: NOT_CONNECTED };
  return { conn: all[0] };
}

function routeLabel(r) {
  if (r.conn) return label(r.conn);
  if (r.direct) return profileName(r.direct);
  return r.managed;
}

function send(conn, cmd, timeoutMs) {
  return new Promise((resolve) => {
    if (conn.sock.destroyed || !conn.sock.writable) drop(conn, 'the connection to the extension died');
    if (conns.get(conn.key) !== conn) return resolve({ ok: false, error: NOT_CONNECTED });
    const id = ++seq;
    const timer = setTimeout(() => {
      pending.delete(id);
      resolve({ ok: false, error: 'the extension is connected but did not answer within ' + timeoutMs +
        'ms. If it keeps happening, check that only one copy of Beam is loaded in chrome://extensions' });
    }, timeoutMs);
    pending.set(id, { resolve, timer, conn });
    const out = Object.assign({}, cmd, { id });
    delete out.profile;
    try { wsSend(conn.sock, JSON.stringify(out)); }
    catch (e) {
      clearTimeout(timer); pending.delete(id);
      resolve({ ok: false, error: String(e) });
    }
  });
}

/* the extension of a profile, or a managed browser: same command, same answer */
async function sendTo(r, cmd, timeoutMs) {
  if (r.conn) return send(r.conn, cmd, timeoutMs);
  try {
    if (r.direct) return { ok: true, result: await direct.dispatch(r.direct, cmd) };
    return { ok: true, result: await managed.dispatch(r.managed, cmd) };
  }
  catch (e) { return { ok: false, error: String(e && e.message || e) }; }
}

function profiles() {
  const all = live();
  return all.map((c, i) => ({
    profile: nameOf(c), id: c.key, label: label(c), default: i === 0,
    extension: c.info.id || '', version: c.info.version || '', since: c.since,
    sessions: [...bound].filter(([, k]) => k === c.key).map(([s]) => s)
  }));
}

/* connected profiles, then managed ones, then the person's Chrome profiles
   no copy of Beam has connected from (`--profile <name>` opens them) */
function allProfiles() {
  const rows = profiles();
  const cfg = config();
  for (const cp of chromeProfiles()) {
    const mine = rows.find((p) => !p.managed && !p.chrome && resolveProfile(p.profile, cfg) &&
      resolveProfile(p.profile, cfg).dir === cp.dir);
    if (mine) { Object.assign(mine, { chrome: cp.dir, user: cp.user, picture: cp.picture, color: cp.color }); continue; }
    rows.push({ profile: cp.name, id: cp.dir, chrome: cp.dir, connected: false, sessions: [],
      user: cp.user, picture: cp.picture, color: cp.color });
  }
  /* the names config.json gives each profile, which one is the default,
     and the sites that go to it */
  const map = cfg.profileMap || {};
  const dirOf = (name) => { const cp = resolveProfile(name, cfg); return cp ? cp.dir : null; };
  const defDir = useDirect() ? (cfg.defaultProfile ? dirOf(cfg.defaultProfile) : lastUsedProfile()) : null;
  for (const row of rows) {
    if (!row.chrome) continue;
    row.aliases = Object.keys(map).filter((k) => map[k] === row.chrome && k.toLowerCase() !== String(row.profile).toLowerCase());
    row.sites = Object.keys(cfg.sites || {}).filter((h) => dirOf(cfg.sites[h]) === row.chrome);
    if (defDir) row.isDefault = row.chrome === defDir;
  }
  if (useDirect()) {
    const st = direct.status();
    for (const row of rows) {
      if (!row.chrome) continue;
      row.direct = true;
      row.open = st.profiles.includes(row.chrome);
      row.sessions = (row.sessions || []).concat(st.sessions.filter((x) => x.profile === row.chrome).map((x) => x.session));
    }
  }
  for (const m of managed.list()) rows.push(m);
  /* what the person allowed in the app */
  const acc = cfg.access || {}, pg = cfg.profileGuard || {};
  for (const row of rows) {
    const key = row.managed ? 'managed:' + row.profile : row.chrome;
    if (!key) continue;
    if (acc[key] && acc[key] !== 'allow') row.access = acc[key];
    if (typeof pg[key] === 'boolean') row.guard = pg[key];
    if (row.managed) row.sites = Object.keys(cfg.sites || {}).filter((h) => String(cfg.sites[h]) === row.profile);
    /* what the person wrote about the profile: when to use it */
    const about = (cfg.profileNotes || {})[key];
    if (about && String(about).trim()) row.about = String(about).trim();
  }
  return rows;
}

/* `beam sessions` with no profile named lists every profile's */
async function sessionsEverywhere(cmd, timeoutMs) {
  const all = live();
  const out = [];
  const errors = [];
  for (const c of all) {
    const r = await send(c, cmd, timeoutMs);
    if (r.ok && Array.isArray(r.result)) for (const s of r.result) out.push(Object.assign({ profile: label(c) }, s));
    else if (!r.ok) errors.push(label(c) + ': ' + r.error);
  }
  if (direct.status().connected) {
    try {
      for (const s of await direct.dispatch(null, Object.assign({}, cmd, { op: 'sessions' }))) {
        out.push(s);
      }
    } catch (e) { errors.push('chrome: ' + e.message); }
  }
  for (const name of managed.live.keys()) {
    try {
      for (const s of await managed.dispatch(name, cmd)) out.push(Object.assign({ profile: name, managed: true }, s));
    } catch (e) { errors.push(name + ': ' + e.message); }
  }
  if (!out.length && errors.length) return { ok: false, error: errors.join('; ') };
  if (!out.length && !all.length && !managed.live.size && !direct.status().connected) return { ok: false, error: NOT_CONNECTED };
  return { ok: true, result: out };
}

/* commands the hub answers by itself */
async function hubOp(cmd) {
  try {
    if (cmd.op === 'profiles') return { ok: true, result: allProfiles() };
    if (cmd.op === 'chrome') {
      if (!cmd.name) return { ok: true, result: chromeProfiles() };
      const cp = resolveProfile(cmd.name, config());
      if (!cp) return { ok: false, error: 'no Chrome profile named ' + cmd.name + ' (`beam chrome` lists them)' };
      openProfile(cp.dir, cmd.url);
      return { ok: true, result: { opened: cp.name, dir: cp.dir } };
    }
    if (cmd.op === 'permit') return { ok: true, result: await permit(cmd) };
    if (cmd.op === 'picked') {
      if (cmd.clear) await direct.clearPicks();
      return { ok: true, result: { picks: direct.picksList(), workMode: workMode(), picker: direct.status().picker,
        pickerOff: !direct.pickerOn() } };
    }
    if (cmd.op === 'direct') {
      const a = cmd.action || 'status';
      if (a === 'connect') await direct.browser(true);
      if (a === 'disconnect') direct.disconnect();
      return { ok: true, result: Object.assign(direct.status(), { enabled: config().direct !== false }) };
    }
    if (cmd.op === 'managed') {
      const a = cmd.action || 'list';
      if (a === 'list') return { ok: true, result: managed.list() };
      if (!cmd.name) return { ok: false, error: 'beam managed ' + a + ' <name>' };
      if (a === 'new') return { ok: true, result: managed.create(cmd.name, cmd.note) };
      if (a === 'login') return { ok: true, result: await managed.login(cmd.name, cmd.url) };
      if (a === 'stop') { managed.need(cmd.name); return { ok: true, result: await managed.stop(cmd.name) }; }
      if (a === 'show' || a === 'hide') {
        managed.need(cmd.name);
        managed.saveSettings(cmd.name, { visible: a === 'show' });
        await managed.stopBrowser(cmd.name);
        return { ok: true, result: { profile: cmd.name, visible: a === 'show', note: 'applies from the next command' } };
      }
      if (a === 'rm') {
        if (!cmd.force) return { ok: false, error: 'this deletes the profile and its logins: repeat with --force' };
        for (const [s, k] of bound) if (k === 'managed:' + cmd.name) bound.delete(s);
        return { ok: true, result: await managed.remove(cmd.name) };
      }
      return { ok: false, error: 'beam managed list | new | login | stop | show | hide | rm' };
    }
  } catch (e) { return { ok: false, error: String(e && e.message || e) }; }
  return null;
}

async function dispatch(cmd) {
  const quiet = !!cmd.quiet;
  delete cmd.quiet;
  const ev = quiet ? null : logStart(cmd);
  const session = cmd.session;
  const out = await dispatchInner(cmd, ev);
  if (ev) {
    logEnd(ev, out);
    if (out && out.ok) takeThumb(ev, { session });
  }
  return out;
}

async function dispatchInner(cmd, ev) {
  const timeoutMs = cmd.timeout || 30000;
  if (paused && !PAUSE_FREE.has(cmd.op) && !(cmd.op === 'managed' && (cmd.action || 'list') === 'list') &&
      !(cmd.op === 'chrome' && !cmd.name) && !(cmd.op === 'direct' && (cmd.action || 'status') === 'status')) {
    return { ok: false, error: PAUSED_MSG };
  }
  const own = await hubOp(cmd);
  if (own) return own;
  const explicit = cmd.profile != null && cmd.profile !== '' && cmd.profile !== true;
  const sources = live().length + managed.live.size + (direct.status().connected ? 1 : 0);
  if (cmd.op === 'sessions' && !explicit && sources > 1) return sessionsEverywhere(cmd, timeoutMs);
  if (cmd.op === 'here') return here(cmd, ev);
  const r = await route(cmd);
  if (!r.conn && !r.managed && !r.direct) return { ok: false, error: r.error };
  if (ev) { ev.profile = routeLabel(r); evRoute.set(ev, r); }
  const denied = await access(r, cmd, ev);
  if (denied) return denied;
  if (paused) return { ok: false, error: PAUSED_MSG };
  if (cmd.op === 'login') return login(r, cmd, timeoutMs);
  if (cmd.op === 'handoff') return handoff(r, cmd, ev);
  /* what only the DevTools modes can do */
  if (r.conn && (['console', 'cookies', 'banner', 'state'].includes(cmd.op) || (cmd.op === 'network' && cmd.body != null))) {
    return { ok: false, error: '`beam ' + cmd.op + (cmd.body != null ? ' --body' : '') + '` needs direct mode (remote debugging on in ' +
      'chrome://inspect/#remote-debugging) or a managed profile; this session runs through the extension' };
  }
  const held = await guard(r, cmd, ev);
  if (held) return held;
  if (paused) return { ok: false, error: PAUSED_MSG };
  const out = await sendTo(r, cmd, timeoutMs);
  cacheRefs(r, cmd, out);
  if (cmd.op === 'end') {
    const sn = cmd.session != null && cmd.session !== '' ? String(cmd.session) : 'default';
    bound.delete(sn);
    for (const k of allowedSessions) if (k.endsWith('|' + sn)) allowedSessions.delete(k);
  }
  return out;
}

/* `beam here`: the session moves into the tab the person is on, in its
   profile, with the elements they ⌥clicked there */
async function here(cmd, ev) {
  if (!useDirect()) {
    return { ok: false, error: '`beam here` needs direct mode: remote debugging on in chrome://inspect/#remote-debugging' };
  }
  const session = cmd.session != null && cmd.session !== '' ? String(cmd.session) : 'default';
  let tab;
  try { tab = await direct.activeTab(); } catch (e) { return { ok: false, error: String(e.message || e) }; }
  const r = { direct: tab.dir };
  if (ev) { ev.profile = routeLabel(r); evRoute.set(ev, r); }
  const denied = await access(r, cmd, ev);
  if (denied) return denied;
  if (paused) return { ok: false, error: PAUSED_MSG };
  try {
    const res = await direct.here(session, tab);
    bound.set(session, 'chrome:' + tab.dir);
    bySite.delete(session);
    res.workMode = workMode();
    return { ok: true, result: res };
  } catch (e) { return { ok: false, error: String(e.message || e) }; }
}

/* ------------------------------------------------------------------ http */

function json(res, code, obj) {
  const b = Buffer.from(JSON.stringify(obj));
  res.writeHead(code, { 'content-type': 'application/json', 'content-length': b.length });
  res.end(b);
}

const server = http.createServer((req, res) => {
  /* the page direct mode opens in a profile to learn which context it is:
     no data, nothing to authorize */
  if (req.method === 'GET' && /^\/beam-mark\/[0-9a-f]{16}$/.test(req.url)) {
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
    return res.end('<!doctype html><title>Beam</title><p style="font:14px -apple-system,sans-serif;color:#888">Beam…</p>');
  }
  if (!authorized(req)) return json(res, 401, { ok: false, error: 'unauthorized' });

  if (req.url === '/health') {
    const all = live();
    return json(res, 200, { ok: true, version: VERSION, build: BUILD, connected: all.length > 0, browser: all.length ? all[0].info : null,
      profiles: profiles(), pid: process.pid, port: PORT });
  }
  /* the Beam app's dashboard: one poll gets everything */
  if (req.url === '/state' || req.url.startsWith('/state?')) {
    if (req.headers['x-beam-app']) appSeen = Date.now();
    const all = live();
    return json(res, 200, {
      ok: true, version: VERSION, build: BUILD, started: STARTED, pid: process.pid, port: PORT, connected: all.length > 0,
      profiles: allProfiles(),
      approvals: [...approvals.values()].map((a) => ({ id: a.id, t: a.t, session: a.session, profile: a.profile, op: a.op, label: a.label, what: a.what,
        kind: a.kind, url: a.url })),
      events: events.slice(-300),
      direct: Object.assign(direct.status(), { enabled: config().direct !== false }),
      paused: paused ? paused.since : null,
      picks: direct.picksList().map((p) => ({ n: p.n, what: p.what, url: p.url, title: p.title, text: (p.text || '').slice(0, 80), ago: p.ago })),
      config: config()
    });
  }
  const tm = req.method === 'GET' && /^\/thumb\/(\d+)$/.exec(req.url);
  if (tm) {
    const img = thumbs.get(Number(tm[1]));
    if (!img) return json(res, 404, { ok: false, error: 'no picture' });
    res.writeHead(200, { 'content-type': 'image/jpeg', 'content-length': img.length, 'cache-control': 'no-store' });
    return res.end(img);
  }
  const route = req.url === '/approve' ? 'approve' : req.url === '/cmd' ? 'cmd' : req.url === '/pause' ? 'pause' : null;
  if (req.method !== 'POST' || !route) return json(res, 404, { ok: false, error: 'not found' });

  let body = '';
  req.on('data', (c) => { body += c; if (body.length > 20e6) req.destroy(); });
  req.on('end', async () => {
    let cmd;
    try { cmd = JSON.parse(body); } catch (e) { return json(res, 400, { ok: false, error: 'invalid json' }); }
    if (route === 'pause') {
      /* only the app: the CLI never sends this header */
      if (!req.headers['x-beam-app']) return json(res, 403, { ok: false, error: 'only the Beam app can pause or resume Beam' });
      return json(res, 200, Object.assign({ ok: true }, setPaused(cmd.on !== false)));
    }
    if (route === 'approve') {
      const a = approvals.get(Number(cmd.id));
      if (!a) return json(res, 404, { ok: false, error: 'no such approval (it may have timed out)' });
      a.resolve(cmd.allow === true);
      return json(res, 200, { ok: true });
    }
    json(res, 200, await dispatch(cmd));
  });
});

/* Only the extension may take this socket. Chrome sends the extension's own
   origin on the handshake; a page would send its site's origin, or none. */
server.on('upgrade', (req, socket) => {
  const key = req.headers['sec-websocket-key'];
  const origin = String(req.headers.origin || '');
  const wanted = EXT_ID ? 'chrome-extension://' + EXT_ID : 'chrome-extension://';
  if (!key || origin.indexOf(wanted) !== 0) return socket.destroy();
  const accept = crypto.createHash('sha1').update(key + GUID).digest('base64');
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\n' +
    'Upgrade: websocket\r\nConnection: Upgrade\r\n' +
    'Sec-WebSocket-Accept: ' + accept + '\r\n\r\n'
  );
  socket.setNoDelay(true);
  attachWs(socket);
});

/* Keepalive, two jobs: every message resets the MV3 service worker idle timer,
   and a ping that goes unanswered twice in a row means the socket is dead. */
const PING_MS = Number(process.env.BEAM_PING_MS || 15000);
setInterval(() => {
  for (const c of [...conns.values()]) {
    if (!c.alive) { drop(c, 'the extension stopped answering'); continue; }
    c.alive = false;
    try { wsSend(c.sock, '', 9); } catch (e) { drop(c, 'the connection to the extension died'); }
  }
}, PING_MS);

server.listen(PORT, '127.0.0.1', () => {
  process.stdout.write('beam server on 127.0.0.1:' + PORT + '\n');
  say('hub ' + VERSION + ' (build ' + BUILD + ') started, pid ' + process.pid + ', node ' + process.version + ', ' + __dirname);
  autoConnect();
});
server.on('error', (e) => {
  process.stderr.write('beam server: ' + e.message + '\n');
  say('cannot listen on ' + PORT + ': ' + e.message);
  /* another hub has the port: not a crash, launchd must not keep retrying */
  process.exit(e.code === 'EADDRINUSE' ? 0 : 1);
});

/* stopped on purpose (beam server --stop, the app, launchd): a clean exit,
   which launchd does not restart. A crash is logged and exits 1: launchd
   starts a new hub, and the relay keeps Chrome meanwhile. */
for (const sig of ['SIGTERM', 'SIGINT']) {
  process.on(sig, () => { say('hub stopped (' + sig + ')'); process.exit(0); });
}
process.on('uncaughtException', (e) => {
  say('crash: ' + (e && e.stack || e));
  process.exit(1);
});
process.on('unhandledRejection', (e) => {
  /* a promise nobody waited for: logged, the hub goes on */
  say('unhandled rejection: ' + (e && e.stack || e));
});
