/* Beam — what runs in the page for the CDP modes (direct and managed), and
 * the Node side that reads it:
 *
 * - pageState / diffState: the page before and after an action, so click,
 *   set, do… answer with what changed (url, messages, fields, errors,
 *   dialogs, a login or captcha in the way) and no second read is needed.
 * - banner: the "Continua / Annulla" bar of `beam handoff`.
 * - storage: localStorage / sessionStorage keys of the page.
 * - cookie and consent helpers for `beam cookies`.
 *
 * Every page script is a self-contained expression, evaluated in Beam's
 * isolated world: the page's own scripts cannot see or change it. */
'use strict';

/* ------------------------------------------------------------ page state */

const STATE_JS = `(() => {
  const clean = (t, n) => String(t == null ? '' : t).replace(/\\s+/g, ' ').trim().slice(0, n || 200);
  const vis = (el) => {
    if (!el || !el.getBoundingClientRect) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 1 && r.height < 1) return false;
    const cs = getComputedStyle(el);
    return cs.visibility !== 'hidden' && cs.display !== 'none' && Number(cs.opacity) > 0.05;
  };
  const MSG = '[role=alert],[role=status],[aria-live=assertive],[aria-live=polite],.notice,.error,.errors,.alert,' +
    '.message,.messages,.toast,.snackbar,.notification,.updated,.success,.warning,.invalid-feedback,.form-error,' +
    '.field-error,.error-message,.help-block.error,.wpcf7-response-output,.wpcf7-not-valid-tip,.woocommerce-error,' +
    '.woocommerce-message,.woocommerce-info,.components-notice,.components-snackbar,.fl-builder-alert-lightbox,' +
    '.flash,.callout,.banner-error,[data-testid*="error" i],[class*="toast" i]';
  const msgs = [];
  const seen = new Set();
  for (const el of document.querySelectorAll(MSG)) {
    if (msgs.length >= 30) break;
    if (!vis(el)) continue;
    const t = clean(el.innerText, 240);
    if (!t || t.length < 2 || seen.has(t)) continue;
    /* the outer box of a message already listed adds nothing */
    if ([...seen].some((x) => t.includes(x) && t.length - x.length < 40)) continue;
    seen.add(t); msgs.push(t);
  }
  const labelOf = (el) => {
    if (el.labels && el.labels[0]) return clean(el.labels[0].innerText, 60);
    return clean(el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.name || el.id, 60);
  };
  const fields = {};
  const invalid = [];
  let n = 0;
  for (const el of document.querySelectorAll('input,select,textarea,[contenteditable=true]')) {
    if (n++ > 400) break;
    const type = (el.type || '').toLowerCase();
    if (/^(submit|button|reset|image|file)$/.test(type)) continue;
    const key = clean(el.name || el.id || labelOf(el), 80);
    if (!key) continue;
    let v;
    if (type === 'password') v = el.value ? '<' + el.value.length + ' chars>' : '';
    else if (type === 'checkbox' || type === 'radio') { if (type === 'radio' && !el.checked) continue; v = type === 'radio' ? el.value : el.checked; }
    else if (el.isContentEditable) v = clean(el.innerText, 120);
    else if (el.tagName === 'SELECT') v = clean(el.selectedOptions && el.selectedOptions[0] ? el.selectedOptions[0].text : el.value, 120);
    else v = clean(el.value, 120);
    fields[key] = v;
    if (vis(el) && (el.getAttribute('aria-invalid') === 'true' || (() => { try { return el.matches(':user-invalid'); } catch (e) { return false; } })())) invalid.push(labelOf(el) || key);
  }
  const dialogs = [];
  for (const el of document.querySelectorAll('[role=dialog],[role=alertdialog],[aria-modal=true],dialog[open],.modal.show,.modal.in')) {
    if (!vis(el)) continue;
    const h = el.querySelector('h1,h2,h3,h4,[class*=title i]');
    const t = clean(el.getAttribute('aria-label') || (h && h.innerText) || el.innerText, 100);
    if (t && !dialogs.includes(t)) dialogs.push(t);
    if (dialogs.length >= 5) break;
  }
  const blockers = [];
  const has = (sel) => [...document.querySelectorAll(sel)].some(vis);
  if (has('iframe[src*="recaptcha"],iframe[src*="hcaptcha"],iframe[src*="challenges.cloudflare.com"],iframe[title*="captcha" i],.g-recaptcha,.h-captcha,.cf-turnstile,#challenge-form') ||
      /just a moment|verify you are human|un momento|attention required/i.test(document.title)) blockers.push('captcha');
  if (has('input[autocomplete="one-time-code"],input[name*="otp" i],input[id*="otp" i],input[name*="totp" i],input[name*="2fa" i],input[name="code"][maxlength="6"]')) blockers.push('2fa');
  else if (has('input[type=password]')) blockers.push('login');
  return { url: location.href, title: document.title, msgs, fields, invalid, dialogs, blockers };
})()`;

/* the two states, as a short list of what is different */
function diffState(a, b) {
  if (!b) return null;
  const out = {};
  if (!a) a = { url: '', title: '', msgs: [], fields: {}, invalid: [], dialogs: [], blockers: [] };
  if (a.url !== b.url) out.url = { from: a.url, to: b.url };
  if (a.title !== b.title) out.title = { from: a.title, to: b.title };
  const added = (x, y) => (y || []).filter((v) => !(x || []).includes(v));
  const msgs = added(a.msgs, b.msgs);
  if (msgs.length) out.messages = msgs;
  const gone = added(b.msgs, a.msgs);
  if (gone.length && !out.url) out.messagesGone = gone;
  /* a new page: its fields are not "changes" */
  if (!out.url) {
    const f = [];
    for (const k of Object.keys(b.fields || {})) {
      if (!(k in (a.fields || {}))) continue;
      if (String(a.fields[k]) !== String(b.fields[k])) f.push({ field: k, from: a.fields[k], to: b.fields[k] });
    }
    if (f.length) out.fields = f;
    const nf = Object.keys(b.fields || {}).filter((k) => !(k in (a.fields || {})));
    if (nf.length) out.newFields = nf.slice(0, 20);
  }
  const inv = added(a.invalid, b.invalid);
  if (inv.length) out.invalid = inv;
  const dOpen = added(a.dialogs, b.dialogs);
  if (dOpen.length) out.dialogs = dOpen;
  const dClosed = added(b.dialogs, a.dialogs);
  if (dClosed.length) out.dialogsClosed = dClosed;
  if ((b.blockers || []).length) out.blocked = b.blockers;
  if (!Object.keys(out).length) out.nothing = true;
  return out;
}

/* ---------------------------------------------------------------- banner */

/* The handoff bar, in a closed shadow root so the page's CSS leaves it alone.
   A click on a button leaves its answer on <html data-beam-handoff>, which
   the hub reads on its next poll. `text` comes JSON-encoded. */
function bannerJs(text, remove) {
  return `(() => {
  const ID = '__beam_handoff';
  const root = document.documentElement;
  let host = document.getElementById(ID);
  if (${remove ? 'true' : 'false'}) { if (host) host.remove(); root.removeAttribute('data-beam-handoff'); return { removed: true }; }
  const said = root.getAttribute('data-beam-handoff');
  if (said) { if (host) host.remove(); root.removeAttribute('data-beam-handoff'); return { clicked: said }; }
  if (host) return { shown: true };
  host = document.createElement('div');
  host.id = ID;
  host.style.cssText = 'all:initial;position:fixed;left:0;right:0;top:0;z-index:2147483647';
  const sh = host.attachShadow({ mode: 'closed' });
  sh.innerHTML = '<style>' +
    '.b{display:flex;gap:12px;align-items:center;padding:10px 16px;background:#1f2328;color:#fff;' +
    'font:14px/1.35 -apple-system,BlinkMacSystemFont,sans-serif;box-shadow:0 2px 12px rgba(0,0,0,.35)}' +
    '.t{flex:1}.t b{color:#ffb454}button{font:600 13px -apple-system,sans-serif;border:0;border-radius:6px;padding:7px 14px;cursor:pointer}' +
    '.go{background:#2da44e;color:#fff}.no{background:#3d444d;color:#fff}</style>' +
    '<div class="b"><div class="t"><b>Beam aspetta te:</b> <span></span></div>' +
    '<button class="go">Continua</button><button class="no">Annulla</button></div>';
  sh.querySelector('span').textContent = ${JSON.stringify(String(text || ''))};
  sh.querySelector('.go').addEventListener('click', () => root.setAttribute('data-beam-handoff', 'continue'));
  sh.querySelector('.no').addEventListener('click', () => root.setAttribute('data-beam-handoff', 'cancel'));
  (document.body || root).appendChild(host);
  return { shown: true };
})()`;
}

/* --------------------------------------------------------------- storage */

function storageJs(values) {
  return `(() => {
  const read = (st) => { const o = []; try { for (let i = 0; i < st.length; i++) { const k = st.key(i); const v = st.getItem(k) || '';
    o.push({ key: k, size: v.length${values ? ', value: v.slice(0, 80)' : ''} }); } } catch (e) {} return o; };
  return { origin: location.origin, local: read(localStorage), session: read(sessionStorage) };
})()`;
}

/* --------------------------------------------------------------- cookies */

/* the registrable part of a host, good enough to tell first from third
   party (example.co.uk and the like keep three labels) */
function site(host) {
  const h = String(host || '').replace(/^\./, '').toLowerCase();
  const p = h.split('.');
  if (p.length <= 2) return h;
  const two = p.slice(-2).join('.');
  return /^(co|com|org|net|gov|ac|edu)\.[a-z]{2}$/.test(two) ? p.slice(-3).join('.') : two;
}

const TRACKERS = /^(_ga|_gid|_gat|_gcl_|_gac_|__utm|_fbp|_fbc|fr$|IDE$|test_cookie$|DSID$|NID$|_hj|_clck|_clsk|MUID$|ANONCHK$|_uet|li_|lidc$|bcookie$|_ttp$|_tt_|_pin_|_scid|_rdt_|hubspotutk|__hs|_ym_|yandexuid|personalization_id$|guest_id|muc_ads|YSC$|VISITOR_INFO|__gads|__gpi|_dc_gtm)/;

function cookieRows(cookies, pageHost, values) {
  const mine = site(pageHost);
  const now = Date.now() / 1000;
  return (cookies || []).map((c) => {
    const row = {
      name: c.name, domain: c.domain, party: site(c.domain) === mine ? '1st' : '3rd',
      expires: c.session || c.expires <= 0 ? 'session' : Math.max(0, Math.round((c.expires - now) / 86400)) + 'd',
      size: (c.name || '').length + (c.value || '').length,
      flags: [c.httpOnly ? 'httpOnly' : '', c.secure ? 'secure' : '', c.sameSite ? 'sameSite=' + c.sameSite : ''].filter(Boolean).join(' '),
      tracker: TRACKERS.test(c.name)
    };
    if (values) row.value = String(c.value || '').slice(0, 60);
    return row;
  }).sort((a, b) => (a.party + a.domain + a.name).localeCompare(b.party + b.domain + b.name));
}

/* Google consent mode, from a GA4 / Ads hit: gcs=G1xy, x = ad_storage,
   y = analytics_storage (1 granted, 0 denied); gcd is the v2 detail */
function consentHit(url) {
  let u;
  try { u = new URL(url); } catch (e) { return null; }
  const isGoogle = /(google-analytics\.com|googletagmanager\.com|doubleclick\.net|googleadservices\.com|google\.[a-z.]+)$/.test(u.hostname) ||
    /\/g\/collect$/.test(u.pathname);
  if (!isGoogle) return null;
  const gcs = u.searchParams.get('gcs');
  if (!gcs && !/collect|conversion|pagead|gtag|gtm\.js/.test(u.pathname)) return null;
  const hit = { host: u.hostname, path: u.pathname.slice(0, 60), tid: u.searchParams.get('tid') || u.searchParams.get('id') || '' };
  if (gcs) {
    hit.gcs = gcs;
    const m = /^G1(\d|-)(\d|-)$/.exec(gcs);
    if (m) hit.consent = { ad_storage: m[1] === '1' ? 'granted' : 'denied', analytics_storage: m[2] === '1' ? 'granted' : 'denied' };
  }
  const gcd = u.searchParams.get('gcd');
  if (gcd) hit.gcd = gcd;
  return hit;
}

/* what usually accepts a consent banner, most specific first */
const ACCEPT_SELECTORS = [
  '.iubenda-cs-accept-btn', '#iubenda-cs-banner .iubenda-cs-btn-primary',
  '#CybotCookiebotDialogBodyLevelButtonLevelOptinAllowAll', '#CybotCookiebotDialogBodyButtonAccept',
  '#onetrust-accept-btn-handler', '#didomi-notice-agree-button', '.cmplz-btn.cmplz-accept', '.cky-btn-accept',
  '#cn-accept-cookie', '#cookie_action_close_header', '.qc-cmp2-summary-buttons button[mode=primary]',
  '#wt-cli-accept-all-btn', '.cc-allow', '.cc-btn.cc-dismiss', '[data-cookiefirst-action=accept]',
  '#accept-all-cookies', '#acceptAllCookies', 'button[data-testid=uc-accept-all-button]'
];

/* the first visible accept control: a selector from the list, else a button
   whose text says accept; answers a css= target for a real click */
const FIND_ACCEPT_JS = `(() => {
  const vis = (el) => { const r = el.getBoundingClientRect(); const cs = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none'; };
  for (const sel of ${JSON.stringify(ACCEPT_SELECTORS)}) {
    const el = [...document.querySelectorAll(sel)].find(vis);
    if (el) return { sel, text: (el.innerText || '').trim().slice(0, 60) };
  }
  const re = /^(accetta( tutt[io])?|accetto|accetta e chiudi|ok,? accetto|consenti( tutt[io])?|accept( all)?( cookies)?|allow all( cookies)?|agree|i agree|alle akzeptieren|tout accepter|aceptar( todo)?)$/i;
  const el = [...document.querySelectorAll('button,a,[role=button],input[type=button],input[type=submit]')]
    .find((x) => vis(x) && re.test((x.innerText || x.value || '').replace(/\\s+/g, ' ').trim()));
  if (!el) return null;
  el.setAttribute('data-beam-accept', '1');
  return { sel: '[data-beam-accept="1"]', text: (el.innerText || el.value || '').trim().slice(0, 60) };
})()`;


/* ---------------------------------------------------------------- picker */

/* ⌥click in the person's own Chrome (direct mode): the element is marked
 * with a number and its description goes to the hub, so the person can say
 * "questo" to Claude. Runs in Beam's isolated world of every tab (the page
 * cannot see it); `__beamPick` is a binding that reaches only the hub. Also
 * reports which tab the person last used, for `beam here`. A ⌥click never
 * reaches the page (no link download, no editor reaction). */
const PICK_JS = `(() => {
  if (window.__beamPicker) return;
  window.__beamPicker = true;
  const top = window === window.top;
  const send = (o) => { try { __beamPick(JSON.stringify(o)); } catch (e) {} };
  let lastActive = 0;
  const active = () => {
    const n = Date.now();
    if (n - lastActive < 1500) return;
    lastActive = n;
    send({ type: 'active', url: location.href, title: document.title });
  };
  if (top) {
    addEventListener('pointerdown', active, true);
    addEventListener('keydown', active, true);
    addEventListener('focus', active, true);
    document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') active(); });
    if (document.visibilityState === 'visible' && document.hasFocus()) active();
  }

  let host = null, root = null, hover = null, toastEl = null, seq = 0, lastPick = 0;
  const marks = [];
  const CSS_TEXT = '.box{position:fixed;border:2px solid #7c3aed;background:rgba(124,58,237,.10);border-radius:3px}' +
    '.lab{position:fixed;font:600 11px -apple-system,system-ui,sans-serif;color:#fff;background:#7c3aed;padding:2px 6px;border-radius:4px;white-space:nowrap;max-width:60vw;overflow:hidden;text-overflow:ellipsis}' +
    '.mark{position:fixed;border:2px solid #2563eb;background:rgba(37,99,235,.06);border-radius:3px}' +
    '.num{position:fixed;width:20px;height:20px;border-radius:10px;background:#2563eb;color:#fff;font:700 12px/20px -apple-system,system-ui,sans-serif;text-align:center;box-shadow:0 1px 4px rgba(0,0,0,.35)}' +
    '.toast{position:fixed;left:50%;bottom:24px;transform:translateX(-50%);background:#111;color:#fff;font:500 13px -apple-system,system-ui,sans-serif;padding:9px 14px;border-radius:10px;box-shadow:0 4px 16px rgba(0,0,0,.3)}' +
    '*{pointer-events:none}';
  function ensure() {
    if (host && host.isConnected) return;
    host = document.createElement('beam-pick');
    host.style.cssText = 'all:initial;position:fixed;left:0;top:0;width:0;height:0;pointer-events:none;z-index:2147483647';
    root = host.attachShadow({ mode: 'closed' });
    const st = document.createElement('style');
    st.textContent = CSS_TEXT;
    root.append(st);
    if (hover) root.append(hover.box, hover.lab);
    for (const m of marks) root.append(m.box, m.num);
    if (toastEl) root.append(toastEl);
    document.documentElement.appendChild(host);
  }
  const cls = (el) => (typeof el.className === 'string' ? el.className : (el.getAttribute && el.getAttribute('class')) || '').trim().split(/\\s+/).filter(Boolean);
  function label(el) {
    let s = el.tagName.toLowerCase();
    const c = cls(el).slice(0, 2);
    if (el.id) s += '#' + el.id; else if (c.length) s += '.' + c.join('.');
    const t = String(el.innerText || el.value || el.alt || '').trim().replace(/\\s+/g, ' ').slice(0, 30);
    return t ? s + ' «' + t + '»' : s;
  }
  function place(div, r) {
    div.style.left = r.left + 'px'; div.style.top = r.top + 'px';
    div.style.width = r.width + 'px'; div.style.height = r.height + 'px';
  }
  function showHover(el) {
    ensure();
    if (!hover) {
      hover = { box: document.createElement('div'), lab: document.createElement('div') };
      hover.box.className = 'box'; hover.lab.className = 'lab';
      root.append(hover.box, hover.lab);
    }
    const r = el.getBoundingClientRect();
    place(hover.box, r);
    const on = marks.some((m) => m.el === el);
    hover.lab.textContent = (on ? '⌥clic: togli ' : '⌥clic: indica ') + label(el);
    hover.lab.style.left = Math.max(0, r.left) + 'px';
    hover.lab.style.top = (r.top > 22 ? r.top - 20 : r.bottom + 2) + 'px';
    hover.box.style.display = hover.lab.style.display = '';
  }
  function hideHover() { if (hover) hover.box.style.display = hover.lab.style.display = 'none'; }
  function redraw() {
    marks.forEach((m, i) => {
      const r = m.el.getBoundingClientRect();
      place(m.box, r);
      m.num.textContent = String(i + 1);
      m.num.style.left = Math.max(0, r.left - 10) + 'px';
      m.num.style.top = Math.max(0, r.top - 10) + 'px';
    });
  }
  addEventListener('scroll', () => { if (marks.length) redraw(); }, true);
  addEventListener('resize', () => { if (marks.length) redraw(); });
  function toast(t) {
    ensure();
    if (!toastEl) { toastEl = document.createElement('div'); toastEl.className = 'toast'; root.append(toastEl); }
    toastEl.textContent = t;
    toastEl.style.display = '';
    clearTimeout(toast.t);
    toast.t = setTimeout(() => { toastEl.style.display = 'none'; }, 2800);
  }
  function selector(el) {
    const uniq = (s) => { try { return document.querySelectorAll(s).length === 1; } catch (e) { return false; } };
    if (el.id && uniq('#' + CSS.escape(el.id))) return '#' + CSS.escape(el.id);
    const parts = [];
    for (let n = el; n && n.nodeType === 1 && n !== document.documentElement; n = n.parentElement) {
      if (n.id && uniq('#' + CSS.escape(n.id))) { parts.unshift('#' + CSS.escape(n.id)); break; }
      let p = n.tagName.toLowerCase();
      const c = cls(n).filter((x) => !/^(is-|has-focus|hover|active|focus)/.test(x)).slice(0, 2);
      if (c.length) p += '.' + c.map((x) => CSS.escape(x)).join('.');
      const sib = n.parentElement ? [...n.parentElement.children].filter((x) => x.tagName === n.tagName) : [];
      if (sib.length > 1) p += ':nth-of-type(' + (sib.indexOf(n) + 1) + ')';
      parts.unshift(p);
      if (uniq(parts.join(' > '))) break;
    }
    return parts.join(' > ');
  }
  const STYLE = ['display', 'color', 'background-color', 'background-image', 'font-family', 'font-size', 'font-weight',
    'line-height', 'letter-spacing', 'text-transform', 'text-align', 'padding', 'margin', 'border', 'border-radius',
    'box-shadow', 'width', 'height', 'gap'];
  function wpInfo(el) {
    const out = {};
    const m = /(?:^|\\s)(?:postid|page-id)-(\\d+)/.exec(document.body ? document.body.className : '');
    if (m) out.post = Number(m[1]);
    const alt = document.querySelector('link[rel="alternate"][type="application/json"][href*="wp-json"],link[rel="alternate"][type="application/json"][href*="rest_route"]');
    if (alt) out.rest = alt.getAttribute('href');
    const ed = document.querySelector('#wp-admin-bar-edit > a');
    if (ed) out.edit = ed.href;
    const blocks = [];
    for (let n = el; n && n !== document.body && blocks.length < 3; n = n.parentElement) {
      const b = cls(n).find((x) => /^wp-block-[a-z0-9-]+$/.test(x));
      if (b && blocks[blocks.length - 1] !== b.slice(9)) blocks.push(b.slice(9));
    }
    if (blocks.length) out.blocks = blocks;
    const isWp = m || alt || blocks.length || document.querySelector('link[href*="/wp-content/"],script[src*="/wp-content/"],script[src*="/wp-includes/"]');
    return isWp ? out : undefined;
  }
  function drop(m) { m.box.remove(); m.num.remove(); }
  function pick(el) {
    ensure();
    const i = marks.findIndex((m) => m.el === el);
    if (i >= 0) {
      const m = marks.splice(i, 1)[0];
      drop(m);
      redraw();
      send({ type: 'unpick', id: m.id });
      toast(marks.length ? 'Tolto · ' + marks.length + (marks.length === 1 ? ' elemento indicato' : ' elementi indicati') : 'Nessun elemento indicato');
      return;
    }
    /* after three quiet minutes a ⌥click starts a new series */
    if (marks.length && Date.now() - lastPick > 180000) { marks.splice(0).forEach(drop); send({ type: 'reset' }); }
    lastPick = Date.now();
    const id = ++seq + '-' + Math.random().toString(36).slice(2, 6);
    const box = document.createElement('div'); box.className = 'mark';
    const num = document.createElement('div'); num.className = 'num';
    root.append(box, num);
    marks.push({ id, el, box, num });
    redraw();
    const cs = getComputedStyle(el);
    const style = {};
    for (const k of STYLE) {
      const v = cs.getPropertyValue(k);
      if (v && !/^(none|normal|auto|0px|rgba\\(0, 0, 0, 0\\)|0px none rgb\\(0, 0, 0\\))$/.test(v)) style[k] = v.length > 120 ? v.slice(0, 120) + '…' : v;
    }
    const attrs = {};
    for (const a of ['id', 'class', 'href', 'src', 'alt', 'name', 'type', 'role', 'aria-label', 'title', 'placeholder']) {
      const v = el.getAttribute(a);
      if (v) attrs[a] = v.slice(0, 200);
    }
    const anc = [];
    for (let n = el.parentElement; n && n !== document.body && anc.length < 4; n = n.parentElement) anc.push(label(n));
    const r = el.getBoundingClientRect();
    const html = el.outerHTML;
    send({ type: 'pick', pick: { id, url: location.href, title: document.title, frame: !top, selector: selector(el), what: label(el),
      tag: el.tagName.toLowerCase(), text: String(el.innerText || el.value || '').trim().replace(/\\s+/g, ' ').slice(0, 300),
      attrs, style, ancestors: anc, html: html.length > 1500 ? html.slice(0, 1500) + '…' : html,
      rect: { x: Math.round(r.left + scrollX), y: Math.round(r.top + scrollY), w: Math.round(r.width), h: Math.round(r.height) },
      wp: wpInfo(el) } });
    toast(marks.length + (marks.length === 1 ? ' elemento indicato' : ' elementi indicati') + ' · ora scrivi a Claude «questo…»');
  }
  /* the hub clears the marks (beam picked --clear, a new chat) */
  document.addEventListener('__beam_clear_picks', () => { marks.splice(0).forEach(drop); hideHover(); });
  const under = (e) => { const p = e.composedPath ? e.composedPath()[0] : e.target; return p && p.nodeType === 1 ? p : e.target; };
  addEventListener('mousemove', (e) => {
    if (!e.altKey) return hideHover();
    const t = under(e);
    if (t && t !== host && t.nodeType === 1) showHover(t);
  }, true);
  addEventListener('keyup', (e) => { if (e.key === 'Alt') hideHover(); }, true);
  addEventListener('blur', hideHover);
  const eat = (e) => { if (e.altKey && e.button === 0) { e.preventDefault(); e.stopImmediatePropagation(); } };
  for (const ev of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'dblclick']) addEventListener(ev, eat, true);
  addEventListener('click', (e) => {
    if (!e.altKey || e.button !== 0) return;
    e.preventDefault(); e.stopImmediatePropagation();
    const t = under(e);
    if (t && t !== host && t.nodeType === 1) pick(t);
  }, true);
})()`;

module.exports = { PICK_JS, STATE_JS, diffState, bannerJs, storageJs, cookieRows, consentHit, site, FIND_ACCEPT_JS, TRACKERS };
