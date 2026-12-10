/* pagekit: the action report, consent hits, cookie rows */
'use strict';
const assert = require('assert');
const kit = require('../server/pagekit');

let n = 0;
const ok = (name, fn) => { fn(); n++; console.log('✓ ' + name); };

const base = { url: 'https://a.it/x', title: 'X', msgs: [], fields: { email: '' }, invalid: [], dialogs: [], blockers: [] };

ok('nothing changed is said so', () => {
  assert.deepStrictEqual(kit.diffState(base, Object.assign({}, base)), { nothing: true });
});
ok('a message, an invalid field and a value', () => {
  const d = kit.diffState(base, Object.assign({}, base, { msgs: ['Email non valida'], invalid: ['Email'], fields: { email: 'zz' } }));
  assert.deepStrictEqual(d.messages, ['Email non valida']);
  assert.deepStrictEqual(d.invalid, ['Email']);
  assert.deepStrictEqual(d.fields, [{ field: 'email', from: '', to: 'zz' }]);
});
ok('a new page: url and title, not its fields', () => {
  const d = kit.diffState(base, Object.assign({}, base, { url: 'https://a.it/y', title: 'Y', fields: { q: '1' } }));
  assert.strictEqual(d.url.to, 'https://a.it/y');
  assert.strictEqual(d.fields, undefined);
});
ok('a captcha in the way is reported', () => {
  assert.deepStrictEqual(kit.diffState(base, Object.assign({}, base, { blockers: ['captcha'] })).blocked, ['captcha']);
});
ok('GA4 hit: consent mode read from gcs', () => {
  const h = kit.consentHit('https://region1.google-analytics.com/g/collect?v=2&tid=G-AB12&gcs=G100&gcd=13p3p3p2p5l1');
  assert.deepStrictEqual(h.consent, { ad_storage: 'denied', analytics_storage: 'denied' });
  assert.strictEqual(h.tid, 'G-AB12');
  assert.strictEqual(kit.consentHit('https://example.com/collect?gcs=G111'), null);
});
ok('cookie rows: party, tracker, no values by default', () => {
  const rows = kit.cookieRows([{ name: '_ga', value: 'GA1.2', domain: '.shop.co.uk', expires: Date.now() / 1000 + 86400 * 10 },
    { name: 'x', value: 'y', domain: 'ads.other.com', session: true }], 'www.shop.co.uk', false);
  const ga = rows.find((r) => r.name === '_ga');
  assert.strictEqual(ga.party, '1st'); assert.strictEqual(ga.tracker, true); assert.strictEqual(ga.value, undefined);
  assert.strictEqual(rows.find((r) => r.name === 'x').party, '3rd');
});
ok('page scripts compile', () => {
  for (const js of [kit.STATE_JS, kit.bannerJs('a "b"'), kit.storageJs(true), kit.FIND_ACCEPT_JS]) new Function('return ' + js);
});
console.log('\nall tests passed (' + n + ')');
