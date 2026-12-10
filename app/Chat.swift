// Beam — le chat con Claude, più d'una alla volta.
//
// Ogni chat è una scheda nella barra laterale: il suo profilo Chrome, la sua
// finestra (BEAM_SESSION), il suo processo `claude -p` che risponde in
// streaming e continua la conversazione (--resume). I passi nel browser si
// raccolgono in un riquadro che si apre con un clic.
// Le chat restano dopo un riavvio dell'app (~/.beam/chats.json).

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Modello

struct ChatItem: Identifiable, Codable, Hashable {
    enum Kind: String, Codable { case user, assistant, tool, info, error }
    var id = UUID()
    var kind: Kind
    var text: String
    var detail: String?
    var ok = true
    var toolId: String?
    var tool: String?          // nome grezzo dello strumento
    var arg: String?
    var done = false
    var images: [String]?      // foto di riferimento allegate (percorsi in ~/.beam/lavoro/allegati)
}

@MainActor
final class ChatSession: ObservableObject, Identifiable {
    let id: UUID
    @Published var title: String
    @Published var items: [ChatItem]
    @Published var profile: String
    @Published var claudeSession: String?
    @Published var beamSession: String
    @Published var updated: Date
    @Published var running = false { didSet { Chats.shared.objectWillChange.send() } }
    @Published var status = ""
    @Published var unread = false { didSet { Chats.shared.objectWillChange.send() } }
    @Published var draft = ""
    @Published var attachments: [String] = []

    private var proc: Process?
    private var buffer = Data()
    private var stderr = ""
    private var gotResult = false
    private var stopped = false

    init(profile: String) {
        id = UUID()
        title = "Nuova chat"
        items = []
        self.profile = profile
        beamSession = "app-" + String(UUID().uuidString.prefix(6)).lowercased()
        updated = Date()
    }

    struct Saved: Codable {
        var id: UUID, title: String, items: [ChatItem], profile: String
        var claudeSession: String?, beamSession: String, updated: Date
    }

    init(_ s: Saved) {
        id = s.id; title = s.title; profile = s.profile
        claudeSession = s.claudeSession; beamSession = s.beamSession; updated = s.updated
        /* una risposta interrotta dalla chiusura dell'app non è più in corso */
        items = s.items.map { var i = $0; i.done = true; return i }
    }

    var saved: Saved { Saved(id: id, title: title, items: items, profile: profile, claudeSession: claudeSession, beamSession: beamSession, updated: updated) }

    var store: Store { Store.shared }
    var target: BeamProfile? { store.profile(profile) ?? (profile.isEmpty ? store.defaultTarget : nil) }
    var isEmpty: Bool { items.isEmpty }
    var waitingApproval: Bool { store.approvals.contains { $0.session == beamSession } }
    var window: SessionRow? { store.sessions.first { $0.session == beamSession } }
    var lastAnswer: String? { items.last { $0.kind == .assistant }?.text }

    // MARK: invio

    func send(_ raw: String, images: [String] = []) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty, !running else { return }
        if profile.isEmpty || store.profile(profile) == nil, let d = store.defaultTarget { profile = d.beamName }
        if items.isEmpty { title = ChatSession.titleFrom(text.isEmpty ? (images.count == 1 ? "Immagine di riferimento" : "\(images.count) immagini di riferimento") : text) }
        items.append(ChatItem(kind: .user, text: text, images: images.isEmpty ? nil : images))
        var prompt = text.isEmpty ? "Guarda le immagini che ti ho allegato." : text
        if !images.isEmpty {
            prompt += "\n\n[" + (images.count == 1 ? "Ti ho allegato un'immagine" : "Ti ho allegato \(images.count) immagini") +
                " come riferimento: " + images.joined(separator: ", ") + ". Guardale con Read prima di rispondere.]"
        }
        updated = Date()
        var args = ["-p", "--output-format", "stream-json", "--verbose",
                    "--allowedTools", ChatSession.allowed,
                    "--permission-prompt-tool", "mcp__plugin_beam-chrome_beam__beam_permit",
                    "--append-system-prompt", systemNote()]
        if let s = claudeSession { args += ["--resume", s] }
        gotResult = false
        stopped = false
        status = "Legge la richiesta"
        launch(args, stdin: prompt)
        Chats.shared.save()
    }

    /* senza chiedere: Beam, leggere, e i comandi che guardano soltanto;
       il resto lo chiede a te nella chat (beam_permit) */
    static let allowed = (["mcp__plugin_beam-chrome_beam", "Read", "Glob", "Grep",
                           "Write(~/.beam/lavoro/**)", "Edit(~/.beam/lavoro/**)"] +
        ["beam", "grep", "head", "tail", "sort", "uniq", "wc", "cat", "ls", "jq", "cut", "tr", "echo", "file"].map { "Bash(\($0):*)" })
        .joined(separator: ",")

    func stop() {
        guard running else { return }
        stopped = true
        proc?.terminate()
    }

    static func titleFrom(_ t: String) -> String {
        let one = t.replacingOccurrences(of: "\n", with: " ")
        return one.count > 48 ? String(one.prefix(46)).trimmingCharacters(in: .whitespaces) + "…" : one
    }

    private var env: [String: String] {
        var e = ProcessInfo.processInfo.environment
        e["BEAM_SESSION"] = beamSession
        e["BEAM_PERMIT"] = "1"
        if !profile.isEmpty { e["BEAM_PROFILE"] = profile }
        /* avviata da un terminale di Claude Code, l'app sembrerebbe annidata */
        e.removeValue(forKey: "CLAUDECODE")
        return e
    }

    private func systemNote() -> String {
        let name = target?.name ?? profile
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
        Stai rispondendo dall'app Beam per Mac: chi scrive vede le tue risposte di testo; i passi nel browser \
        compaiono raccolti in un riquadro. Rispondi in italiano, breve e concreto; usa elenchi solo se servono.
        Per il browser usa Beam nel profilo Chrome «\(name)»: passa profile: "\(profile)" alla prima \
        beam_open (con la CLI: --profile "\(profile)"), salvo che la persona chieda un altro profilo. \
        La finestra di questa chat è la sessione Beam "\(beamSession)".
        Prima di salvare, pubblicare, inviare o eliminare qualcosa, fermati e chiedi conferma nella \
        risposta: la persona risponde con il messaggio successivo.
        \(pointed)
        \(mode)
        Per i file di lavoro (es. il contenuto di una pagina da modificare: beam_fetch out) usa solo la cartella ~/.beam/lavoro.
        Per i comandi beam senza uno strumento proprio (html, hover, outline, info…) usa beam_command, non Bash: \
        BEAM_SESSION e BEAM_PROFILE sono già impostati, non serve export. Un comando fuori dai permessi viene chiesto alla persona \
        nella chat: aspetta la risposta, e se rifiuta non riprovare.
        """
    }

    // MARK: processo

    private func launch(_ args: [String], stdin: String) {
        try? FileManager.default.createDirectory(at: Paths.beamHome.appendingPathComponent("lavoro"), withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        /* una shell di login, così `claude` si trova come nel Terminale */
        p.arguments = ["-lc", "exec claude \"$@\"", "claude"] + args
        p.environment = env
        /* non la cartella Inizio: cercando file lì, macOS chiederebbe a Beam
           l'accesso a Musica, Foto, Documenti… */
        p.currentDirectoryURL = Paths.beamHome.appendingPathComponent("lavoro")
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        buffer = Data()
        stderr = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(d) } }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.stderr += String(decoding: d, as: UTF8.self) } }
        }
        p.terminationHandler = { [weak self] pr in
            let code = pr.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    guard let self else { return }
                    self.take(out.fileHandleForReading.readDataToEndOfFile())
                    if !self.buffer.isEmpty { self.line(String(decoding: self.buffer, as: UTF8.self)); self.buffer = Data() }
                    self.finish(code)
                }
            }
        }
        do {
            try p.run()
            proc = p
            running = true
            inp.fileHandleForWriting.write(Data(stdin.utf8))
            try? inp.fileHandleForWriting.close()
        } catch {
            items.append(ChatItem(kind: .error, text: "Non riesco ad avviare Claude: \(error.localizedDescription)"))
        }
    }

    private func finish(_ code: Int32) {
        for i in items.indices where items[i].kind == .tool && !items[i].done { items[i].done = true }
        if !gotResult {
            if stopped {
                items.append(ChatItem(kind: .info, text: "Fermato da te"))
            } else if code == 127 || stderr.contains("command not found") {
                items.append(ChatItem(kind: .error, text: "Claude Code non trovato: controlla che `claude` funzioni nel Terminale."))
            } else if code != 0 {
                items.append(ChatItem(kind: .error, text: "Claude si è fermato (codice \(code)).",
                                      detail: String(stderr.suffix(600)).trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        running = false
        proc = nil
        status = ""
        updated = Date()
        if Store.shared.nav != .chat(id) || !NSApp.isActive { unread = true }
        Chats.shared.save()
    }

    private func take(_ d: Data) {
        guard !d.isEmpty else { return }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let l = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            if !l.isEmpty { line(l) }
        }
    }

    // MARK: stream-json di Claude Code

    private func line(_ l: String) {
        guard let d = l.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        switch j["type"] as? String {
        case "system":
            if let s = j["session_id"] as? String { claudeSession = s }
        case "assistant":
            let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for c in content {
                if c["type"] as? String == "text", let t = c["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    items.append(ChatItem(kind: .assistant, text: t))
                    status = "Scrive"
                } else if c["type"] as? String == "tool_use" {
                    let raw = c["name"] as? String ?? ""
                    if ToolLook.hidden(raw) { continue }
                    let input = c["input"] as? [String: Any] ?? [:]
                    let look = ToolLook.of(raw, ToolLook.argument(raw, input))
                    items.append(ChatItem(kind: .tool, text: look.verb, toolId: c["id"] as? String, tool: raw, arg: ToolLook.argument(raw, input)))
                    status = look.verb + (look.arg.map { " " + $0 } ?? "")
                }
            }
        case "user":
            let content = (j["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for c in content where c["type"] as? String == "tool_result" {
                guard let id = c["tool_use_id"] as? String, let i = items.lastIndex(where: { $0.toolId == id }) else { continue }
                items[i].ok = (c["is_error"] as? Bool) != true
                items[i].detail = ChatSession.condense(ChatSession.resultText(c["content"]))
                items[i].done = true
            }
            status = "Ragiona"
        case "result":
            gotResult = true
            if let s = j["session_id"] as? String { claudeSession = s }
            if (j["is_error"] as? Bool) == true {
                items.append(ChatItem(kind: .error, text: (j["result"] as? String) ?? "Errore", detail: j["subtype"] as? String))
            }
            var bits: [String] = []
            if let ms = j["duration_ms"] as? Double {
                let s = Int(ms / 1000)
                bits.append(s >= 60 ? "\(s / 60) min \(s % 60) s" : "\(max(s, 1)) s")
            }
            let steps = items.reversed().prefix { $0.kind != .user }.filter { $0.kind == .tool }.count
            if steps > 0 { bits.append(steps == 1 ? "1 passo" : "\(steps) passi") }
            if !bits.isEmpty { items.append(ChatItem(kind: .info, text: bits.joined(separator: " · "))) }
        default: break
        }
    }

    static func resultText(_ c: Any?) -> String {
        if let s = c as? String { return s }
        if let a = c as? [[String: Any]] { return a.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return ""
    }

    /* le righe "→" dicono cosa ha fatto un'azione; altrimenti le prime righe */
    static func condense(_ t: String) -> String {
        let lines = t.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            .filter { !$0.hasPrefix("note: the running hub is version") }
        let arrows = lines.filter { $0.hasPrefix("→") || $0.hasPrefix("⚠") || $0.hasPrefix("✗") }
        let pick = arrows.isEmpty ? Array(lines.prefix(3)) : Array(arrows.prefix(6))
        return pick.map { $0.count > 220 ? String($0.prefix(220)) + "…" : $0 }.joined(separator: "\n")
    }
}

// MARK: - Le chat aperte

@MainActor
final class Chats: ObservableObject {
    static let shared = Chats()
    @Published var list: [ChatSession] = []
    private var loaded = false
    private var file: URL { Paths.beamHome.appendingPathComponent("chats.json") }

    var running: [ChatSession] { list.filter { $0.running } }

    func load() {
        guard !loaded else { return }
        loaded = true
        guard let d = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([ChatSession.Saved].self, from: d) else { return }
        list = saved.map { ChatSession($0) }
    }

    func save() {
        let keep = list.filter { !$0.isEmpty }.prefix(40).map { s -> ChatSession.Saved in
            var x = s.saved
            if x.items.count > 400 { x.items = Array(x.items.suffix(400)) }
            return x
        }
        try? FileManager.default.createDirectory(at: Paths.beamHome, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(Array(keep)) { try? d.write(to: file) }
    }

    func get(_ id: UUID) -> ChatSession? { list.first { $0.id == id } }

    /* una chat vuota già aperta si riusa, invece di farne un'altra */
    @discardableResult
    func new(profile: String? = nil) -> ChatSession {
        let p = profile ?? Store.shared.defaultTarget?.beamName ?? ""
        if let empty = list.first(where: { $0.isEmpty && !$0.running }) {
            if profile != nil || empty.profile.isEmpty { empty.profile = p }
            list.removeAll { $0.id == empty.id }
            list.insert(empty, at: 0)
            Store.shared.nav = .chat(empty.id)
            return empty
        }
        let c = ChatSession(profile: p)
        list.insert(c, at: 0)
        Store.shared.nav = .chat(c.id)
        return c
    }

    func close(_ c: ChatSession) {
        c.stop()
        if c.window != nil { Task { await Store.shared.run("chat-end", ["op": "end", "session": c.beamSession, "quiet": true]) } }
        let wasOpen = Store.shared.nav == .chat(c.id)
        let i = list.firstIndex { $0.id == c.id } ?? 0
        list.removeAll { $0.id == c.id }
        if wasOpen {
            Store.shared.nav = list.isEmpty ? .overview : .chat(list[min(i, list.count - 1)].id)
        }
        save()
    }

    func select(offset: Int) {
        guard !list.isEmpty else { return }
        var i = 0
        if case .chat(let id) = Store.shared.nav, let cur = list.firstIndex(where: { $0.id == id }) {
            i = (cur + offset + list.count) % list.count
        }
        Store.shared.nav = .chat(list[i].id)
    }
}

// MARK: - Foto allegate

enum Attach {
    static var dir: URL { Paths.beamHome.appendingPathComponent("lavoro/allegati") }
    static let exts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp"]

    /* le foto si copiano nella cartella di lavoro: Claude le legge da lì */
    static func add(file url: URL) -> String? {
        guard exts.contains(url.pathExtension.lowercased()) else { return nil }
        let ext = url.pathExtension.lowercased()
        if ext == "heic" || ext == "tif" || ext == "tiff" || ext == "bmp" {
            guard let img = NSImage(contentsOf: url) else { return nil }
            return save(img)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(UUID().uuidString.prefix(8).lowercased() + "-" + url.lastPathComponent.replacingOccurrences(of: " ", with: "-"))
        do { try FileManager.default.copyItem(at: url, to: dest); return dest.path } catch { return nil }
    }

    static func save(_ img: NSImage) -> String? {
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("incollata-" + UUID().uuidString.prefix(8).lowercased() + ".png")
        do { try png.write(to: dest); return dest.path } catch { return nil }
    }

    /* ⌘V: file immagine copiati dal Finder, o un'immagine (es. uno screenshot) */
    static func fromPasteboard() -> [String] {
        let pb = NSPasteboard.general
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let files = urls.compactMap { add(file: $0) }
        if !files.isEmpty { return files }
        if pb.string(forType: .string) == nil, let img = NSImage(pasteboard: pb), let p = save(img) { return [p] }
        return []
    }

    static func choose() -> [String] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.message = "Foto da dare a Claude come riferimento"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.compactMap { add(file: $0) }
    }

    static func drop(_ providers: [NSItemProvider], into chat: ChatSession) -> Bool {
        var any = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                any = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { if let path = add(file: url) { chat.attachments.append(path) } } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                any = true
                _ = p.loadObject(ofClass: NSImage.self) { obj, _ in
                    guard let img = obj as? NSImage else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { if let path = save(img) { chat.attachments.append(path) } } }
                }
            }
        }
        return any
    }
}

/* una foto allegata, piccola; clic per aprirla in Anteprima */
struct AttachmentThumb: View {
    let path: String
    var height: CGFloat = 64
    var onRemove: (() -> Void)?
    @State private var hover = false
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let img = NSImage(contentsOfFile: path) {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    Rectangle().fill(BeamTheme.panel).overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
            }
            .frame(width: height * 1.3, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(BeamTheme.line))
            .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            .help(URL(fileURLWithPath: path).lastPathComponent)
            if let onRemove, hover {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16))
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                }
                .buttonStyle(.plain).padding(4).help("Togli")
            }
        }
        .onHover { hover = $0 }
    }
}

// MARK: - Come appare uno strumento

enum ToolLook {
    static func hidden(_ raw: String) -> Bool { raw == "ToolSearch" || raw == "TodoWrite" }

    static func short(_ raw: String) -> String {
        if raw.hasPrefix("mcp__") { return raw.components(separatedBy: "__").last ?? raw }
        return raw
    }

    static func argument(_ raw: String, _ input: [String: Any]) -> String? {
        if let c = input["command"] as? String { return c }
        if let a = input["args"] as? [Any] { return a.map { "\($0)" }.joined(separator: " ") }
        for k in ["url", "target", "reason", "key", "file_path", "pattern", "sel", "text"] {
            if let v = input[k] { return "\(v)" }
        }
        if let m = input["map"] as? [String: Any] { return m.count == 1 ? "1 campo" : "\(m.count) campi" }
        if let s = input["steps"] as? [Any] { return "\(s.count) azioni" }
        return nil
    }

    static let table: [String: (String, String)] = [
        "beam_open": ("Apre", "globe"), "beam_nav": ("Va a", "arrow.right.circle"), "beam_here": ("Si collega alla tua scheda", "scope"),
        "beam_snap": ("Guarda la pagina", "eye"), "beam_text": ("Legge il testo", "text.alignleft"), "beam_fields": ("Legge i campi", "list.bullet.rectangle"),
        "beam_click": ("Clicca", "cursorarrow.click"), "beam_fill": ("Compila", "character.cursor.ibeam"), "beam_set": ("Compila", "character.cursor.ibeam"),
        "beam_press": ("Scrive", "keyboard"), "beam_select": ("Sceglie", "filemenu.and.selection"), "beam_do": ("Esegue più azioni", "list.number"),
        "beam_state": ("Controlla la pagina", "waveform.path.ecg"), "beam_console": ("Legge la console", "ladybug"),
        "beam_network": ("Controlla la rete", "network"), "beam_cookies": ("Controlla i cookie", "checkmark.shield"),
        "beam_handoff": ("Ti passa la mano", "hand.raised"), "beam_shot": ("Fa uno screenshot", "camera"),
        "beam_fetch": ("Chiama l'API del sito", "bolt.horizontal"), "beam_reload": ("Ricarica", "arrow.clockwise"),
        "beam_back": ("Torna indietro", "chevron.backward"), "beam_profiles": ("Guarda i profili", "person.2"),
        "beam_picked": ("Guarda cosa hai indicato", "cursorarrow.click.2"), "beam_downloads": ("Controlla i download", "arrow.down.circle"),
        "beam_scroll": ("Scorre", "arrow.up.and.down"), "beam_wait": ("Aspetta", "hourglass"), "beam_tabs": ("Guarda le schede", "square.on.square"),
        "beam_tab": ("Cambia scheda", "square.on.square"), "beam_info": ("Guarda dov'è", "info.circle"), "beam_end": ("Chiude la finestra", "xmark.circle"),
        "beam_login": ("Fa il login", "key"), "beam_check": ("Spunta", "checkmark.square"), "beam_hover": ("Passa sopra", "cursorarrow"),
        "beam_upload": ("Carica un file", "arrow.up.doc"), "beam_eval": ("Esegue codice nella pagina", "curlybraces"),
        "Read": ("Legge un file", "doc.text"), "Glob": ("Cerca file", "magnifyingglass"), "Grep": ("Cerca nei file", "magnifyingglass"),
        "Write": ("Scrive un file", "square.and.pencil"), "Edit": ("Modifica un file", "square.and.pencil"), "Bash": ("Esegue un comando", "terminal"),
        "WebSearch": ("Cerca sul web", "magnifyingglass"), "WebFetch": ("Legge una pagina web", "doc.richtext"),
    ]

    static func of(_ raw: String, _ arg: String?) -> (verb: String, icon: String, arg: String?) {
        var name = short(raw)
        var a = arg
        /* beam_command ["reload"] e Bash "beam reload": il comando vero */
        if name == "beam_command" || (name == "Bash" && (arg ?? "").hasPrefix("beam ")) {
            var words = (arg ?? "").split(separator: " ").map(String.init)
            if words.first == "beam" { words.removeFirst() }
            name = "beam_" + (words.first ?? "")
            a = words.dropFirst().joined(separator: " ")
            if a?.isEmpty == true { a = nil }
        }
        if let t = table[name] { return (t.0, t.1, a) }
        if name.hasPrefix("beam_") { return (String(name.dropFirst(5)).capitalized, "light.beacon.max", a) }
        return (name, "wrench.and.screwdriver", a)
    }
}

// MARK: - Vista della chat

struct ChatView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    @FocusState private var focused: Bool
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if chat.isEmpty { EmptyChat(chat: chat, focus: { focused = true }) }
                        ForEach(blocks) { b in
                            BlockView(block: b, live: chat.running && b.id == blocks.last?.id)
                        }
                        ForEach(store.approvals.filter { $0.session == chat.beamSession }) { ApprovalCard(a: $0) }
                        if chat.running && !(blocks.last?.isTools ?? false) {
                            WorkingLine(text: chat.status.isEmpty ? "Pensa" : chat.status)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: 780, alignment: .leading)
                    .padding(.horizontal, 36).padding(.top, 28).padding(.bottom, 12)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: chat.items.count) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
                .onChange(of: chat.items.last?.detail) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            Composer(chat: chat, focused: $focused, dropping: dropping)
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { Attach.drop($0, into: chat) }
        .navigationTitle(chat.title)
        .navigationSubtitle(chat.target.map { "Profilo " + $0.name } ?? "")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let w = chat.window {
                    Button { store.focusSession(w) } label: { Label("Mostra la finestra", systemImage: "macwindow") }
                        .help("Porta davanti la finestra di Chrome di questa chat")
                }
                Button { Chats.shared.new(profile: chat.profile) } label: { Label("Nuova chat", systemImage: "square.and.pencil") }
                    .help("Nuova chat (⌘N)")
            }
        }
        .onAppear { chat.unread = false; focused = true }
    }

    /* i passi consecutivi diventano un solo riquadro */
    struct Block: Identifiable {
        let id: UUID
        let items: [ChatItem]
        var isTools: Bool { items.first?.kind == .tool }
    }

    var blocks: [Block] {
        var out: [Block] = []
        var tools: [ChatItem] = []
        for it in chat.items {
            if it.kind == .tool { tools.append(it); continue }
            if !tools.isEmpty { out.append(Block(id: tools[0].id, items: tools)); tools = [] }
            out.append(Block(id: it.id, items: [it]))
        }
        if !tools.isEmpty { out.append(Block(id: tools[0].id, items: tools)) }
        return out
    }
}

struct BlockView: View {
    let block: ChatView.Block
    let live: Bool
    var body: some View {
        if block.isTools {
            ToolGroup(items: block.items, live: live)
        } else if let it = block.items.first {
            switch it.kind {
            case .user:
                HStack {
                    Spacer(minLength: 120)
                    VStack(alignment: .trailing, spacing: 6) {
                        if let imgs = it.images, !imgs.isEmpty {
                            HStack(spacing: 6) { ForEach(imgs, id: \.self) { AttachmentThumb(path: $0, height: 110) } }
                        }
                        if !it.text.isEmpty {
                            Text(it.text)
                                .textSelection(.enabled)
                                .padding(.horizontal, 15).padding(.vertical, 10)
                                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(BeamTheme.accent.opacity(0.16)))
                        }
                    }
                }
            case .assistant:
                MarkdownText(text: it.text)
            case .info:
                Text(it.text).font(.caption).foregroundStyle(.tertiary)
            case .error:
                VStack(alignment: .leading, spacing: 4) {
                    Label(it.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(BeamTheme.stop)
                    if let d = it.detail, !d.isEmpty { Text(d).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.stop.opacity(0.08)))
            case .tool:
                EmptyView()
            }
        }
    }
}

/* "6 passi nel browser": un clic e si vede ogni passo, con cosa ha fatto */
struct ToolGroup: View {
    let items: [ChatItem]
    let live: Bool
    @State private var open = false

    var icons: [String] {
        var seen = Set<String>()
        return items.map { ToolLook.of($0.tool ?? "", $0.arg).icon }.filter { seen.insert($0).inserted }.prefix(4).map { $0 }
    }

    var body: some View {
        let errors = items.filter { !$0.ok }.count
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 10) {
                    HStack(spacing: 5) {
                        ForEach(icons, id: \.self) { Image(systemName: $0).font(.system(size: 11, weight: .medium)) }
                    }
                    .foregroundStyle(live ? BeamTheme.accent : .secondary)
                    if live, let last = items.last {
                        let look = ToolLook.of(last.tool ?? "", last.arg)
                        WorkingLine(text: look.verb + (look.arg.map { " " + $0 } ?? ""), compact: true)
                    } else {
                        Text(items.count == 1 ? "1 passo nel browser" : "\(items.count) passi nel browser")
                            .foregroundStyle(.secondary)
                    }
                    if errors > 0 {
                        Text(errors == 1 ? "1 non riuscito" : "\(errors) non riusciti").font(.caption).foregroundStyle(BeamTheme.stop)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .padding(.horizontal, 13).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Nascondi i passi" : "Mostra i passi")

            if open {
                Divider().padding(.horizontal, 13)
                VStack(alignment: .leading, spacing: 11) {
                    ForEach(items) { StepRow(item: $0) }
                }
                .padding(13)
                .transition(.opacity)
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(live ? BeamTheme.accent.opacity(0.45) : BeamTheme.line))
        .animation(.easeOut(duration: 0.2), value: live)
    }
}

struct StepRow: View {
    let item: ChatItem
    var body: some View {
        let look = ToolLook.of(item.tool ?? "", item.arg)
        HStack(alignment: .top, spacing: 10) {
            Group {
                if !item.done { ProgressView().controlSize(.mini) }
                else { Image(systemName: item.ok ? look.icon : "xmark.circle.fill").font(.system(size: 12)) }
            }
            .foregroundStyle(item.ok ? Color.secondary : BeamTheme.stop)
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(look.verb).fontWeight(.medium)
                    if let a = look.arg { Text(a).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
                .font(.callout)
                if let d = item.detail, !d.isEmpty {
                    Text(d).font(.caption).foregroundStyle(item.ok ? Color.secondary : BeamTheme.stop)
                        .lineLimit(6).textSelection(.enabled)
                }
            }
        }
    }
}

/* la riga di stato mentre Claude lavora: il fascio la attraversa */
struct WorkingLine: View {
    let text: String
    var compact = false
    var body: some View {
        HStack(spacing: 9) {
            if !compact { BeamDot(size: 7) }
            Text(text).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary)
                .beamSweep()
        }
        .font(compact ? .body : .callout)
    }
}

// MARK: - Testo di Claude (markdown a blocchi)

struct MarkdownText: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(MarkdownText.parse(text).enumerated()), id: \.offset) { _, b in
                switch b {
                case .heading(let t): inline(t).font(.headline).padding(.top, 4)
                case .bullet(let t, let n):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(n ?? "•").foregroundStyle(.secondary).frame(minWidth: 14, alignment: .trailing)
                        inline(t).fixedSize(horizontal: false, vertical: true)
                    }
                case .code(let t):
                    Text(t).font(.callout.monospaced())
                        .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
                case .para(let t): inline(t).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 14))
        .lineSpacing(3)
        .textSelection(.enabled)
    }

    func inline(_ s: String) -> Text {
        if let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) { return Text(a) }
        return Text(s)
    }

    enum B { case heading(String), bullet(String, String?), code(String), para(String) }

    static func parse(_ text: String) -> [B] {
        var out: [B] = []
        var para: [String] = []
        var code: [String]? = nil
        func flush() { if !para.isEmpty { out.append(.para(para.joined(separator: "\n"))); para = [] } }
        for raw in text.components(separatedBy: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("```") {
                if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if l.isEmpty { flush(); continue }
            if l.hasPrefix("#") {
                flush(); out.append(.heading(l.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces))); continue
            }
            if l.hasPrefix("- ") || l.hasPrefix("* ") || l.hasPrefix("• ") {
                flush(); out.append(.bullet(String(l.dropFirst(2)), nil)); continue
            }
            if let dot = l.firstIndex(of: "."), !l[l.startIndex..<dot].isEmpty, l[l.startIndex..<dot].allSatisfy(\.isNumber),
               l.index(after: dot) < l.endIndex, l[l.index(after: dot)] == " " {
                flush(); out.append(.bullet(String(l[l.index(dot, offsetBy: 2)...]), String(l[l.startIndex...dot]))); continue
            }
            para.append(l)
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        flush()
        return out
    }
}

// MARK: - Chat vuota

struct EmptyChat: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    let focus: () -> Void

    let examples: [(String, String)] = [
        ("cursorarrow.click.2", "Questo pulsante fallo con gli angoli arrotondati e il testo in maiuscolo"),
        ("magnifyingglass", "Apri Search Console e controlla se https://fractotum.com/ è indicizzata"),
        ("checkmark.shield", "Controlla se il banner cookie di farmerbit.it blocca Google Analytics prima del consenso"),
        ("puzzlepiece.extension", "Apri la bacheca WordPress di questo sito e dimmi quali plugin chiedono un aggiornamento"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                Text("Cosa facciamo nel browser?").font(.system(size: 26, weight: .semibold))
                Text("Claude lavora nel profilo «\(chat.target?.name ?? "—")», con i tuoi accessi, e ti chiede conferma prima di salvare. Per indicargli un elemento, tienilo premuto con ⌥ e cliccalo in Chrome: poi scrivi «questo…».")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 600, alignment: .leading)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 10)], spacing: 10) {
                ForEach(examples, id: \.1) { ex in
                    ExampleButton(icon: ex.0, text: ex.1) { chat.draft = ex.1; focus() }
                }
            }
        }
        .padding(.top, 48)
    }
}

struct ExampleButton: View {
    let icon: String
    let text: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: icon).foregroundStyle(BeamTheme.accent).frame(width: 18)
                Text(text).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(13)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(hover ? BeamTheme.accent.opacity(0.08) : BeamTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(hover ? BeamTheme.accent.opacity(0.35) : BeamTheme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

// MARK: - Campo di scrittura

struct Composer: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    var focused: FocusState<Bool>.Binding
    var dropping = false
    @State private var pasteMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !store.picks.isEmpty { PicksBar().padding(.horizontal, 12).padding(.top, 10) }
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(chat.attachments, id: \.self) { p in
                            AttachmentThumb(path: p) { chat.attachments.removeAll { $0 == p } }
                        }
                    }
                    .padding(.horizontal, 14).padding(.top, 12)
                }
            }
            TextField(chat.attachments.isEmpty ? "Chiedi a Claude…" : "Cosa deve farci Claude?", text: $chat.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineLimit(1...10)
                .focused(focused)
                .onSubmit(send)
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            HStack(spacing: 8) {
                Button { chat.attachments += Attach.choose() } label: {
                    Image(systemName: "paperclip").font(.system(size: 14, weight: .medium))
                        .frame(width: 28, height: 26)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help("Allega foto di riferimento (anche trascinandole qui o con ⌘V)")
                ProfileMenu(selection: $chat.profile)
                    .disabled(chat.running)
                    .help("Il profilo Chrome in cui lavora questa chat")
                ModeMenu()
                Spacer()
                if store.paused {
                    Label("Beam in pausa", systemImage: "pause.circle.fill").font(.caption).foregroundStyle(BeamTheme.stop)
                } else {
                    Text("⌥Invio a capo").font(.caption).foregroundStyle(.tertiary)
                }
                if chat.running {
                    Button { chat.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.primary.opacity(0.85)))
                            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    }
                    .buttonStyle(.plain).help("Ferma questa risposta")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canSend ? BeamTheme.accent : Color.primary.opacity(0.10)))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Manda (Invio)")
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 10)
        }
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(dropping || focused.wrappedValue ? BeamTheme.accent.opacity(0.6) : BeamTheme.line,
                    style: StrokeStyle(lineWidth: dropping || focused.wrappedValue ? 1.5 : 1, dash: dropping ? [6, 4] : [])))
        .onAppear {
            /* ⌘V con un'immagine negli appunti: diventa un allegato */
            pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [chat] e in
                guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      e.charactersIgnoringModifiers == "v", focused.wrappedValue else { return e }
                let got = Attach.fromPasteboard()
                if got.isEmpty { return e }
                chat.attachments += got
                return nil
            }
        }
        .onDisappear { if let m = pasteMonitor { NSEvent.removeMonitor(m); pasteMonitor = nil } }
        .shadow(color: .black.opacity(0.16), radius: 16, y: 6)
        .animation(.easeOut(duration: 0.15), value: focused.wrappedValue)
        .frame(maxWidth: 780)
        .padding(.horizontal, 36).padding(.bottom, 22).padding(.top, 6)
        .frame(maxWidth: .infinity)
    }

    var canSend: Bool { (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty) && !store.paused }

    func send() {
        guard canSend, !chat.running else { return }
        let t = chat.draft
        let imgs = chat.attachments
        chat.draft = ""
        chat.attachments = []
        chat.send(t, images: imgs)
    }
}

struct ModeMenu: View {
    @EnvironmentObject var store: Store
    var body: some View {
        Menu {
            Picker("Come fa le modifiche", selection: Binding(get: { store.workMode }, set: { store.workMode = $0; store.saveConfig() })) {
                Label("Auto: decide Claude", systemImage: "sparkles").tag("auto")
                Label("Visivo: nella pagina o nell'editor", systemImage: "eye").tag("visual")
                Label("Dietro le quinte: via API, senza editor", systemImage: "bolt.horizontal").tag("background")
            }
            .pickerStyle(.inline)
        } label: {
            Label(ModeMenu.label(store.workMode), systemImage: ModeMenu.icon(store.workMode))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .help("Come Claude fa le modifiche")
    }
    static func label(_ m: String) -> String { ["visual": "Visivo", "background": "Dietro le quinte"][m] ?? "Auto" }
    static func icon(_ m: String) -> String { ["visual": "eye", "background": "bolt.horizontal"][m] ?? "sparkles" }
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
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.leading, 4).padding(.trailing, 9).padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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
                            if blocked { Pill(text: "bloccato", color: BeamTheme.stop) }
                            else if store.access[p.policyKey ?? ""] == "ask" { Pill(text: "chiede", color: BeamTheme.wait) }
                            if p.beamName == cur?.beamName { Image(systemName: "checkmark").foregroundStyle(BeamTheme.accent) }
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

/* quello che hai indicato con ⌥clic in Chrome, pronto per «questo» */
struct PicksBar: View {
    @EnvironmentObject var store: Store
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "cursorarrow.click.2").foregroundStyle(BeamTheme.accent)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.picks) { p in
                        HStack(spacing: 5) {
                            Text("\(p.n)").font(.caption2.bold()).foregroundStyle(.white)
                                .frame(width: 16, height: 16).background(Circle().fill(BeamTheme.deep))
                            Text(p.what).lineLimit(1)
                            Text(p.host).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(BeamTheme.accent.opacity(0.12)))
                        .help(p.title.map { "\($0)\n\(p.url)" } ?? p.url)
                    }
                }
            }
            Text("= «questo»").font(.caption).foregroundStyle(.secondary)
            Button { store.clearPicks() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Togli gli elementi indicati")
        }
    }
}
