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

module.exports = { STATE_JS, diffState, bannerJs, storageJs, cookieRows, consentHit, site, FIND_ACCEPT_JS, TRACKERS };
