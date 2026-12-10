// Beam — "Chiedi": scrivere a Claude dall'app, scegliendo il profilo.
//
// Ogni messaggio avvia `claude -p` (Claude Code senza terminale) con il
// plugin Beam: risponde in streaming, i passi nel browser compaiono come
// righe, e il messaggio dopo continua la stessa conversazione (--resume).
// La finestra di Chrome è una per chat (BEAM_SESSION), nel profilo scelto.
// In modalità "Comando beam" la riga va dritta alla CLI `beam`.

import SwiftUI
import AppKit

@MainActor
final class ChatStore: ObservableObject {
    static let shared = ChatStore()

    enum Mode: String, CaseIterable, Identifiable { case claude = "Claude", beam = "Comando beam"; var id: String { rawValue } }
    enum Kind { case user, assistant, tool, info, error, output }
    struct Item: Identifiable {
        let id = UUID()
        var kind: Kind
        var text: String
        var detail: String?
        var ok = true
        var toolId: String?
    }

    @Published var items: [Item] = []
    @Published var running = false
    @Published var status = ""
    @Published var profile = ""            // BeamProfile.beamName
    @Published var mode: Mode = .claude
    @Published var claudeSession: String?
    @Published var beamSession = ChatStore.newSessionName()

    private var proc: Process?
    private var buffer = Data()
    private var stderr = ""
    private var gotResult = false
    private var started = Date()

    static func newSessionName() -> String { "app-" + String(UUID().uuidString.prefix(6)).lowercased() }

    var store: Store { Store.shared }
    var target: BeamProfile? { store.profile(profile) }

    // MARK: invio

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !running else { return }
        if profile.isEmpty, let d = store.defaultTarget { profile = d.beamName }
        switch mode {
        case .claude: askClaude(text)
        case .beam: runBeam(text)
        }
    }

    func stop() {
        proc?.terminate()
        status = "fermato"
    }

    /* a new conversation, and the old chat's Chrome window closed */
    func reset() {
        stop()
        let old = beamSession
        if store.sessions.contains(where: { $0.session == old }) {
            Task { await store.run("chat-end", ["op": "end", "session": old]) }
        }
        items = []
        claudeSession = nil
        beamSession = ChatStore.newSessionName()
        status = ""
    }

    private var env: [String: String] {
        var e = ProcessInfo.processInfo.environment
        e["BEAM_SESSION"] = beamSession
        if !profile.isEmpty { e["BEAM_PROFILE"] = profile }
        /* launched from a Claude Code terminal, the app would otherwise look nested */
        e.removeValue(forKey: "CLAUDECODE")
        return e
    }

    private func systemNote() -> String {
        let p = target
        let name = p?.name ?? profile
        let picks = store.picks
        let pointed = picks.isEmpty
            ? "Se la persona dice «questo» o «qui», parla della scheda che ha davanti nel suo Chrome: chiama beam_here per primo."
            : "La persona ha indicato con ⌥clic \(picks.count == 1 ? "un elemento" : "\(picks.count) elementi") nel suo Chrome (" +
              picks.map { "\($0.n). \($0.what) su \($0.host)" }.joined(separator: "; ") +
              "): quando dice «questo» intende quelli. Chiama beam_here per primo: lavori nella sua scheda e hai selettore, stile, html e dati WordPress."
        let mode: String
        switch store.workMode {
        case "visual": mode = "La persona vuole le modifiche in modo visivo: nella pagina o nell'editor del sito, passo per passo, niente chiamate API."
        case "background": mode = "La persona vuole le modifiche dietro le quinte: tramite l'API del sito con beam_fetch (WordPress REST: GET ?context=edit, modifica content.raw, POST), senza aprire editor; poi ricarica la sua scheda perché veda il risultato."
        default: mode = "Per i contenuti WordPress preferisci beam_fetch con la REST API (più veloce, nessun editor da aprire), poi ricarica la scheda; altrimenti lavora nella pagina."
        }
        return """
        Stai rispondendo dall'app Beam per Mac: chi scrive vede solo le tue risposte di testo e le righe \
        dei comandi Beam, non un terminale. Rispondi in italiano, breve e concreto.
        Per il browser usa Beam nel profilo Chrome «\(name)»: passa profile: "\(profile)" alla prima \
        beam_open (con la CLI: --profile "\(profile)"), salvo che la persona chieda un altro profilo. \
        La finestra di questa chat è la sessione Beam "\(beamSession)".
        Prima di salvare, pubblicare, inviare o eliminare qualcosa, fermati e chiedi conferma nella \
        risposta: la persona risponde con il messaggio successivo.
        \(pointed)
        \(mode)
        Per i file di lavoro (es. il contenuto di una pagina da modificare: beam_fetch out) usa solo la cartella ~/.beam/lavoro.
        """
    }

    private func askClaude(_ text: String) {
        items.append(Item(kind: .user, text: text))
        var args = ["-p", "--output-format", "stream-json", "--verbose",
                    "--allowedTools", "mcp__plugin_beam-chrome_beam,Bash(beam:*),Read,Glob,Grep,Write(~/.beam/lavoro/**),Edit(~/.beam/lavoro/**)",
                    "--append-system-prompt", systemNote()]
        if let s = claudeSession { args += ["--resume", s] }
        gotResult = false
        status = "Claude sta leggendo…"
        launch("claude", args, stdin: text, onLine: { [weak self] line in self?.claudeLine(line) }) { [weak self] code in
            guard let self else { return }
            if !self.gotResult {
                if code == 127 || self.stderr.contains("command not found") {
                    self.items.append(Item(kind: .error, text: "Claude Code non trovato: installalo o controlla che `claude` funzioni nel Terminale."))
                } else if code != 0 && code != 15 {
                    self.items.append(Item(kind: .error, text: "Claude si è fermato (codice \(code)).",
                                           detail: String(self.stderr.suffix(600)).trimmingCharacters(in: .whitespacesAndNewlines)))
                } else if code == 15 {
                    self.items.append(Item(kind: .info, text: "Fermato da te."))
                }
            }
        }
    }

    private func runBeam(_ line: String) {
        items.append(Item(kind: .user, text: "beam " + line))
        status = "beam " + line
        var out = ""
        launch("beam " + line, [], stdin: nil, raw: true, onLine: { l in out += l + "\n" }) { [weak self] code in
            guard let self else { return }
            let text = (out + self.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            self.items.append(Item(kind: .output, text: text.isEmpty ? "(nessun output)" : text, ok: code == 0))
        }
    }

    // MARK: processo

    /* through a login shell, so `claude` and `beam` are found as in Terminal;
       `raw`: the line is a shell command the person typed themselves */
    private func launch(_ cmd: String, _ args: [String], stdin: String?, raw: Bool = false,
                        onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) {
        try? FileManager.default.createDirectory(at: Paths.beamHome.appendingPathComponent("lavoro"), withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = raw ? ["-lc", cmd] : ["-lc", "exec \(cmd) \"$@\"", cmd] + args
        p.environment = env
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        buffer = Data()
        stderr = ""
        started = Date()
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { ChatStore.shared.take(d, onLine) } }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { ChatStore.shared.stderr += String(decoding: d, as: UTF8.self) } }
        }
        p.terminationHandler = { pr in
            let code = pr.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    let s = ChatStore.shared
                    let rest = out.fileHandleForReading.readDataToEndOfFile()
                    s.take(rest, onLine)
                    if !s.buffer.isEmpty { onLine(String(decoding: s.buffer, as: UTF8.self)); s.buffer = Data() }
                    onExit(code)
                    s.running = false
                    s.proc = nil
                    if s.status != "fermato" { s.status = "" }
                }
            }
        }
        do {
            try p.run()
            proc = p
            running = true
            if let stdin { inp.fileHandleForWriting.write(Data(stdin.utf8)) }
            try? inp.fileHandleForWriting.close()
        } catch {
            items.append(Item(kind: .error, text: "Non riesco ad avviare: \(error.localizedDescription)"))
        }
    }

    private func take(_ d: Data, _ onLine: (String) -> Void) {
        guard !d.isEmpty else { return }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            if !line.isEmpty { onLine(line) }
        }
    }

    // MARK: stream-json di Claude Code

    private func claudeLine(_ line: String) {
        guard let d = line.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        switch j["type"] as? String {
        case "system":
            if let s = j["session_id"] as? String { claudeSession = s }
        case "assistant":
            let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for c in content {
                if c["type"] as? String == "text", let t = c["text"] as? String, !t.isEmpty {
                    items.append(Item(kind: .assistant, text: t))
                    status = "Claude scrive…"
                } else if c["type"] as? String == "tool_use" {
                    let name = shortTool(c["name"] as? String ?? "")
                    let what = summarize(c["input"] as? [String: Any] ?? [:])
                    items.append(Item(kind: .tool, text: name + (what.isEmpty ? "" : "  " + what), toolId: c["id"] as? String))
                    status = name + " " + what
                }
            }
        case "user":
            let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for c in content where c["type"] as? String == "tool_result" {
                guard let id = c["tool_use_id"] as? String, let i = items.lastIndex(where: { $0.toolId == id }) else { continue }
                let text = resultText(c["content"])
                items[i].ok = (c["is_error"] as? Bool) != true
                items[i].detail = condense(text)
            }
            status = "Claude ragiona…"
        case "result":
            gotResult = true
            if let s = j["session_id"] as? String { claudeSession = s }
            if (j["is_error"] as? Bool) == true {
                items.append(Item(kind: .error, text: (j["result"] as? String) ?? "Errore", detail: j["subtype"] as? String))
            }
            var bits: [String] = []
            if let ms = j["duration_ms"] as? Double { bits.append(ms >= 60000 ? String(format: "%.0f min %.0f s", (ms / 60000).rounded(.down), (ms / 1000).truncatingRemainder(dividingBy: 60)) : String(format: "%.0f s", ms / 1000)) }
            if let n = j["num_turns"] as? Int { bits.append("\(n) passi") }
            if !bits.isEmpty { items.append(Item(kind: .info, text: bits.joined(separator: " · "))) }
        default: break
        }
    }

    private func shortTool(_ n: String) -> String {
        if n.hasPrefix("mcp__plugin_beam-chrome_beam__") { return String(n.dropFirst("mcp__plugin_beam-chrome_beam__".count)) }
        if n.hasPrefix("mcp__") { return n.split(separator: "__").last.map(String.init) ?? n }
        return n
    }

    private func summarize(_ input: [String: Any]) -> String {
        if let c = input["command"] as? String { return c }
        if let a = input["args"] as? [Any] { return a.map { "\($0)" }.joined(separator: " ") }
        for k in ["url", "target", "text", "reason", "key", "file_path", "pattern", "sel"] {
            if let v = input[k] { return "\(v)" }
        }
        if let m = input["map"] as? [String: Any] { return "\(m.count) campi" }
        if let s = input["steps"] as? [Any] { return "\(s.count) passi" }
        return ""
    }

    private func resultText(_ c: Any?) -> String {
        if let s = c as? String { return s }
        if let a = c as? [[String: Any]] { return a.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return ""
    }

    /* the "→" lines say what an action did; else the first lines */
    private func condense(_ t: String) -> String {
        let lines = t.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let arrows = lines.filter { $0.hasPrefix("→") || $0.hasPrefix("⚠") }
        let pick = arrows.isEmpty ? Array(lines.prefix(3)) : Array(arrows.prefix(6))
        return pick.map { $0.count > 220 ? String($0.prefix(220)) + "…" : $0 }.joined(separator: "\n")
    }
}

// MARK: - Scelta del profilo

struct ProfileMenu: View {
    @EnvironmentObject var store: Store
    @Binding var selection: String
    @State private var open = false

    var body: some View {
        let cur = store.profile(selection) ?? store.defaultTarget
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                if let cur { Avatar(p: cur, size: 18) }
                Text(cur?.name ?? "Profilo…").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(store.targets) { p in
                    let blocked = store.access[p.policyKey ?? ""] == "block"
                    Button {
                        selection = p.beamName
                        open = false
                    } label: {
                        HStack(spacing: 10) {
                            Avatar(p: p, size: 26)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(p.name).fontWeight(p.beamName == cur?.beamName ? .semibold : .regular)
                                Text(p.isManaged ? "gestito · " + stateText(p.state) : (p.user?.isEmpty == false ? p.user! : (p.open == true ? "aperto" : "chiuso")))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if blocked { Pill(text: "bloccato", color: .red) }
                            else if store.access[p.policyKey ?? ""] == "ask" { Pill(text: "chiede", color: .orange) }
                            if p.beamName == cur?.beamName { Image(systemName: "checkmark").foregroundStyle(.blue) }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(blocked)
                }
            }
            .padding(6)
            .frame(width: 300)
        }
    }
}

// MARK: - Vista

struct ChatView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat = ChatStore.shared
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ProfileMenu(selection: $chat.profile)
                Picker("", selection: $chat.mode) {
                    ForEach(ChatStore.Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 240)
                Picker("Modifiche", selection: Binding(get: { store.workMode }, set: { store.workMode = $0; store.saveConfig() })) {
                    Text("Auto").tag("auto")
                    Text("Visivo").tag("visual")
                    Text("Dietro le quinte").tag("background")
                }
                .pickerStyle(.menu).fixedSize()
                .help("Come Claude fa le modifiche: nella pagina/editor (visivo) o tramite l'API del sito, senza aprire l'editor (dietro le quinte)")
                Spacer()
                if let n = store.lastThumb(session: chat.beamSession) {
                    ThumbView(n: n, width: 72).help("La finestra di questa chat (clic per ingrandire)")
                }
                if store.sessions.contains(where: { $0.session == chat.beamSession }) {
                    Button { focusWindow() } label: { Label("Finestra", systemImage: "macwindow") }
                        .help("Porta davanti la finestra Chrome di questa chat")
                }
                Button { chat.reset(); focused = true } label: { Label("Nuova chat", systemImage: "square.and.pencil") }
                    .disabled(chat.items.isEmpty && !chat.running)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if chat.items.isEmpty { empty }
                        ForEach(chat.items) { ChatItemView(item: $0) }
                        if chat.running {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(chat.status).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            .padding(.top, 4)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(16)
                }
                .onChange(of: chat.items.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                .onChange(of: chat.running) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }

            Divider()
            if !store.picks.isEmpty { PicksBar() }
            HStack(alignment: .bottom, spacing: 10) {
                TextField(chat.mode == .claude ? "Scrivi a Claude… (Invio per mandare, ⌥Invio per andare a capo)"
                                               : "es. open https://example.com   ·   text --grep prezzo   ·   downloads --wait",
                          text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(chat.mode == .beam ? .body.monospaced() : .body)
                    .lineLimit(1...8)
                    .focused($focused)
                    .onSubmit(send)
                if chat.running {
                    Button(role: .destructive) { chat.stop() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                        .buttonStyle(.borderless).foregroundStyle(.red).help("Ferma Claude")
                } else {
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.borderless)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.paused)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .padding(12)
            .background(.bar)
            if store.paused {
                Text("Beam è in pausa: Claude può rispondere ma non toccare il browser. Riprendi dalla barra in alto.")
                    .font(.caption).foregroundStyle(.red).padding(.bottom, 8)
            }
        }
        .onAppear {
            if chat.profile.isEmpty || store.profile(chat.profile) == nil, let d = store.defaultTarget { chat.profile = d.beamName }
            focused = true
        }
    }

    func send() {
        let t = draft
        guard !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !chat.running else { return }
        draft = ""
        chat.send(t)
    }

    func focusWindow() {
        if let s = store.sessions.first(where: { $0.session == chat.beamSession }) { store.focusSession(s) }
    }

    var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Chiedi a Claude di lavorare nel browser").font(.title2.weight(.semibold))
            Text("Scegli il profilo in alto: Claude apre la sua finestra lì, con i tuoi accessi. Oppure tieni premuto ⌥ e clicca un elemento nel tuo Chrome, poi scrivi «questo…»: Claude lavora nella tua scheda. Prima di salvare o pubblicare ti chiede conferma.")
                .foregroundStyle(.secondary)
            ForEach(examples, id: \.self) { ex in
                Button { draft = ex; focused = true } label: {
                    HStack {
                        Image(systemName: "sparkles").foregroundStyle(.purple)
                        Text(ex).multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
        .padding(.top, 20)
    }

    let examples = [
        "Questo pulsante fallo con gli angoli arrotondati e il testo in maiuscolo",
        "Apri Search Console e controlla se https://fractotum.com/ è indicizzata",
        "Controlla se il banner cookie di farmerbit.it blocca Google Analytics prima del consenso",
        "Apri la bacheca WordPress di questo sito e dimmi quali plugin chiedono un aggiornamento",
    ]
}

/* what the person ⌥clicked in Chrome, ready for "questo" */
struct PicksBar: View {
    @EnvironmentObject var store: Store
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "cursorarrow.click.2").foregroundStyle(.blue)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.picks) { p in
                        HStack(spacing: 5) {
                            Text("\(p.n)").font(.caption2.bold()).foregroundStyle(.white)
                                .frame(width: 16, height: 16).background(Circle().fill(Color.blue))
                            Text(p.what).lineLimit(1)
                            Text(p.host).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.blue.opacity(0.10)))
                        .help(p.title.map { "\($0)\n\(p.url)" } ?? p.url)
                    }
                }
            }
            Text("«questo» = \(store.picks.count == 1 ? "lui" : "loro")").font(.caption).foregroundStyle(.secondary)
            Button { store.clearPicks() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Togli gli elementi indicati")
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Color.blue.opacity(0.04))
    }
}

struct ChatItemView: View {
    let item: ChatStore.Item
    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 80)
                Text(item.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.18)))
            }
        case .assistant:
            Text(LocalizedStringKey(item.text))
                .textSelection(.enabled)
                .frame(maxWidth: 680, alignment: .leading)
        case .tool:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: item.ok ? (item.detail == nil ? "circle.dotted" : "checkmark.circle") : "xmark.circle")
                    .foregroundStyle(item.ok ? (item.detail == nil ? Color.secondary : Color.green) : Color.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.text).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
                    if let d = item.detail, !d.isEmpty {
                        Text(d).font(.caption.monospaced()).foregroundStyle(item.ok ? Color.secondary : Color.red).lineLimit(6)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 4)
        case .output:
            Text(item.text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(item.ok ? Color.primary.opacity(0.05) : Color.red.opacity(0.08)))
        case .info:
            Text(item.text).font(.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .center)
        case .error:
            VStack(alignment: .leading, spacing: 4) {
                Label(item.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                if let d = item.detail, !d.isEmpty { Text(d).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
            }
        }
    }
}
