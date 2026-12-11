# Beam

Chrome control for CLI agents, **as text**. Beam reads a page's structure and
acts on the DOM — no screenshots to decode, no debugging protocol, no separate
profile. It works in your own Chrome, in the session you are already logged
into.

<p align="center">
  <img src="docs/hero.gif" width="920" alt="An agent issues beam snap and beam set against a bound Chrome tab. The page comes back as text — no screenshot, one round trip, the session you are already in.">
</p>

```
agent / you ──► beam (CLI) ──► local hub :8777 ──► extension ──► page
        compact text ◄──────────────────────────────────────── DOM
```

A WordPress admin screen comes back as ~40 lines of text instead of a
screenshot:

```
$ beam snap
Edit page · WP
https://example.com/wp-admin/post.php?post=1420&action=edit
9 elements

h1 Edit page
@0 input:text "Title" = "Woven roots" #title
@1 input:text "Kicker" = "New collection 2026"
@2 textarea "Description" = "There is a moment…" *
@3 select "Status" = "Published" {Draft|Published}
@4 input:checkbox "Active" = "off"
@6 editable "Notes" = "rich text" #rich
@7 link "All pages" -> /wp-admin/edit.php
@8 button "Update" #publish
```

Then you write to it in one round trip:

```bash
beam set '{"label=Kicker":"New collection 2026","name=acf[field_bb]":"Woven roots"}'
```

It was built to be driven by [Claude Code](https://claude.com/claude-code) — the
repo ships two skills — but the CLI is plain Node and works on its own.

## Install

Two parts: the CLI (with the two skills), and the Chrome extension.

### As a Claude Code plugin

```bash
claude plugin marketplace add darksns/beam
claude plugin install beam-chrome@beam
```

or, inside a session: `/plugin install beam-chrome --marketplace darksns/beam`.

The plugin puts `beam`, `beam-mdconv` and `beam-mcp` on the PATH of Claude's shell and
loads the skills as `beam-chrome:beam` and `beam-chrome:web-publish`. It works
in Claude Code only: it needs a local shell, Node 18+ and Chrome. For a
client without a shell (the Claude desktop app, Cursor, VS Code…) there is
the [MCP server](#mcp-server). Updates: `claude plugin update beam-chrome@beam`.

Then the extension (below). In the plugin's shell, `beam extension` copies it
to `~/.beam/extension`: load that folder.

### From npm, or from a clone

```bash
npm install -g beam-chrome
bash "$(npm root -g)/beam-chrome/install.sh"
```

or

```bash
git clone https://github.com/darksns/beam.git
cd beam
bash install.sh
```

The installer prints the path of the `extension/` folder to load.

Use **one** of the two ways: with both, the two skills show up twice.

### The extension

Once, in Chrome:

1. open `chrome://extensions`
2. turn on **Developer mode**
3. **Load unpacked** → the `extension/` folder (or `~/.beam/extension`, after
   `beam extension`)

Check it: `beam tabs`.

An update moves the plugin to a new folder, and Chrome drops an unpacked
extension whose folder has gone: that is why `beam extension` copies it to a
place that stays put. After an update, `beam extension && beam reloadext`. If
the CLI says the running hub is an older version, `beam server --stop`: the next
command starts the new one.

Load **one** copy of the extension per Chrome profile. Two copies in the same
profile (a leftover folder and this repo) show up in `beam profiles` as two
profiles: disable the leftover in `chrome://extensions`.

### Chrome profiles

Install Beam in every Chrome profile it should drive, and give each one a name
in its panel (the **profile** field). The hub keeps one connection per profile:

```bash
beam profiles                         # * marks where commands go when none is named
beam open https://example.com --profile work
beam snap                             # the session stays in "work" until `beam end`
BEAM_PROFILE=home beam tabs           # or pick it for a whole terminal
```

`--profile` takes the name from the panel (any case) or the `#id` that
`beam profiles` prints for an unnamed profile. With no profile named, a command
goes to the profile its session was last sent to with one, else to the profile
that connected first. `beam sessions` lists the sessions of every profile. Beam
cannot open a profile that is not running: open Chrome on it first.

The installer links `beam`, `beam-mdconv` and `beam-mcp` into `~/.local/bin`, creates
`~/.beam/` (hub token and site adapters) and, if Claude Code is installed, links
the two skills into `~/.claude/skills/`. The hub starts by itself on every
command. The toolbar icon opens a panel with the connection state, an editable
hub port, the profile name, the version, the **network log** switch, the sessions, a debug dump,
and two buttons: **Reconnect** and **Release tab**. A red `!` on the icon means the connection dropped.

Requires Node 18+ and Chrome (or any Chromium with MV3 extensions).

## Use

```bash
beam open https://example.com/wp-admin/post.php?post=1420&action=edit
beam snap
beam fields --json
beam set --dry @payload.json     # preview the diff
beam set @payload.json
```

`open` works in a separate Chrome window that stays unfocused, and reuses one
tab. `beam focus` brings that window forward. A Claude Code chat and a Cursor
chat each get their own window, from the chat id those tools already export.
`BEAM_SESSION` (or `--session`) picks a name instead: the same name shares a
window and tab, and will not take a tab another session owns. A terminal with
no chat id and no name shares the session `default`.

A session window does not pile up: after 10 minutes without commands Beam
closes the tab it opened (and the window, when nothing else is in it), and the
next `open` makes a new one. The window you last focused is left alone. The
Claude Code plugin also runs `beam end` when a chat ends, through a
`SessionEnd` hook. Installed from npm, add it to `~/.claude/settings.json`
yourself:

```json
{ "hooks": { "SessionEnd": [{ "hooks": [{ "type": "command", "command": "beam end --hook" }] }] } }
```

`beam open --incognito <url>` puts the session in an Incognito window: no
cookies or logins from your profile, nothing left behind when it closes. The
session stays Incognito until `beam end` (or the idle close). Chrome lets an
extension in only after you turn on **Allow in Incognito** in Beam's
Details page on `chrome://extensions`; until then the command says so and opens
nothing. Every Incognito window shares one cookie jar, so two Incognito sessions
(and your own Incognito windows) see each other's logins.

Read: `snap` · `outline` · `fields` · `text` · `html` · `info` · `ping` · `tabs` · `frames` · `sessions` · `profiles` · `network`
Act: `open` · `end` · `focus` · `nav` · `reload` · `back` · `forward` · `close` · `use` · `click` · `hover` · `fill` · `select` · `check` · `press` · `upload` ·
`drop` · `drag` · `set` · `do` · `wait` · `scroll` · `shot` · `viewport`

Targets are `@12` (a ref from the last snap), `@3:12` (ref 12 inside frame 3),
`css=.klass`, `text=Update`, `label=Title`, `name=post_title`, `title=Heading Settings`,
`xy=120,40` (a viewport point).

### Drag & drop

```bash
beam drag "css=#items li:nth-child(4)" "css=#items li:nth-child(1)"   # reorder
beam drag "css=.menu-item-handle" "css=#menu-item-12" --at 40,30      # a point inside the target
beam drop "css=.dropzone" ./photo.jpg https://example.com/doc.pdf     # files from disk or a url
```

`drag` speaks both families a page can use: HTML5 drag events (SortableJS,
Gutenberg, `draggable=true`) and pointer-driven sorting (jQuery UI — the
WordPress menu editor, ACF repeaters — dnd-kit, react-beautiful-dnd). `auto`
presses on the source first and picks HTML5 if it is, or becomes, draggable;
`--mode html5|mouse` forces one. It reports when nothing accepted the drop.
`drop` builds the files (or `--text`) into a DataTransfer and drops them the way
a desktop drag does: for dropzones with no `input[type=file]`. `upload` takes a
local path too.

### Visual pages

Text first, still — but a canvas, a chart or a builder layout has no DOM to
read, so:

- `beam snap --boxes` adds `[x,y wxh]` to every line and lists `canvas`, `svg`,
  `img`, `video` and `iframe` surfaces: a layout reads as text.
- `beam click <target> --at x,y` clicks a point inside an element, with real
  coordinates (a bar of a chart, a spot on a map); `xy=X,Y` targets whatever
  is drawn at a viewport point.
- `beam shot <target>` crops the screenshot to one element.
- `beam shot --marks` draws the `@n` ref of every visible control on the
  screenshot and prints the legend: what the agent sees is something it can
  click. Both come at CSS size (`--hires` for device pixels).

The WordPress editor lives in a frame. `beam frames` lists them, `beam snap --frame all` reads every one, and `--frame <id>` writes into one.

Markdown for a CMS field goes through the converter: `beam-mdconv post.md --format gutenberg|html|text [--json]`.

### MCP server

`beam-mcp` serves the same commands over MCP (stdio), for clients that have no
shell. In the Claude desktop app, `claude_desktop_config.json`:

```json
{ "mcpServers": { "beam": { "command": "beam-mcp" } } }
```

(an absolute path if the app does not see `~/.local/bin`; Cursor and VS Code
take the same `command`). Tools: `beam_open`, `beam_nav`, `beam_here`,
`beam_snap`, `beam_fields`, `beam_text`, `beam_html`, `beam_outline`,
`beam_set`, `beam_do`, `beam_click`, `beam_fill`, `beam_press`, `beam_select`,
`beam_check`, `beam_hover`, `beam_wait`, `beam_scroll`, `beam_tabs`,
`beam_viewport`, `beam_fetch`, `beam_state`, `beam_console`, `beam_network`,
`beam_cookies`, `beam_handoff`, `beam_shot` (returns the image) and
`beam_command` for every other command. It runs the
CLI underneath, so the hub, the token and every guard are the same; calls run
one at a time, in order; the setup commands (`server`, `extension`,
`reloadext`) are not exposed; and it sends the working rules (ask before
saving, never type credentials) as MCP instructions. Its window is the session
`mcp` (`BEAM_SESSION` renames it). claude.ai in a browser cannot reach a server
on your machine: that needs the desktop app.

`beam help` has the full list; `skills/beam/SKILL.md` is the reference an agent
reads, and `skills/web-publish/` covers content work inside a CMS.

## Mac app (hub, dashboard, managed profiles)

`app/` is a macOS app (SwiftUI, menu bar + window) that runs the hub and
watches it. Build and install it with the Command Line Tools, no Xcode:

```bash
bash app/build.sh        # → /Applications/Beam.app
```

- **Hub**: the app carries its own copy of Beam and keeps the hub running
  (it stays up when the app quits, as when the CLI starts it).
- **Direct mode, no extension**: turn on remote debugging once in
  `chrome://inspect/#remote-debugging` (Chrome 144+). The hub then drives your
  own Chrome over DevTools — every profile, your logins, real clicks and keys,
  dialogs, network log, background screenshots. Chrome asks "Allow?" once per
  Chrome or hub start (there is never more than one question up: commands
  wait on it, and after a refusal Beam asks again only from Collega ora or
  when Chrome restarts), and shows its "controlled by automated software" bar
  while connected. Each session's tab is kept in `~/.beam/direct-sessions.json`,
  so after a reconnection it goes on in the same tab. A profile is told apart by opening a marker page of the
  hub in it; `profileMap` gives Beam names to Chrome profiles.
- **Chats**: write to Claude from the app, as many chats as you like, each a
  tab in the sidebar (⌘N new, ⌘⇧] / ⌘⇧[ next / previous, ⌘⇧W close) with its
  own Chrome profile and window (`BEAM_SESSION`). Each message runs
  `claude -p` (Claude Code, headless, with this plugin); the answer streams
  in, and the browser steps fold into one line ("4 passi nel browser") that
  opens on a click. Reference photos go with a message: the paperclip, drag them onto the
  chat, or ⌘V (a screenshot too); they are copied to `~/.beam/lavoro/allegati`
  and Claude looks at them before answering; files and folders dropped in
  become their paths, as in Claude Code. Claude starts from the home folder
  (or the folder picked for the chat), so it has the same memory, CLAUDE.md,
  skills and MCP servers as in the Terminal, in auto mode: reading, searching,
  read-only shell commands and local edits run on their own; what is still
  risky (a `git push`, a POST, `~/.zshrc`) becomes an Allow / Refuse card in the
  chat (`--permission-prompt-tool` → `beam_permit` → the hub); with the app
  closed it is refused. Give Beam Full Disk Access once, or macOS asks folder
  by folder (Photos, Music, Documents…). A change the person asks for is
  already consented: Claude saves it without asking again. A notification and the Dock badge say when a chat has
  answered. Esc stops the answer, ⌘1…⌘9 switch chats, right click renames.
  **Projects** group chats: a code folder, a Chrome profile, sites and notes
  for Claude; a new chat in a project starts there. **Terminal bridge**:
  continue here a conversation opened with `claude` in the Terminal, or open
  a Beam chat in the Terminal (`claude --resume`, same folder, same Chrome
  window); coming back, the messages written there show up in Beam. Each chat keeps
  its own Claude Code running (`--input-format stream-json`), started as soon
  as the chat is opened, so a message gets its first word in about a second
  instead of three; at most four stay on, idle ones turn off after 20 minutes.
  The answer streams in as it is written; a message typed while Claude works
  reaches it at its next step, as in the Terminal; Stop interrupts without
  closing it; model and effort per chat; a context ring with
  Compact (`/compact`). Each profile can have a description ("use it for…",
  `profileNotes` in config.json): Claude reads it to pick the profile, also
  from the Terminal in `beam profiles`.
  Chats survive a restart (`~/.beam/chats.json`). The sidebar
  shows which chat is working, waiting for you, or has answered. Also from
  the menu bar.
- **Overview**: what Claude is doing or waiting for, the chats, the open
  Chrome windows with their last picture, profiles, the rules (approvals,
  ⌥click, how changes are made) as switches, today's actions, errors and
  downloads.
- **Stop**: one button (window, menu bar, or ⌃⌥⌘P from any app) pauses Beam:
  every command that would touch a page is refused, pending approvals too,
  until you resume.
- **Profiles** as cards — Google account picture, colour, open or not,
  default — and per profile: Claude **free / asks first / blocked**, approvals
  before saving (always / never / as the global switch), the **sites** that
  open there, other names. Your Chrome profiles (connected or not: `--profile <name>`
  opens Chrome on one by itself), and **managed profiles** — Chrome instances
  Beam starts with their own user-data-dir and drives over DevTools, headless,
  with real clicks and keys, dialogs and downloads, no extension. Log in to
  one once with **Login…**, then **Done**.
- **Sessions** of every agent, with Show / Close; the **timeline** of
  every command (targets and urls, never typed values) with a small picture
  of the page after each action (in memory, the last 150; `thumbs: false`
  turns it off) and finished downloads with their file.
- **Point, then ask** (direct mode): ⌥click elements in your Chrome — they get
  numbered marks — and say "questo" to Claude. `beam here` binds to the tab you
  were using, with what you picked (selector, style, html, WordPress post, blocks
  and REST path); `beam picked` lists them. The app shows them above the chat.
- **Behind the scenes**: `beam fetch <path>` calls the open page's own site with
  your login (WordPress REST nonce added), so a block can change without opening
  Gutenberg; writes wait for approval. In the app: changes **auto / visual /
  behind the scenes** (`workMode`).
- **Downloads** (direct and managed): an action that starts one says
  `→ download: <name>`; `beam downloads --wait` gives the file's path.
- **Approvals**: with "Ask before saving" on, a click on Save / Update /
  Publish / Send / Delete / Pay waits for you, in the window, the menu bar or
  the notification.
- **Credentials** in the macOS Keychain for `beam login`: the password goes
  from the Keychain to the page, never to the agent, and only to the site it
  was saved for.

Settings live in `~/.beam/config.json` (the hub reads it too):
`direct` (default on), `defaultProfile`, `guard`, `approvalTimeout`, `autoLaunch`, `profileMap`
(`{"michele": "Profile 1"}` when a Beam panel name differs from the Chrome
profile's), `sites` (`{"search.google.com": "Profile 1"}`), `access`
(`{"Profile 3": "block", "managed:seo": "ask"}`), `profileGuard`
(`{"Default": true}`), `thumbs`, `picker` (⌥click, default on), `workMode`, `nodePath`. Managed profiles need Node 22+.

## How it is built

| piece | file | job |
|---|---|---|
| CLI | `bin/beam` | builds the command, sends it over HTTP, formats the answer |
| converter | `bin/beam-mdconv` | Markdown → Gutenberg blocks / HTML / text |
| MCP server | `bin/beam-mcp` | stdio MCP, a thin adapter that runs `bin/beam` |
| hub | `server/server.js` | HTTP for the CLI, WebSocket for Chrome. 127.0.0.1 only, executes nothing |
| direct mode | `server/direct.js` | the person's own Chrome over DevTools, every profile, no extension |
| managed profiles | `server/managed.js` | starts Chrome on its own profile and drives it over DevTools with the same agent |
| Chrome profiles | `server/chrome.js` | reads Chrome's Local State, opens a profile |
| Mac app | `app/main.swift` · `app/ProfilesUI.swift` · `app/Chat.swift` · `app/build.sh` | dashboard, chat, profiles and permissions, approvals, Keychain credentials |
| service worker | `extension/background.js` | holds the socket, manages tabs, injects the agent |
| agent | `extension/agent.js` | lives in the isolated world: reads the structure, acts on the DOM |
| page shim | `extension/shim.js` | MAIN world: TinyMCE / jQuery / Select2, reached from the agent via the DOM |
| panel | `extension/popup.html` · `popup.js` | connection state and quick commands |

The agent exposes a **closed** set of operations (snap, outline, fields, text,
html, click, hover, fill, set, select, check, press, scroll, wait, upload, drag,
drop, rect, marks, do). There is
no path to running arbitrary code in the page.

**Adapters** in `~/.beam/adapters/<host>.json` are notes on how a given
backoffice is driven; the `web-publish` skill uses them so the same panel is
never explored twice. `examples/adapters/` has a commented one.

## Why it is fast

- One `snap` of an admin screen is ~40 lines of text instead of an image.
- `set` and `do` perform dozens of operations in a single round trip.
- `@n` refs avoid repeating long selectors.

## What it runs and touches

- **Processes**: the `beam` CLI (Node) and the hub (`server/server.js`), which
  the CLI starts detached on the first command and leaves running. `beam server
  --stop` stops it.
  With managed profiles the hub also starts Chrome (headless) on
  `~/.beam/managed/<name>`, closed after 10 minutes without commands;
  `--profile <name>` on a Chrome profile that is not open runs `open` on
  Chrome; `beam login` reads the Keychain with `/usr/bin/security`.
- **Network**: the hub listens on `127.0.0.1:8777` (`BEAM_PORT` changes it) and
  talks only to the CLI and the extension. The one outbound fetch is `upload`,
  which downloads the URL you give it to put the file into a page. No telemetry.
- **Files**: `~/.beam/token` (the hub token, 0600), `~/.beam/adapters/` (site
  notes the `web-publish` skill writes), `~/.beam/extension/` (after `beam
  extension`), screenshots from `shot` (the system temp folder, or `--out`)
  and the `@payload.json` files you pass in.
  `install.sh` also links into `~/.local/bin` and `~/.claude/skills/`.
- **Browser**: the extension acts only in the tab bound to a session, and only
  with the closed set of operations listed above.
- **Where your data goes**: what Beam reads from a page comes back only to the
  local CLI. What it types into a page goes to that page's own site when the
  form is saved or submitted: the sites you point it at, in your session. The
  skills ask before saving, publishing or submitting anything.

## Security

Beam drives a browser that is logged into your accounts, so the doors are shut
by default — see [SECURITY.md](SECURITY.md) for the details and
[PRIVACY.md](PRIVACY.md) for what stays on the machine.

- The hub binds to `127.0.0.1`, executes nothing, and relays messages only.
- `/cmd` requires the token in `~/.beam/token` (0600, generated on first run)
  and refuses any request carrying browser fetch metadata: **a web page cannot
  drive your browser through this port.**
- The WebSocket only accepts an `Origin` of `chrome-extension://…`; set
  `BEAM_EXTENSION_ID` to pin one specific extension. Each Chrome profile keeps
  its own socket, keyed by a random id the extension stores in that profile; a
  reconnect with the same id replaces the old socket.
- The hub pings the extension every 15s and drops a socket that stops
  answering, so a dead service worker fails the next command immediately
  instead of making it wait out its timeout.
- Beam refuses to write if the bound tab was moved elsewhere by the person: it
  reports first, `--force` second.
- The extension asks for `<all_urls>`, like any automation extension. To narrow
  it, list only the domains you need in `host_permissions`.
- `webRequest`, which `beam network` needs, is optional: it is off until you
  press **Enable network log** in the panel, and the same button takes it back.
- Saving, publishing and submitting forms stay actions an agent asks about
  first: that rule is written into both skills.
- Password fields are write-only: `snap`, `fields`, `html` and `set --dry`
  report `<hidden, N chars>` instead of the value, so a password never reaches
  the agent's context.

## Test

```bash
npm install     # jsdom, for the agent tests
npm test
```

`test/agent.test.js` runs the agent against a simulated ACF DOM:
snap, fields, fill by label/name/ref, select, check, contenteditable, bulk and
`--dry` set, input/change events, frame-prefixed refs, the style fallback when a
tab has no layout, outline, `do` sequences, `wait`, escaped `cssPath`, TinyMCE
and jQuery through the page shim, hover on a Beaver-style wrench, and `title=`
on a control that is still hidden.
`test/hub.test.js` starts a real hub, pretends to be the extension, and checks
the handshake, WebSocket framing up to 200 KB payloads, that an unauthorized
or page-originated request is refused, that two Chrome profiles stay connected
and commands reach the one they name (by name, by id, by session), that a
worker restart replaces only its own socket, and that a silent socket is
dropped instead of timing out.
`test/incognito.test.js` checks that `open --incognito` opens an Incognito
window, keeps the session Incognito until `end`, and opens nothing when Chrome
has not let Beam into Incognito.

## Contributing

Issues, site adapters and pull requests are welcome — start from
[CONTRIBUTING.md](CONTRIBUTING.md). Questions and ideas go in
[Discussions](https://github.com/darksns/beam/discussions).

## License

MIT — see [LICENSE](LICENSE).
