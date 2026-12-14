/* Beam — a small log file per process in ~/.beam/logs (hub.log, relay.log),
 * kept under 2 MB: the full file becomes <name>.1.log and a new one starts.
 * What goes in: starts and stops, the Chrome connection, failed or slow
 * commands, approvals, crashes. Never page text or what is typed. */
'use strict';
const fs = require('fs');
const path = require('path');

const MAX = Number(process.env.BEAM_LOG_MAX || 2e6);

function log(home, name) {
  const dir = path.join(home, 'logs');
  const file = path.join(dir, name + '.log');
  let size = -1;
  return function say(line) {
    try {
      if (size < 0) {
        fs.mkdirSync(dir, { recursive: true });
        try { size = fs.statSync(file).size; } catch (e) { size = 0; }
      }
      const s = new Date().toISOString() + ' ' + String(line).replace(/\s*\n\s*/g, ' ⏎ ').slice(0, 2000) + '\n';
      if (size + s.length > MAX) {
        try { fs.renameSync(file, path.join(dir, name + '.1.log')); } catch (e) {}
        size = 0;
      }
      fs.appendFileSync(file, s);
      size += Buffer.byteLength(s);
    } catch (e) {}
  };
}

module.exports = { log };
