/* Beam — the Chrome profiles of this machine, and how to open one.
 *
 * The hub reads Chrome's own `Local State` to know which profiles exist
 * (directory + the name the person sees), so `--profile michele` can start
 * Chrome on that profile when no copy of Beam from it is connected yet.
 * Which Beam panel name goes with which Chrome profile: first an explicit
 * map in ~/.beam/config.json ("profileMap": {"michele": "Profile 1"}), then
 * the Chrome profile's own name, then its directory. */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const MAC_APP = '/Applications/Google Chrome.app';
const MAC_BIN = MAC_APP + '/Contents/MacOS/Google Chrome';

function userDataDir() {
  if (process.env.BEAM_CHROME_DATA) return process.env.BEAM_CHROME_DATA;
  const home = os.homedir();
  if (process.platform === 'darwin') return path.join(home, 'Library', 'Application Support', 'Google', 'Chrome');
  if (process.platform === 'win32') return path.join(process.env.LOCALAPPDATA || home, 'Google', 'Chrome', 'User Data');
  return path.join(home, '.config', 'google-chrome');
}

/* the Chrome binary: BEAM_CHROME, else the usual install */
function chromeBinary() {
  if (process.env.BEAM_CHROME) return process.env.BEAM_CHROME;
  const cands = process.platform === 'darwin'
    ? [MAC_BIN, path.join(os.homedir(), MAC_BIN)]
    : process.platform === 'win32'
      ? [path.join(process.env.PROGRAMFILES || 'C:\\Program Files', 'Google', 'Chrome', 'Application', 'chrome.exe')]
      : ['/usr/bin/google-chrome', '/usr/bin/google-chrome-stable', '/usr/bin/chromium', '/usr/bin/chromium-browser'];
  return cands.find((p) => { try { return fs.statSync(p).isFile(); } catch (e) { return false; } }) || null;
}

/* [{dir, name, user}] from Local State; [] when Chrome is not installed */
function chromeProfiles() {
  try {
    const ls = JSON.parse(fs.readFileSync(path.join(userDataDir(), 'Local State'), 'utf8'));
    const cache = (ls.profile && ls.profile.info_cache) || {};
    return Object.keys(cache).map((dir) => {
      const c = cache[dir];
      /* the Google account picture Chrome keeps in the profile, and the
         profile's colour (a signed ARGB int) — for the Beam app's cards */
      const pic = c.gaia_picture_file_name ? path.join(userDataDir(), dir, String(c.gaia_picture_file_name)) : '';
      const argb = Number(c.profile_highlight_color != null ? c.profile_highlight_color : c.default_avatar_fill_color);
      return {
        dir,
        name: String(c.name || dir),
        user: String(c.user_name || ''),
        picture: pic && fs.existsSync(pic) ? pic : undefined,
        color: Number.isFinite(argb) ? '#' + ((argb >>> 0) & 0xffffff).toString(16).padStart(6, '0') : undefined
      };
    }).sort((a, b) => a.dir.localeCompare(b.dir, 'en', { numeric: true }));
  } catch (e) { return []; }
}

/* the profile Chrome opened last (its own idea of "the default") */
function lastUsedProfile() {
  try {
    const ls = JSON.parse(fs.readFileSync(path.join(userDataDir(), 'Local State'), 'utf8'));
    return (ls.profile && ls.profile.last_used) || 'Default';
  } catch (e) { return 'Default'; }
}

/* A Beam profile name (or a Chrome directory) to the Chrome profile to open. */
function resolveProfile(want, config) {
  const w = String(want || '').trim().replace(/^#/, '');
  if (!w) return null;
  const all = chromeProfiles();
  const lw = w.toLowerCase();
  const map = (config && config.profileMap) || {};
  const mapped = Object.keys(map).find((k) => k.toLowerCase() === lw);
  if (mapped) return all.find((p) => p.dir === map[mapped]) || { dir: map[mapped], name: mapped, user: '' };
  return all.find((p) => p.name.toLowerCase() === lw) ||
    all.find((p) => p.dir.toLowerCase() === lw) ||
    all.find((p) => p.user && p.user.toLowerCase() === lw) || null;
}

/* Opens a window of the person's own Chrome on that profile. On a Mac this
   goes through `open`, so a running Chrome gets the window and a closed one
   starts; the extension in that profile then connects to the hub. */
function openProfile(dir, url) {
  const args = ['--profile-directory=' + dir];
  if (url) args.push(url);
  let child;
  if (process.platform === 'darwin' && !process.env.BEAM_CHROME) {
    child = spawn('open', ['-na', MAC_APP, '--args'].concat(args), { detached: true, stdio: 'ignore' });
  } else {
    const bin = chromeBinary();
    if (!bin) throw new Error('Chrome not found: set BEAM_CHROME to its binary');
    child = spawn(bin, args, { detached: true, stdio: 'ignore' });
  }
  child.on('error', () => {});
  child.unref();
}

module.exports = { lastUsedProfile, chromeProfiles, resolveProfile, openProfile, chromeBinary, userDataDir };
