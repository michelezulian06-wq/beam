/* beam — the CLI as a module: `main(argv, io)` runs one command and answers
 * an exit code; text goes to io.out / io.err. bin/beam calls it for the
 * terminal; bin/beam-mcp calls it in-process, so an MCP tool call starts no
 * process. Starts the hub by itself when it is not running. */
'use strict';
const path = require('path');
const os = require('os');
const fs = require('fs');
const { spawn } = require('child_process');
const pkg = require(path.join(__dirname, '..', 'package.json'));
const { sessionOf } = require('./session-name');
const VERSION = pkg.version;

const PORT = Number(process.env.BEAM_PORT || 8777);
const BASE = `http://127.0.0.1:${PORT}`;
const SERVER = path.join(__dirname, '..', 'server', 'server.js');
const HOME = process.env.BEAM_HOME || path.join(os.homedir(), '.beam');

/* the hub writes this on first run; it is what proves we are not a web page */
function token() {
  try { return fs.readFileSync(path.join(HOME, 'token'), 'utf8').trim(); }
  catch (e) { return ''; }
}

/* ---------------------------------------------------------------- args */

/* value-less flags: otherwise they would swallow the argument that follows
   (e.g. `beam set --dry '{...}'`) */
const BOOL = new Set(['json', 'dry', 'hidden', 'raw', 'background', 'stop', 'all', 'force', 'focus', 'new', 'failed', 'clear',
  'boxes', 'marks', 'png', 'hires', 'hook', 'incognito', 'submit', 'window', 'no-diff', 'no-accept', 'reload', 'values',
  'secrets']);

class Exit { constructor(code) { this.code = code; } }

async function main(argvIn, io) {
  io = io || {};
  const env = io.env || process.env;
  const __out = io.out || ((s) => console.log(s));
  const __err = io.err || ((s) => console.error(s));
  const __write = io.write || ((s) => process.stdout.write(s));
  try {
    const argv = argvIn.slice();
    const op = argv.shift();
    const positional = [];
    const opts = {};
    for (let i = 0; i < argv.length; i++) {
      const a = argv[i];
      if (a.startsWith('--')) {
        const key = a.slice(2);
        const next = argv[i + 1];
        if (BOOL.has(key) || next === undefined || next.startsWith('--')) opts[key] = true;
        /* a profile id like 00c0ffee must keep its zeros */
        else { opts[key] = /^\d+$/.test(next) && key !== 'profile' ? Number(next) : next; i++; }
      } else positional.push(a);
    }

    const HELP = `beam — drive Chrome as text

      read
        beam snap    [--sel CSS] [--max N] [--hidden] [--boxes]
                                                        interactive elements, with @n refs;
                                                        --boxes adds [x,y wxh] and canvas/img/svg
        beam outline [--sel CSS] [--depth N]            structure tree
        beam fields  [--sel CSS] [--hidden]             every form field (JSON)
        beam text    [--sel CSS] [--max N] [--from N]   readable text
                     [--grep RE] [--around N]           only the lines matching RE (any case),
                                                        with N lines around each
        beam html    [--sel CSS] [--max N]              raw HTML
        beam info | tabs | frames | sessions
        beam profiles                                   the Chrome profiles with Beam connected;
                                                        * is where commands go when none is named
        beam state [--fields]                           url, title, messages, invalid fields, dialogs,
                                                        login/captcha/2fa in the way
        beam console [filter] [--level error|warn] [--reload] [--last N] [--clear]
                                                        JS errors, console and Chrome log of the tab
        beam cookies [--values]                         the page's cookies (⚠ = known tracker) and storage
        beam cookies audit <url> [--accept TARGET | --no-accept] [--wait ms]
                                                        fresh Incognito window: what is set and called
                                                        before consent, then after the accept click
        beam network --body [<n>] [filters]             one request in full: headers, form, response
                                                        (cookies, tokens, passwords as lengths; --secrets)
        beam network [filter] [--type xhr,doc,js,css,img] [--method M] [--failed] [--last N] [--clear]
                                                        requests of the bound tab (no bodies);
                                                        turn it on in the Beam panel first

      act
        beam open <url> [--new] [--focus] [--window] [--incognito]
                                            its own window, unfocused; reuses that session's tab.
                                            --new: a fresh window (the old one is closed);
                                            --window: the same, brought forward for the person
                                            No --profile: config.json "sites" picks one by host,
                                            else "defaultProfile".
                                            Closed after 10 minutes without commands.
                                            --incognito: an Incognito window, no logins; the
                                            session stays Incognito until \`beam end\`
                                            --profile <name>: in that Chrome profile; the session's
                                            later commands follow it until \`beam end\`
        beam handoff "<what to do>" [--timeout s]
                                            bring the window forward with a Continua / Annulla bar
                                            and wait (max 290 s) for the person: captcha, 2FA, login
        beam end                            close this session's window and forget the session
                                            (the Claude Code plugin does it when a chat ends)
        beam focus                          bring the Beam window forward
        beam nav <url> | reload | back | forward | close | use <tab> [--focus]
        beam click <target> [--at x,y]      --at: a point inside it, from its top-left corner
        beam hover <target>                 mouseover/mousemove at the element's center
        beam fill <target> <value>
        beam select <target> <value>
        beam check <target> [on|off]
        beam press <Key> [<target>] [--text T]
                                            in a managed profile the keys are real (isTrusted):
                                            --text types T first, <target> is clicked first
        beam upload <target> <url|file>     a file into an input[type=file]
        beam drop <target> <url|file>... [--text T] [--at x,y]
                                            drop files (or text) onto a dropzone
        beam drag <target> <to> [--at x,y] [--from x,y] [--mode auto|html5|mouse] [--steps N]
                                            drag an element onto another (sort, move)
        beam set '<json>' | @file.json      fill many fields at once (--dry to preview)
        beam do  '<json>' | @file.json      a sequence of steps in one round trip
        beam wait [--sel CSS] [--text T] [--timeout ms]
        beam scroll [--sel CSS] [--by N]    scroll the page, or one element into view
        beam shot [<target>] [--marks] [--hires] [--out file.jpg]
                                            screenshot to a file (only when truly needed):
                                            <target> crops to one element; --marks draws
                                            the @n refs on it and prints their legend;
                                            both come at CSS size unless --hires
        beam viewport [<w> [<h>] | <w>x<h> | mobile | tablet | desktop]
                                            resize the session's window for responsive checks;
                                            no argument prints the current viewport

      target: @12 (ref from snap) · @3:12 (ref inside frame 3) · css=.klass · text=Update
              label=Title · name=post_title · title=Heading Settings · xy=120,40 (viewport point)
      global: --tab <id>  --session <nome>  --profile <name>  --frame <id|all>  --json  --vlen <n>  --timeout <ms>
              --no-diff (actions: skip the report of what changed on the page)
              BEAM_SESSION=<nome>   named window; unset follows the Claude/Cursor chat, else "default"
              BEAM_PROFILE=<name>   Chrome profile, by the name given in its Beam panel (or its #id)
      profiles, logins, dialogs
        beam profiles                       your Chrome profiles (direct mode, or with the extension),
                                            managed ones; --profile <name> opens one by itself
        beam direct [connect|disconnect]    direct mode: your own Chrome over DevTools, every profile,
                                            no extension (turn on chrome://inspect/#remote-debugging once)
        beam chrome [<name> [url]]          list the Chrome profiles of this Mac, or open one
        beam managed                        managed profiles: Chrome driven by Beam itself, headless,
                                            real clicks and keys, no extension
        beam managed new <name> [note]      create one (its own cookies, its own logins)
        beam managed login <name> [url]     open it in a normal window to log in by hand
        beam managed stop <name>            close it (after a login: then it runs headless)
        beam managed show|hide <name>       run it with a visible window, or headless again
        beam managed rm <name> --force      delete it, logins included
        beam login [--account A] [--submit] fill the sign-in form of the open page from the macOS
                                            Keychain (added in the Beam app); the password never
                                            reaches the terminal
        beam dialog accept|dismiss [--text T]
                                            answer a confirm()/prompt() (managed profiles)
        beam here                           work in the tab the person is on (their own tab, their
                                            profile), with the elements they ⌥clicked in it
        beam picked [--clear]               the elements the person ⌥clicked in their Chrome ("questo")
        beam fetch <path> [--body B|@file] [--method M] [--out file] [--max N]
                                            a request to the open page's own site, with the person's
                                            login (WordPress REST nonce added): change content
                                            behind the scenes instead of driving an editor
        beam downloads [--wait [N]]         downloads of this session (else of the browser), with the
                                            file each one landed in; --wait: until they finish (60 s)

      setup
        beam extension                      copy the extension to ~/.beam/extension, to load unpacked
        beam server [--stop]                hub status, or stop it (it restarts on the next command)
        beam --version | -v                 print the CLI version
    `;

    if (!op || op === 'help' || op === '--help' || op === '-h') { __write(HELP); return 0; }
    if (op === '--version' || op === '-v') { __write(VERSION + '\n'); return 0; }

    /* -------------------------------------------------------------- server */

    async function health() {
      try {
        const r = await fetch(BASE + '/health', {
          headers: { 'x-beam-token': token() },
          signal: AbortSignal.timeout(1500)
        });
        if (r.status === 401) return { unauthorized: true };
        return await r.json();
      } catch (e) { return null; }
    }

    async function ensureServer() {
      const h = await health();
      if (h && h.unauthorized) {
        __err('the hub on port ' + PORT + ' does not accept this token.\n' +
          'It is probably an older instance: stop it (`beam server --stop`) and retry.');
        (() => { throw new Exit(1); })();
      }
      if (h) {
        /* a plugin or npm update installs the new code elsewhere, and the hub
           started from the old copy keeps running until someone stops it */
        if (h.version !== VERSION) {
          __err(`note: the running hub is ${h.version ? 'version ' + h.version : 'from an older Beam'}, ` +
            `this CLI is ${VERSION}. \`beam server --stop\` restarts it on the next command.`);
        }
        return true;
      }
      const child = spawn(process.execPath, [SERVER], { detached: true, stdio: 'ignore' });
      child.unref();
      for (let i = 0; i < 30; i++) {
        await new Promise((r) => setTimeout(r, 100));
        const s = await health();
        if (s && !s.unauthorized) return true;
      }
      return false;
    }

    /* ------------------------------------------------------------ commands */

    /* A local file, sent as bytes: the extension cannot read the disk. The hub
       takes 20 MB of JSON, and base64 grows by a third. */
    const MIME = { '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png', '.gif': 'image/gif',
      '.webp': 'image/webp', '.avif': 'image/avif', '.svg': 'image/svg+xml', '.pdf': 'application/pdf',
      '.txt': 'text/plain', '.csv': 'text/csv', '.json': 'application/json', '.zip': 'application/zip',
      '.mp4': 'video/mp4', '.mp3': 'audio/mpeg', '.doc': 'application/msword',
      '.docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      '.xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' };

    function localFile(p) {
      const st = fs.statSync(p);
      if (!st.isFile()) throw new Error('not a file: ' + p);
      if (st.size > 14e6) throw new Error('file too large to send through the hub (14 MB max): ' + p);
      return {
        b64: fs.readFileSync(p).toString('base64'),
        name: path.basename(p),
        mime: MIME[path.extname(p).toLowerCase()] || 'application/octet-stream'
      };
    }

    const isUrl = (v) => /^(https?|data):/i.test(String(v || ''));

    function readArg(v) {
      if (typeof v === 'string' && v.startsWith('@') && v.length > 1 && !/^@\d+$/.test(v)) {
        return fs.readFileSync(v.slice(1), 'utf8');
      }
      return v;
    }

    /* "@3:14" means ref 14 inside frame 3: the frame is pulled out here, so a
       target copied from a multi-frame snap works with no extra flags */
    function splitFrame(cmd, key) {
      const m = /^@(\d+):(\d+)$/.exec(String(cmd[key] || ''));
      if (!m) return;
      if (cmd.frame == null) cmd.frame = Number(m[1]);
      cmd[key] = '@' + m[2];
    }

    /* common breakpoints, in CSS pixels */
    const VIEWPORTS = { mobile: [375, 812], tablet: [768, 1024], desktop: [1280, 800] };

    function build() {
      const cmd = { op };
      for (const k of Object.keys(opts)) cmd[k] = opts[k];

      switch (op) {
        case 'open': case 'nav':
          cmd.url = positional[0];
          /* --window: a new window of its own, brought forward */
          if (op === 'open' && cmd.window) { cmd.new = true; cmd.focus = true; }
          break;
        case 'use': cmd.tab = positional[0]; break;
        case 'click': case 'hover': cmd.target = positional[0]; break;
        case 'drag': cmd.target = positional[0]; cmd.to = positional[1]; break;
        case 'drop':
          cmd.target = positional[0];
          cmd.urls = positional.slice(1).filter(isUrl);
          cmd.files = positional.slice(1).filter((p) => !isUrl(p)).map(localFile);
          break;
        case 'shot': if (positional[0]) cmd.target = positional[0]; break;
        case 'fill': case 'select':
          cmd.target = positional[0];
          cmd.value = positional.slice(1).join(' ');
          break;
        case 'check':
          cmd.target = positional[0];
          cmd.value = positional[1] === undefined ? true : !/^(off|false|0|no)$/i.test(positional[1]);
          break;
        case 'press': cmd.key = positional[0]; if (positional[1]) cmd.target = positional[1]; break;
        case 'managed':
          cmd.action = positional[0] || 'list';
          cmd.name = positional[1];
          if (cmd.action === 'login') cmd.url = positional[2];
          if (cmd.action === 'new') cmd.note = positional.slice(2).join(' ');
          break;
        case 'chrome': cmd.name = positional[0]; cmd.url = positional[1]; break;
        case 'dialog': cmd.action = positional[0] || 'accept'; break;
        case 'direct': cmd.action = positional[0] || 'status'; break;
        case 'upload':
          cmd.target = positional[0];
          if (isUrl(positional[1])) cmd.url = positional[1];
          else Object.assign(cmd, localFile(positional[1]), opts.name ? { name: opts.name } : {});
          break;
        case 'set': cmd.map = JSON.parse(readArg(positional[0])); break;
        case 'do': {
          const parsed = JSON.parse(readArg(positional[0]));
          cmd.steps = (Array.isArray(parsed) ? parsed : parsed.steps || []).map(shortStep);
          break;
        }
        case 'viewport': {
          const a = positional[0];
          if (a == null) break;
          const preset = VIEWPORTS[String(a).toLowerCase()];
          const m = /^(\d+)(?:x(\d+))?$/i.exec(String(a));
          if (preset) { cmd.width = preset[0]; cmd.height = preset[1]; }
          else if (m) {
            cmd.width = Number(m[1]);
            if (m[2]) cmd.height = Number(m[2]);
            else if (positional[1] != null) cmd.height = Number(positional[1]);
          } else throw new Error('viewport: a width, <w>x<h>, or one of ' + Object.keys(VIEWPORTS).join(', '));
          break;
        }
        case 'network':
          if (positional[0] && !opts.filter) cmd.filter = positional[0];
          break;
        case 'console':
          if (positional[0] && !opts.filter) cmd.filter = positional[0];
          break;
        case 'fetch':
          cmd.url = positional[0];
          if (cmd.body != null) cmd.body = readArg(String(cmd.body));
          if (cmd.body != null && cmd.method == null) cmd.method = 'POST';
          if (cmd.method != null) cmd.method = String(cmd.method).toUpperCase();
          if (opts.out) { cmd.max = 1e9; delete cmd.out; }
          cmd.timeout = 60000;
          break;
        case 'wait':
          /* --timeout is how long the page waits; the hub gives it some more */
          cmd.ms = Number(opts.timeout) > 0 ? Number(opts.timeout) : 10000;
          cmd.timeout = cmd.ms + 10000;
          break;
        case 'downloads':
          if (cmd.wait === true) cmd.wait = 60;
          if (cmd.wait != null) cmd.timeout = (Number(cmd.wait) + 10) * 1000;
          break;
        case 'handoff':
          cmd.reason = positional.join(' ');
          if (opts.timeout != null) { cmd.wait = Number(opts.timeout); delete cmd.timeout; }
          break;
        case 'cookies':
          if (positional[0] === 'audit') { cmd.action = 'audit'; cmd.url = positional[1]; cmd.timeout = 120000; }
          if (opts['no-accept']) cmd.accept = false;
          break;
        case 'text': case 'html': case 'snap': case 'outline': case 'fields':
          if (positional[0] && !opts.sel) cmd.sel = positional[0];
          /* --grep filters here, so it reads the whole page unless --max says otherwise */
          if (op === 'text' && opts.grep != null && cmd.max == null) cmd.max = 5000000;
          delete cmd.grep; delete cmd.around;
          break;
      }
      if (cmd.newTab === 'false') cmd.newTab = false;
      if (cmd['no-diff']) { cmd.diff = false; delete cmd['no-diff']; }
      delete cmd['no-accept'];
      if (cmd.target) splitFrame(cmd, 'target');
      if (cmd.to) splitFrame(cmd, 'to');
      /* `text --from N` is an offset; on a drag, --from is a point */
      if (/^(click|drag|drop)$/.test(op) && (typeof cmd.at === 'number' || typeof cmd.from === 'number')) {
        throw new Error('--at and --from want x,y');
      }
      if (cmd.frame === 'true') cmd.frame = 'all';
      if (cmd.profile === true) throw new Error('--profile wants a name (`beam profiles` lists them)');
      if (cmd.profile == null && env.BEAM_PROFILE) cmd.profile = env.BEAM_PROFILE;
      if (cmd.profile != null) cmd.profile = String(cmd.profile);
      cmd.session = sessionOf(opts.session, env);
      return cmd;
    }

    /* -------------------------------------------------------------- render */

    /* frames that --frame all had to leave out */
    function skippedLines(r) {
      if (!r || !Array.isArray(r.skipped) || !r.skipped.length) return [];
      return ['', 'skipped: ' + r.skipped.map((k) => `frame ${k.frame} (${k.error})`).join(', ')];
    }

    function render(op, r) {
      if (opts.json) return JSON.stringify(r, null, 2);
      if (r == null) return 'ok';

      if (op === 'hover') {
        const head = `hovered ${r.hovered} · ${r.x},${r.y}` +
          (r.layout === false ? '\nno layout on this tab — `beam use` it and hover again' : '');
        return [head, `${r.count} revealed`, '', r.revealed || ''].join('\n').trimEnd();
      }
      if (op === 'snap') {
        return [`${r.title}`, `${r.url}`, `${r.elements} elements${r.truncated ? ' · ' + r.truncated : ''}`, '', r.outline]
          .concat(skippedLines(r)).join('\n');
      }
      if (op === 'outline') return [`${r.title}`, `${r.url}`, '', r.structure].join('\n');
      if (op === 'text' && opts.grep != null && opts.grep !== true) {
        const lines = String(r.text || '').split('\n');
        let re;
        try { re = new RegExp(String(opts.grep), 'i'); } catch (e) { throw new Error('--grep: ' + e.message); }
        const around = Math.max(0, Number(opts.around) || 0);
        const keep = new Set();
        lines.forEach((l, i) => { if (re.test(l)) for (let j = i - around; j <= i + around; j++) if (j >= 0 && j < lines.length) keep.add(j); });
        const out = [];
        let last = -2;
        for (const i of [...keep].sort((a, b) => a - b)) {
          if (around && last >= 0 && i > last + 1) out.push('--');
          out.push(lines[i]);
          last = i;
        }
        const hits = lines.filter((l) => re.test(l)).length;
        return [`${r.title} · ${hits} matching line${hits === 1 ? '' : 's'} of ${lines.length}`, '', out.join('\n')]
          .concat(skippedLines(r)).join('\n').trimEnd();
      }
      if (op === 'text') return [`${r.title} · ${r.chars} characters`, '', r.text].concat(skippedLines(r)).join('\n');
      if (op === 'html') return r.html;
      if (op === 'tabs') {
        return r.map((t) => `${t.current ? '*' : ' '} [${t.tab}]${t.beam ? ' beam:' + t.beam : ''} ${(t.title || '').slice(0, 60)}\n      ${t.url}`).join('\n');
      }
      if (op === 'end') {
        return r.ended ? `session ${r.session} ended` + (r.closed != null ? ` · tab ${r.closed} closed` : '')
          : `no session ${r.session}`;
      }
      if (op === 'picked' || op === 'here') {
        const picks = r.picks || [];
        const out = [];
        if (op === 'here') {
          out.push(`working in the person's own tab now: ${r.title || '(no title)'}`, `  ${r.url}  (profile ${r.profile} · tab ${r.tab})`,
            '  later commands act in this tab; it is theirs: do not close it, `beam end` only lets it go');
        }
        if (picks.length) {
          out.push((op === 'here' ? '' : '') + `the person ⌥clicked ${picks.length === 1 ? 'this element' : 'these ' + picks.length + ' elements'} (what they mean by "questo"):`);
          for (const p of picks) out.push(renderPick(p));
        } else if (op === 'picked') {
          out.push(r.pickerOff ? 'nothing picked: ⌥click is turned off in the Beam app (Impostazioni)'
            : r.picker ? 'nothing picked: the person can ⌥click elements in their Chrome, then say "questo"'
              : 'nothing picked: ⌥click works once Beam is connected to Chrome (direct mode)');
        } else out.push('nothing ⌥clicked in this tab');
        out.push(MODES[r.workMode || 'auto']);
        return out.join('\n');
      }
      if (op === 'fetch') {
        const head = `${r.status} ${r.method} ${r.url}  · ${r.type || '?'} · ${r.length} chars` +
          (r.wpNonce === false ? '  · no WordPress login nonce (not logged in, or not WordPress): writes will be refused' : '');
        if (opts.out) {
          fs.writeFileSync(String(opts.out), r.body);
          return head + `\nbody → ${opts.out}`;
        }
        return head + (r.cut ? `  (first ${r.body.length}: --max N, or --out <file> for all of it)` : '') + '\n' + r.body;
      }
      if (op === 'downloads') {
        const l = r.downloads || [];
        if (!l.length) return 'no downloads yet in this browser';
        const size = (n) => n == null ? '' : n > 1e6 ? ` ${(n / 1e6).toFixed(1)} MB` : ` ${Math.round(n / 1e3)} kB`;
        return l.map((d) => `${d.state === 'completed' ? '✓' : d.state === 'canceled' ? '✗' : '…'} ${d.name}${size(d.bytes)}  ` +
          `${d.state}${d.ago != null ? ', ' + d.ago + ' s ago' : ''}${d.session ? ' · session ' + d.session : ''}` +
          (d.file ? `\n    ${d.file}` : '')).join('\n') + (r.waiting ? `\n(${r.waiting})` : '');
      }
      if (op === 'sessions') {
        if (!r.length) return 'no sessions';
        return r.map((s) => `${s.current ? '*' : ' '} ${s.session}${s.profile ? ' @' + s.profile : ''}${s.incognito ? ' (incognito)' : ''}  [${s.tab == null ? '—' : s.tab}]  ${s.title || ''}\n      ${s.url || ''}`).join('\n');
      }
      if (op === 'profiles') {
        if (!r.length) return 'no Chrome profile connected: open Chrome and check that Beam is enabled there';
        const dir = r.filter((p) => p.direct);
        const conn = r.filter((p) => !p.managed && !p.direct && p.connected !== false);
        const mng = r.filter((p) => p.managed);
        const off = r.filter((p) => !p.direct && p.connected === false);
        const out = conn.map((p) => `${p.default ? '*' : ' '} ${p.profile || '(unnamed)'}  #${p.id}  ${p.version ? 'v' + p.version : ''}` +
          (p.chrome ? `  (Chrome "${p.chrome}")` : '') + (p.sessions.length ? `  sessions: ${p.sessions.join(', ')}` : ''));
        if (dir.length) {
          out.unshift('your Chrome, direct (no extension needed; --profile <name>):',
            ...dir.map((p) => `${p.isDefault ? '*' : ' '} ${p.profile}` +
              (p.aliases && p.aliases.length ? ` = ${p.aliases.join(', ')}` : '') +
              `  (${p.chrome})${p.open ? ' · open' : ''}` +
              (p.sites && p.sites.length ? `  sites: ${p.sites.join(', ')}` : '') +
              (p.about ? `\n      use it for: ${p.about.replace(/\s+/g, ' ')}` : '') +
              (p.access === 'block' ? '  BLOCKED (the person does not want Beam here)' : p.access === 'ask' ? '  (asks the person first)' : '') +
              (p.guard === true ? '  (saves need approval)' : '') +
              (p.sessions && p.sessions.length ? `  sessions: ${p.sessions.join(', ')}` : '')),
            ...(dir.some((p) => p.isDefault) ? ['* default when no --profile is given and no site rule matches'] : []), '');
        }
        if (!conn.length && !dir.length) out.push('  no Chrome profile connected');
        if (mng.length) {
          out.push('', 'managed (driven by Beam, real input):');
          out.push(...mng.map((p) => `  ${p.profile}  ${p.state}${p.visible ? ' · visible' : ''}` +
            (p.access === 'block' ? '  BLOCKED' : p.access === 'ask' ? '  (asks first)' : '') +
            (p.sessions.length ? `  sessions: ${p.sessions.join(', ')}` : '') + (p.note ? `  — ${p.note}` : '') +
            (p.about ? `\n      use it for: ${p.about.replace(/\s+/g, ' ')}` : '')));
        }
        if (off.length) {
          out.push('', 'not connected (--profile <name> opens Chrome on it):');
          out.push(...off.map((p) => `  ${p.profile}  (${p.chrome})`));
        }
        if (conn.some((p) => !p.profile)) out.push('', 'name a profile in its Beam panel (the toolbar icon), or pass its #id');
        return out.join('\n').replace(/\n{3,}/g, '\n\n').trim();
      }
      if (op === 'managed' && Array.isArray(r)) {
        if (!r.length) return 'no managed profiles: `beam managed new <name>` creates one';
        return r.map((p) => `${p.profile}  ${p.state}${p.visible ? ' · visible' : ''}` +
          (p.sessions.length ? `  sessions: ${p.sessions.join(', ')}` : '') + (p.note ? `  — ${p.note}` : '')).join('\n');
      }
      if (op === 'chrome' && Array.isArray(r)) {
        return r.map((p) => `${p.name}  (${p.dir})${p.user ? '  ' + p.user : ''}`).join('\n') || 'no Chrome profiles found';
      }
      if (op === 'login') {
        return `${r.filled.join(' + ')} filled for ${r.account} on ${r.login}` + (r.submitted ? ' · submitted' : '') +
          (r.next ? '\n' + r.next : '');
      }
      if (op === 'fields') {
        const cut = (v) => {
          const s = String(v == null ? '' : v);
          return JSON.stringify(s.length > 200 ? s.slice(0, 200) + '…' : s) +
            (s.length > 200 ? `  (${s.length} characters: --json for the whole value)` : '');
        };
        return [`${r.count} fields · ${r.url}`, ''].concat(r.fields.map((f) =>
          `${f.ref} ${f.type}${f.required ? '*' : ''}${f.hidden ? ' (hidden)' : ''}  "${f.label}"` +
          `\n    name=${f.name || '—'}  sel=${f.selector}` +
          `\n    = ${f.secret ? (f.length ? `<hidden, ${f.length} chars>` : '""') : cut(f.value)}`)).concat(skippedLines(r)).join('\n');
      }
      if (op === 'frames') {
        return r.map((f) => `[${f.frame}]${f.injectable ? '' : ' (not injectable' + (f.error ? ': ' + f.error : '') + ')'} ${f.title || ''}\n     ${f.url}`).join('\n');
      }
      if (op === 'network' && r.request) {
        const q = r.request;
        const kv = (o) => Object.entries(o || {}).map(([k, v]) => `  ${k}: ${v}`);
        return [`#${q.n} ${q.method} ${q.url}`, `${q.error ? '✗ ' + q.error : q.status} · ${q.type}${q.mime ? ' · ' + q.mime : ''}${q.ms != null ? ' · ' + q.ms + 'ms' : ''}`,
          '', 'request headers:', ...kv(q.requestHeaders)]
          .concat(q.form ? ['', 'form:', ...kv(q.form)] : q.postData != null ? ['', 'body sent:', q.postData] : [])
          .concat(q.responseHeaders && Object.keys(q.responseHeaders).length ? ['', 'response headers:', ...kv(q.responseHeaders)] : [])
          .concat(q.body != null ? ['', 'response:', q.body] : []).join('\n');
      }
      if (op === 'network') {
        const head = `${r.count} of ${r.total} requests · tab ${r.tab}${r.cleared ? ' · cleared' : ''}` + (r.note ? '\n' + r.note : '');
        return [head, ''].concat(r.requests.map((q) => {
          const st = q.error ? '✗' : q.status == null ? '…' : String(q.status);
          const type = q.type === 'xmlhttprequest' ? 'xhr' : q.type === 'main_frame' ? 'doc' : q.type;
          const ms = q.ms == null ? '' : q.ms + 'ms';
          return `${q.n != null ? ('#' + q.n).padEnd(5) : ''}${st.padEnd(3)} ${q.method.padEnd(6)} ${type.padEnd(10)} ${ms.padStart(7)}${q.cache ? ' cache' : ''}  ${q.url}` +
            (q.error ? `\n    ${q.error}` : '');
        })).join('\n').trimEnd();
      }
      if (op === 'console') {
        const head = `${r.count} of ${r.total} messages · ${r.errors} errors · ${r.warnings} warnings${r.cleared ? ' · cleared' : ''}`;
        const sign = { error: '✗', warn: '!', info: 'i', log: '·', debug: '·', verbose: '·' };
        return [head, ''].concat(r.messages.map((m) => `${sign[m.level] || '·'} [${m.source}] ${m.text}${m.at ? '\n    ' + m.at : ''}`))
          .join('\n').trimEnd() + (r.total === 0 ? '\nlog on for this tab from now: act on the page, or `beam console --reload` to catch the page load' : '');
      }
      if (op === 'cookies' && r.beforeConsent) return renderAudit(r);
      if (op === 'cookies') {
        const lines = [`${r.cookies.length} cookies · ${r.url}`, ''].concat(r.cookies.map(cookieLine));
        if (r.storage) {
          for (const k of ['local', 'session']) {
            if (r.storage[k] && r.storage[k].length) {
              lines.push('', `${k}Storage (${r.storage.origin}):`);
              lines.push(...r.storage[k].map((x) => `  ${x.key}  ${x.size} chars${x.value != null ? '  = ' + x.value : ''}`));
            }
          }
        }
        return lines.join('\n');
      }
      if (op === 'state') {
        if (r.dialog) return [r.url || '', r.note].join('\n');
        return [`${r.title}`, `${r.url}`].concat((r.msgs || []).map((m) => `message: ${m}`), (r.invalid || []).map((m) => `invalid: ${m}`),
          (r.dialogs || []).map((m) => `dialog: ${m}`), (r.blockers || []).map((m) => `⚠ ${m} on the page`),
          r.fields ? ['', JSON.stringify(r.fields, null, 2)] : []).join('\n');
      }
      if (op === 'handoff') return `the person pressed Continua · now ${r.url || ''}${r.title ? '\n' + r.title : ''}`;
      if (op === 'viewport') {
        const off = r.asked && (r.width !== r.asked.width || (r.asked.height != null && r.height !== r.asked.height));
        return `viewport ${r.width}×${r.height}` + (r.zoom !== 1 ? ` · zoom ${r.zoom}` : '') +
          ` · window ${r.window.width}×${r.window.height}` +
          (!off ? '' : r.window.width === r.asked.width
            /* the window is right: the page has no <meta name=viewport>, so like a phone it lays out wider */
            ? `\nthe page has no mobile viewport tag: like a phone, it lays out ${r.width} px wide inside the ${r.asked.width} px screen`
            : `\nasked ${r.asked.width}${r.asked.height != null ? '×' + r.asked.height : ''}: Chrome would not size the window to it`);
      }
      if (op === 'drag') {
        return `dragged ${r.dragged} → ${r.to} · ${r.mode}` +
          (r.accepted === false ? '\nthe target did not accept the drop (it never cancelled dragover)' : '') +
          (r.note ? '\n' + r.note : '');
      }
      if (op === 'drop') {
        return `dropped ${r.dropped} on ${r.on}` +
          (r.accepted ? '' : '\nthe target did not accept it (no handler cancelled dragover or drop): try the zone itself, or the page body');
      }
      if (op === 'click' && r.x != null) return `clicked ${r.clicked} · ${r.x},${r.y}${r.trusted ? ' · real click' : ''}` +
        (r.layout === false ? '\nno layout on this tab — `beam open` it in Beam\'s window' : '') +
        (r.note ? '\n' + r.note : '');
      if (op === 'upload') return `${r.uploaded} · ${Math.round(r.bytes / 1024)} KB · ${r.type}`;
      if (op === 'do') {
        return r.steps.map((s) => `${s.error ? '✗' : '✓'} ${s.step} ${s.op}  ${s.error || JSON.stringify(s.result)}`).join('\n');
      }
      if (op === 'set' && r.dry) {
        const ch = r.changes.filter((c) => c.changed);
        return [`preview: ${ch.length} fields would change out of ${r.changes.length} resolved`, '']
          .concat(ch.map((c) => `~ ${c.label}\n    - ${JSON.stringify(c.from)}\n    + ${JSON.stringify(c.to)}`))
          .concat(r.errors.length ? ['', '✗ ' + r.errors.join('\n✗ ')] : []).join('\n');
      }
      if (op === 'set') {
        return `${r.filled} filled` + (r.errors.length ? '\n✗ ' + r.errors.join('\n✗ ') : '');
      }
      return JSON.stringify(r, null, 2);
    }

    function cookieLine(c) {
      return `${c.tracker ? '⚠' : ' '} ${c.party}  ${c.name}  ${c.domain}  ${c.expires}  ${c.size}b${c.flags ? '  ' + c.flags : ''}` +
        (c.value != null ? `  = ${c.value}` : '');
    }

    function renderAudit(r) {
      const b = r.beforeConsent;
      const out = [`cookie audit · ${r.url} · a fresh Incognito window, ${r.waited} ms per step`, '',
        `BEFORE CONSENT: ${b.cookies.length} cookies` + (b.trackers.length ? ` · ⚠ trackers: ${b.trackers.join(', ')}` : ' · no known trackers')];
      out.push(...b.cookies.map(cookieLine));
      const st = (x) => x ? ['local', 'session'].filter((k) => x[k] && x[k].length).map((k) => `  ${k}Storage: ${x[k].map((y) => y.key).join(', ')}`) : [];
      out.push(...st(b.storage));
      out.push('', `third-party hosts called: ${b.thirdPartyHosts.length ? b.thirdPartyHosts.join(', ') : 'none'}`);
      const g = (list) => list.map((h) => `  ${h.host}${h.path} ${h.tid}` + (h.gcs ? ` gcs=${h.gcs}` : '') +
        (h.consent ? ` (ad_storage ${h.consent.ad_storage}, analytics_storage ${h.consent.analytics_storage})` : '') + (h.gcd ? ` gcd=${h.gcd}` : ''));
      if (b.googleHits.length) out.push('Google hits:', ...g(b.googleHits));
      if (r.accept) {
        out.push('', r.accept.clicked ? `ACCEPT clicked: ${r.accept.text || r.accept.target}` : `ACCEPT: ${r.accept.note}`);
      }
      const a = r.afterConsent;
      if (a) {
        out.push(`AFTER CONSENT: ${a.addedCookies.length} cookies added`, ...a.addedCookies.map(cookieLine));
        out.push(`third-party hosts called after: ${a.thirdPartyHosts.length ? a.thirdPartyHosts.join(', ') : 'none'}`);
        if (a.googleHits.length) out.push('Google hits:', ...g(a.googleHits));
      }
      return out.join('\n');
    }

    /* what an action changed on the page (direct and managed modes) */
    function renderPick(p) {
      const n = '①②③④⑤⑥⑦⑧⑨⑩⑪⑫'[p.n - 1] || '(' + p.n + ')';
      let host = p.url;
      try { const u = new URL(p.url); host = u.host + u.pathname; } catch (e) {}
      const l = [`${n} ${p.what}  — ${host}${p.frame ? ' (inside a frame)' : ''}${p.ago != null ? ` · ${p.ago < 90 ? p.ago + ' s' : Math.round(p.ago / 60) + ' min'} ago` : ''}`];
      l.push(`   target: css=${p.selector}`);
      if (p.text) l.push(`   text: ${p.text}`);
      const st = Object.entries(p.style || {}).map(([k, v]) => `${k}: ${v}`).join('; ');
      if (st) l.push(`   style: ${st}`);
      if (p.ancestors && p.ancestors.length) l.push(`   inside: ${p.ancestors.join(' < ')}`);
      if (p.wp) {
        const w = [];
        if (p.wp.post) w.push('post ' + p.wp.post);
        if (p.wp.blocks) w.push('blocks ' + p.wp.blocks.join(' < '));
        if (p.wp.rest) w.push('rest ' + p.wp.rest);
        if (p.wp.edit) w.push('editor ' + p.wp.edit);
        l.push(`   wordpress: ${w.join(' · ') || 'yes'}`);
      }
      if (p.html) l.push(`   html: ${p.html.replace(/\s+/g, ' ')}`);
      return l.join('\n');
    }

    const MODES = {
      auto: 'how to change things (the person\'s setting: auto): on WordPress content prefer `beam fetch` + REST — GET <rest>?context=edit, edit content.raw, POST it back — no editor to open; else work in the page. Then `beam reload` so they see it.',
      background: 'how to change things (the person\'s setting: behind the scenes): through the site\'s API with `beam fetch` (WordPress: GET <rest>?context=edit, edit content.raw, POST it back), without opening editors; then `beam reload` their tab so they see it.',
      visual: 'how to change things (the person\'s setting: visual): in the page or the site\'s editor, step by step, where the person can watch — no API calls.'
    };

    function renderEffect(e) {
      if (!e) return '';
      if (e.nothing) return '→ nothing visible changed';
      const out = [];
      const q = (v) => JSON.stringify(v);
      if (e.url) out.push(`→ page: ${e.url.to}`);
      if (e.title && !e.url) out.push(`→ title: ${e.title.to}`);
      else if (e.title) out.push(`  title: ${e.title.to}`);
      for (const m of e.messages || []) out.push(`→ message: ${m}`);
      for (const m of e.invalid || []) out.push(`→ invalid: ${m}`);
      for (const d of e.dialogs || []) out.push(`→ dialog open: ${d}`);
      for (const d of e.dialogsClosed || []) out.push(`→ dialog closed: ${d}`);
      const f = e.fields || [];
      for (const x of f.slice(0, 12)) out.push(`→ ${x.field}: ${q(x.from)} → ${q(x.to)}`);
      if (f.length > 12) out.push(`→ … ${f.length - 12} more fields changed`);
      if (e.newFields && e.newFields.length) out.push(`→ new fields: ${e.newFields.join(', ')}`);
      if (e.messagesGone && e.messagesGone.length) out.push(`→ gone: ${e.messagesGone.join(' | ')}`);
      for (const r of e.requests || []) out.push(`→ #${r.n} ${r.method} ${r.status == null ? (r.error || '…') : r.status} ${r.url}`);
      for (const d of e.downloads || []) {
        out.push(`→ download: ${d.name} ${d.state === 'completed' ? '→ ' + (d.file || 'done') : '(' + d.state + ': `beam downloads --wait` for the file)'}`);
      }
      if (e.blocked) out.push(`⚠ ${e.blocked.join(' + ')} on the page: if only the person can get past it, \`beam handoff "<what to do>"\``);
      return out.join('\n');
    }

    /* ----------------------------------------------------------------- run */

    /* The extension, copied where an update does not move it: a plugin or npm
       update installs into a new folder, and Chrome drops an unpacked extension
       whose folder has gone. */
    function copyExtension() {
      const src = path.join(__dirname, '..', 'extension');
      const dest = path.join(HOME, 'extension');
      if (fs.existsSync(path.join(dest, 'manifest.json'))) fs.rmSync(dest, { recursive: true, force: true });
      fs.cpSync(src, dest, { recursive: true });
      __out(`extension ${VERSION} copied to ${dest}

    Once, in Chrome:
      1. open chrome://extensions
      2. turn on Developer mode
      3. Load unpacked → ${dest}

    After an update: beam extension && beam reloadext`);
    }

    await (async () => {
      if (op === 'extension') { copyExtension(); return; }

      if (op === 'server') {
        const h = await health();
        if (opts.stop) {
          if (h && h.pid) process.kill(h.pid);
          __out(h && h.pid ? 'server stopped' : 'not running');
          return;
        }
        if (h && !h.unauthorized) { __out(JSON.stringify(h, null, 2)); return; }
        await ensureServer();
        __out(JSON.stringify(await health(), null, 2));
        return;
      }

      /* SessionEnd hook: the chat id comes on stdin. A hub that is not running has
         no window to close, so it is not started, and nothing here fails the hook. */
      if (op === 'end' && opts.hook) {
        try {
          const h = await health();
          if (!h || h.unauthorized) return;
          const input = JSON.parse(fs.readFileSync(0, 'utf8') || '{}');
          const session = sessionOf(undefined, { CLAUDE_CODE_SESSION_ID: input.session_id || '' });
          if (session === 'default') return;
          await fetch(BASE + '/cmd', {
            method: 'POST',
            headers: { 'content-type': 'application/json', 'x-beam-token': token() },
            body: JSON.stringify({ op: 'end', session }),
            signal: AbortSignal.timeout(5000)
          });
        } catch (e) {}
        return;
      }

      if (!(await ensureServer())) {
        __err('cannot start the local hub (' + SERVER + ')');
        (() => { throw new Exit(1); })();
      }

      let cmd;
      try { cmd = build(); }
      catch (e) { __err('invalid arguments: ' + e.message); (() => { throw new Exit(1); })(); }

      const res = await fetch(BASE + '/cmd', {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-beam-token': token() },
        body: JSON.stringify(cmd)
      }).then((r) => r.json());

      if (!res.ok) { __err('✗ ' + res.error); (() => { throw new Exit(2); })(); }

      if (op === 'shot' && res.result && res.result.dataUrl) {
        const out = opts.out || path.join(os.tmpdir(), `beam-shot-${Date.now()}.jpg`);
        const b64 = res.result.dataUrl.replace(/^data:[^,]+,/, '');
        fs.writeFileSync(out, Buffer.from(b64, 'base64'));
        if (opts.json) {
          __out(JSON.stringify(Object.assign({}, res.result, { dataUrl: undefined, file: out }), null, 2));
          return;
        }
        __out(out);
        /* the legend of the labels drawn on the picture */
        if (res.result.outline != null) {
          __out(`${res.result.marked} marked on screen · ${res.result.elements} elements\n\n${res.result.outline}`);
        }
        return;
      }

      const effect = !opts.json && res.result && typeof res.result === 'object' ? res.result.effect : null;
      if (effect) {
        delete res.result.effect;
        /* an action wrapped because it answered no object */
        const inner = Object.keys(res.result).length === 1 && 'result' in res.result ? res.result.result : res.result;
        __out([render(op, inner), renderEffect(effect)].filter(Boolean).join('\n'));
        return;
      }
      __out(render(op, res.result));
    })();
    return 0;
  } catch (e) {
    if (e instanceof Exit) return e.code;
    __err(String(e && e.message || e));
    return 1;
  }
}

/* the short form of a step: {"click":"text=Salva"}, {"fill":["label=Nome","Anna"]},
   {"wait":{"text":"Salvato"}}, {"press":"Enter"} — the same as {"op":…} */
function shortStep(x) {
  if (!x || typeof x !== 'object' || x.op) return x;
  const keys = Object.keys(x);
  const op = keys.find((k) => ['click', 'hover', 'fill', 'select', 'check', 'press', 'wait', 'scroll', 'set', 'upload', 'drag', 'nav'].includes(k));
  if (!op) return x;
  const v = x[op];
  const rest = Object.assign({}, x); delete rest[op];
  let step;
  if (Array.isArray(v)) {
    step = op === 'press' ? { key: v[0], target: v[1] } : op === 'drag' ? { target: v[0], to: v[1] } : { target: v[0], value: v[1] };
  } else if (v && typeof v === 'object') step = op === 'set' ? { map: v } : v;
  else step = op === 'press' ? { key: v } : op === 'wait' ? { sel: v } : op === 'scroll' ? { sel: v } : op === 'nav' ? { url: v } : { target: v };
  return Object.assign({ op }, step, rest);
}

module.exports = { main, VERSION };
