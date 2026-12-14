/* Beam — the hub's build id: a hash of the code the hub runs (bin/, server/,
 * package.json). Two copies with the same id run the same code, whatever the
 * version number says; build.sh writes the same id in the app, so the app
 * knows when the running hub is stale without anyone bumping the version.
 *   node server/build.js [root]   prints it */
'use strict';
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

function files(dir, rel) {
  let out = [];
  let names = [];
  try { names = fs.readdirSync(dir).sort(); } catch (e) { return out; }
  for (const n of names) {
    if (n.startsWith('.')) continue;
    const p = path.join(dir, n);
    const r = rel ? rel + '/' + n : n;
    const st = fs.statSync(p);
    if (st.isDirectory()) out = out.concat(files(p, r));
    else if (st.isFile()) out.push([r, p]);
  }
  return out;
}

function hubHash(root) {
  root = root || path.join(__dirname, '..');
  const h = crypto.createHash('sha256');
  const list = files(path.join(root, 'bin'), 'bin').concat(files(path.join(root, 'server'), 'server'));
  list.push(['package.json', path.join(root, 'package.json')]);
  for (const [r, p] of list) {
    h.update(r + '\0');
    try { h.update(fs.readFileSync(p)); } catch (e) {}
    h.update('\0');
  }
  return h.digest('hex').slice(0, 12);
}

module.exports = { hubHash };
if (require.main === module) process.stdout.write(hubHash(process.argv[2] ? path.resolve(process.argv[2]) : undefined) + '\n');
