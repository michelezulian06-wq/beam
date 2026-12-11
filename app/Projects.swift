// Beam — progetti, ponte con il Terminale, e i comandi della chat che il
// Terminale ha già: modello, sforzo, contesto, coda dei messaggi.
//
// Un progetto mette insieme cartella del codice, profilo Chrome, siti e note:
// una chat nuova dentro un progetto parte già al posto giusto.
// Le conversazioni di Claude Code sono file in ~/.claude/projects/<cartella>/<id>.jsonl:
// Beam le legge per continuarle qui, e `claude --resume <id>` le riapre nel Terminale.

import SwiftUI
import AppKit

// MARK: - Progetti

struct Project: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var folder: String?
    var profile: String?        // beamName del profilo Chrome
    var sites: [String] = []
    var notes: String = ""
    var collapsed: Bool?

    init(name: String) { self.name = name }

    /* un colore suo, sempre lo stesso, per riconoscere le sue chat a colpo d'occhio */
    static let palette: [UInt32] = [0x3B82F6, 0xF97316, 0x10B981, 0xA855F7, 0xEF4444, 0x14B8A6, 0xEAB308, 0xEC4899, 0x6366F1, 0x84CC16]
    var color: Color {
        let h = id.uuidString.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value }
        let v = Project.palette[Int(h % UInt32(Project.palette.count))]
        return Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    var initial: String { String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased() }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decode(String.self, forKey: .name)) ?? "Progetto"
        folder = try? c.decodeIfPresent(String.self, forKey: .folder)
        profile = try? c.decodeIfPresent(String.self, forKey: .profile)
        sites = (try? c.decode([String].self, forKey: .sites)) ?? []
        notes = (try? c.decode(String.self, forKey: .notes)) ?? ""
        collapsed = try? c.decodeIfPresent(Bool.self, forKey: .collapsed)
    }
}

@MainActor
final class Projects: ObservableObject {
    static let shared = Projects()
    @Published var list: [Project] = []
    private var file: URL { Paths.beamHome.appendingPathComponent("projects.json") }

    func load() {
        guard let d = try? Data(contentsOf: file) else { return }
        if let l = try? JSONDecoder().decode([Project].self, from: d) { list = l }
        else {
            /* come per le chat: un file illeggibile si mette da parte, non si sovrascrive */
            try? FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent()
                .appendingPathComponent("projects-\(Int(Date().timeIntervalSince1970)).bak.json"))
        }
    }

    func save() {
        guard !Paths.dryRun else { return }
        try? FileManager.default.createDirectory(at: Paths.beamHome, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(list) { try? d.write(to: file, options: .atomic) }
    }

    func get(_ id: UUID) -> Project? { list.first { $0.id == id } }

    func put(_ p: Project) {
        if let i = list.firstIndex(where: { $0.id == p.id }) { list[i] = p } else { list.append(p) }
        list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        save()
        /* i siti del progetto si aprono nel suo profilo, anche dal Terminale */
        if let prof = p.profile, let bp = Store.shared.profile(prof) {
            for h in p.sites { _ = Store.shared.addSite(h, to: bp) }
        }
        Chats.shared.objectWillChange.send()
    }

    func remove(_ p: Project) {
        list.removeAll { $0.id == p.id }
        for c in Chats.shared.list where c.projectId == p.id { c.projectId = nil }
        save()
        Chats.shared.save()
    }

    func toggle(_ p: Project) {
        guard let i = list.firstIndex(where: { $0.id == p.id }) else { return }
        list[i].collapsed = !(list[i].collapsed ?? false)
        save()
    }
}

/* nuovo progetto o modifica */
struct ProjectEditor: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var project: Project
    var isNew: Bool
    @State private var newSite = ""
    @State private var confirmDelete = false
    @State private var loginFor: String?
    @State private var account = ""
    @State private var password = ""
    @State private var loginErr: String?

    /* gli accessi nel Portachiavi che valgono per il sito (anche quelli del dominio sopra) */
    private func logins(_ site: String) -> [Credential] {
        store.credentials.filter { site == $0.host || site.hasSuffix("." + $0.host) }
    }

    private func addSites() {
        for raw in newSite.split(whereSeparator: { ", \n+".contains($0) }) {
            let h = Store.normalizeHost(String(raw))
            if !h.isEmpty && !project.sites.contains(h) { project.sites.append(h) }
        }
        newSite = ""
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isNew ? "Nuovo progetto" : project.name).font(.title2.weight(.semibold))
                Spacer()
            }
            .padding([.horizontal, .top], 20).padding(.bottom, 8)
            Form {
              SwiftUI.Section {
                TextField("Nome", text: $project.name, prompt: Text("es. Polin"))
                LabeledContent("Cartella del codice") {
                    HStack {
                        Text(project.folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "nessuna (Inizio)")
                            .foregroundStyle(project.folder == nil ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Scegli…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.message = "La cartella da cui parte Claude per questo progetto (legge il suo CLAUDE.md)"
                            if panel.runModal() == .OK, let u = panel.url {
                                project.folder = u.path
                                if project.name.isEmpty { project.name = u.lastPathComponent }
                            }
                        }
                        if project.folder != nil { Button("Togli") { project.folder = nil }.buttonStyle(.borderless) }
                    }
                }
                Picker("Profilo Chrome", selection: Binding(get: { project.profile ?? "" }, set: { project.profile = $0.isEmpty ? nil : $0 })) {
                    Text("Quello predefinito").tag("")
                    ForEach(store.targets) { p in Text(p.name).tag(p.beamName) }
                }
            }
            SwiftUI.Section {
                ForEach(project.sites, id: \.self) { site in
                    HStack(spacing: 8) {
                        Image(systemName: "globe").foregroundStyle(.secondary)
                        Text(site)
                        Spacer()
                        let l = logins(site)
                        Button {
                            account = l.first?.account ?? ""
                            password = ""
                            loginErr = nil
                            loginFor = site
                        } label: {
                            Label(l.isEmpty ? "Aggiungi accesso" : l.map(\.account).joined(separator: ", "),
                                  systemImage: l.isEmpty ? "key" : "key.fill")
                                .lineLimit(1)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(l.isEmpty ? Color.secondary : Color.accentColor)
                        .help(l.isEmpty ? "Salva utente e password nel Portachiavi: Claude potrà entrare senza vederli"
                                        : "Accesso nel Portachiavi (\(l[0].host)): clic per cambiarlo")
                        .popover(isPresented: Binding(get: { loginFor == site }, set: { if !$0 { loginFor = nil } })) {
                            loginForm(site)
                        }
                        Button { project.sites.removeAll { $0 == site } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                            .help("Togli il sito dal progetto")
                    }
                }
                HStack(spacing: 8) {
                    TextField("Siti", text: $newSite, prompt: Text(project.sites.isEmpty ? "es. polin.it" : "un altro sito, es. stage.polin.it"))
                        .labelsHidden()
                        .onSubmit(addSites)
                    Button(action: addSites) { Image(systemName: "plus.circle.fill").font(.title3) }
                        .buttonStyle(.borderless)
                        .disabled(newSite.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help("Aggiungi il sito (Invio)")
                }
            } header: { Text("Siti") } footer: {
                Text("Utenti e password vanno nel Portachiavi del Mac, non nelle note: Claude entra con «beam login», che li scrive direttamente nella pagina di accesso del sito. Claude non li vede mai.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Note per Claude")
                    TextEditor(text: $project.notes)
                        .font(.callout)
                        .frame(minHeight: 110)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    Text("Regole e contesto che valgono per ogni chat del progetto: es. «il codice si prova prima in locale e poi si pusha», «sul sito vero chiedi prima del deploy». Niente password qui: vanno nei Siti, con la chiave.")
                        .font(.caption).foregroundStyle(.secondary)
                }
              }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Elimina progetto", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button("Annulla") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Crea" : "Salva") {
                    project.name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    addSites()
                    Projects.shared.put(project)
                    if isNew { _ = Chats.shared.new(project: project) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(project.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
        }
        .frame(width: 580, height: 720)
        .confirmationDialog("Eliminare il progetto «\(project.name)»?", isPresented: $confirmDelete) {
            Button("Elimina", role: .destructive) { Projects.shared.remove(project); dismiss() }
        } message: { Text("Le sue chat restano, senza progetto. Cartella e file non si toccano.") }
    }
}

extension ProjectEditor {
    @ViewBuilder func loginForm(_ site: String) -> some View {
        let l = logins(site)
        VStack(alignment: .leading, spacing: 10) {
            Text("Accesso a \(site)").font(.headline)
            TextField("Utente o email", text: $account)
            SecureField(l.isEmpty ? "Password" : "Nuova password", text: $password)
                .onSubmit { saveLogin(site) }
            Text("Va nel Portachiavi. Claude lo usa con «beam login» sulla pagina di accesso, senza mai vedere la password.")
                .font(.caption).foregroundStyle(.secondary).frame(width: 280, alignment: .leading)
            if let loginErr { Text(loginErr).font(.caption).foregroundStyle(.red) }
            HStack {
                if let c = l.first {
                    Button("Elimina", role: .destructive) { store.deleteCredential(c); loginFor = nil }
                }
                Spacer()
                Button("Annulla") { loginFor = nil }
                Button("Salva") { saveLogin(site) }
                    .buttonStyle(.borderedProminent)
                    .disabled(account.isEmpty || password.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    func saveLogin(_ site: String) {
        guard !account.isEmpty, !password.isEmpty else { return }
        loginErr = store.addCredential(host: site, account: account, password: password)
        if loginErr == nil { password = ""; loginFor = nil }
    }
}

// MARK: - Il ponte con il Terminale

struct TermSession: Identifiable, Hashable {
    var id: String          // session id di Claude Code
    var file: URL
    var cwd: String
    var title: String
    var modified: Date
}

@MainActor
enum TerminalBridge {
    static var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects") }

    /* le conversazioni recenti aperte dal Terminale (non quelle di Beam o di altri programmi) */
    nonisolated static func recent(limit: Int = 60) -> [TermSession] {
        let fm = FileManager.default
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var files: [(URL, Date)] = []
        let since = Date().addingTimeInterval(-45 * 86400)
        for d in dirs where !d.lastPathComponent.hasPrefix("-private-") {
            guard let fs = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for f in fs where f.pathExtension == "jsonl" {
                let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if m > since { files.append((f, m)) }
            }
        }
        files.sort { $0.1 > $1.1 }
        var out: [TermSession] = []
        for (f, m) in files {
            guard out.count < limit, let s = header(f, modified: m) else { continue }
            out.append(s)
        }
        return out
    }

    /* l'inizio dice cartella e provenienza, la fine il titolo */
    nonisolated static func header(_ f: URL, modified: Date) -> TermSession? {
        guard let h = try? FileHandle(forReadingFrom: f) else { return nil }
        defer { try? h.close() }
        let head = String(decoding: (try? h.read(upToCount: 160_000)) ?? Data(), as: UTF8.self)
        var cwd: String?, entry: String?, firstPrompt: String?
        for l in head.split(separator: "\n") {
            guard let j = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else { continue }
            if cwd == nil, let c = j["cwd"] as? String { cwd = c }
            if entry == nil, let e = j["entrypoint"] as? String { entry = e }
            if firstPrompt == nil, j["type"] as? String == "user", j["isMeta"] as? Bool != true,
               let t = userText(j), !t.isEmpty { firstPrompt = t }
            if cwd != nil && entry != nil && firstPrompt != nil { break }
        }
        guard let cwd, entry == "cli" else { return nil }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 200_000 ? size - 200_000 : 0)
        let tail = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
        var title: String?, custom: String?, last: String?
        for l in tail.split(separator: "\n") {
            guard l.contains("-title\"") || l.contains("last-prompt"),
                  let j = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else { continue }
            if let t = j["customTitle"] as? String { custom = t }
            if let t = j["aiTitle"] as? String { title = t }
            if let t = j["lastPrompt"] as? String { last = t }
        }
        let name = custom ?? title ?? firstPrompt ?? last ?? "Conversazione"
        return TermSession(id: f.deletingPathExtension().lastPathComponent, file: f, cwd: cwd,
                           title: ChatSession.titleFrom(name), modified: modified)
    }

    nonisolated static func userText(_ j: [String: Any]) -> String? {
        let c = (j["message"] as? [String: Any])?["content"]
        var t: String?
        if let s = c as? String { t = s }
        else if let a = c as? [[String: Any]] { t = a.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        guard let t = t?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !t.hasPrefix("<") else { return nil }
        return t
    }

    /* la conversazione intera, come la mostra Beam */
    nonisolated static func items(_ f: URL) -> [ChatItem] {
        guard let data = try? String(contentsOf: f, encoding: .utf8) else { return [] }
        var out: [ChatItem] = []
        var toolIndex: [String: Int] = [:]
        for l in data.split(separator: "\n") {
            guard let j = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else { continue }
            if j["isSidechain"] as? Bool == true || j["isMeta"] as? Bool == true || j["isCompactSummary"] as? Bool == true { continue }
            switch j["type"] as? String {
            case "user":
                let c = (j["message"] as? [String: Any])?["content"]
                if let a = c as? [[String: Any]] {
                    for b in a where b["type"] as? String == "tool_result" {
                        guard let id = b["tool_use_id"] as? String, let i = toolIndex[id] else { continue }
                        out[i].ok = (b["is_error"] as? Bool) != true
                        out[i].detail = ChatSession.condense(ChatSession.resultText(b["content"]))
                    }
                }
                if let t = userText(j) { out.append(ChatItem(kind: .user, text: t, done: true)) }
            case "assistant":
                for b in ((j["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? [] {
                    if b["type"] as? String == "text", let t = b["text"] as? String,
                       !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out.append(ChatItem(kind: .assistant, text: t, done: true))
                    } else if b["type"] as? String == "tool_use" {
                        let raw = b["name"] as? String ?? ""
                        if ToolLook.hidden(raw) { continue }
                        let input = b["input"] as? [String: Any] ?? [:]
                        let arg = ToolLook.argument(raw, input)
                        out.append(ChatItem(kind: .tool, text: ToolLook.of(raw, arg).verb, toolId: b["id"] as? String, tool: raw, arg: arg, done: true))
                        if let id = b["id"] as? String { toolIndex[id] = out.count - 1 }
                    }
                }
            case "system":
                if j["subtype"] as? String == "compact_boundary" {
                    out.append(ChatItem(kind: .info, text: "Conversazione compattata", done: true))
                }
            default: break
            }
        }
        return Array(out.suffix(400))
    }

    /* una conversazione del Terminale diventa una chat di Beam (o si apre, se c'è già) */
    static func continueHere(_ s: TermSession) {
        if let c = Chats.shared.list.first(where: { $0.claudeSession == s.id }) {
            syncIfChanged(c, force: true)
            Store.shared.nav = .chat(c.id)
            return
        }
        let c = Chats.shared.new()
        c.title = s.title
        c.cwd = s.cwd
        c.claudeSession = s.id
        c.projectId = Projects.shared.list.first { $0.folder.map { s.cwd == $0 || s.cwd.hasPrefix($0 + "/") } ?? false }?.id
        if let pr = c.project?.profile { c.profile = pr }
        c.items = items(s.file)
        c.items.append(ChatItem(kind: .info, text: "Continuata dal Terminale", done: true))
        c.updated = Date()
        c.syncedAt = Date()
        Chats.shared.save()
    }

    static func file(of chat: ChatSession) -> URL? {
        guard let sid = chat.claudeSession else { return nil }
        let escaped = chat.cwd.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let guess = root.appendingPathComponent(String(escaped)).appendingPathComponent(sid + ".jsonl")
        if FileManager.default.fileExists(atPath: guess.path) { return guess }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.map { $0.appendingPathComponent(sid + ".jsonl") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /* tornando dal Terminale: i messaggi scritti lì compaiono anche qui */
    static func syncIfChanged(_ chat: ChatSession, force: Bool = false) {
        guard !chat.running, let f = file(of: chat),
              let m = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return }
        let seen = chat.syncedAt ?? chat.updated
        guard force || m > seen.addingTimeInterval(5) else { return }
        let fresh = items(f)
        guard !fresh.isEmpty else { return }
        chat.closeProcess()
        chat.items = fresh
        chat.items.append(ChatItem(kind: .info, text: "Aggiornata con i messaggi del Terminale", done: true))
        chat.syncedAt = Date()
        chat.updated = max(chat.updated, m)
        Chats.shared.save()
    }

    /* `claude --resume` nella stessa cartella, con la stessa finestra di Chrome */
    static func open(_ chat: ChatSession) {
        let dir = Paths.beamHome.appendingPathComponent("lavoro/terminale")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let q: (String) -> String = { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var lines = ["#!/bin/zsh -l", "cd \(q(chat.cwd)) || exit 1", "export BEAM_SESSION=\(q(chat.beamSession))"]
        if !chat.profile.isEmpty { lines.append("export BEAM_PROFILE=\(q(chat.profile))") }
        lines.append("clear")
        lines.append(chat.claudeSession.map { "exec claude --resume \(q($0))" } ?? "exec claude")
        let f = dir.appendingPathComponent((chat.claudeSession ?? chat.beamSession) + ".command")
        /* la stessa conversazione non resta accesa anche qui */
        chat.closeProcess()
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
            chat.syncedAt = Date()
            NSWorkspace.shared.open(f)
            Store.shared.say("Aperta nel Terminale: quando torni qui, Beam carica i messaggi nuovi")
        } catch {
            Store.shared.lastError = "Non riesco ad aprire il Terminale: \(error.localizedDescription)"
        }
    }
}

/* «Dal Terminale»: le conversazioni recenti di Claude Code, da continuare qui */
struct TerminalSessionsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var list: [TermSession]?
    @State private var query = ""

    var shown: [TermSession] {
        let l = list ?? []
        guard !query.isEmpty else { return l }
        return l.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.cwd.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Continua dal Terminale").font(.title2.weight(.semibold))
                    Text("Le conversazioni di Claude Code aperte nel Terminale: continuale qui, con la stessa memoria.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Chiudi") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            TextField("Cerca", text: $query).textFieldStyle(.roundedBorder).padding(.horizontal, 20).padding(.bottom, 10)
            Divider()
            if let _ = list {
                if shown.isEmpty {
                    Text("Nessuna conversazione del Terminale negli ultimi 45 giorni.").foregroundStyle(.secondary).frame(maxHeight: .infinity)
                } else {
                    List(shown) { s in
                        let inBeam = Chats.shared.list.contains { $0.claudeSession == s.id }
                        Button {
                            TerminalBridge.continueHere(s)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "terminal").foregroundStyle(BeamTheme.accent).frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.title).lineLimit(1)
                                    Text((s.cwd as NSString).abbreviatingWithTildeInPath + " · " + agoText(s.modified))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(inBeam ? "Apri" : "Continua qui").font(.callout).foregroundStyle(BeamTheme.accent)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.inset)
                }
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .frame(width: 640, height: 560)
        .task {
            let l = await Task.detached { TerminalBridge.recent() }.value
            list = l
        }
    }
}

// MARK: - Modello, sforzo, contesto, coda

struct ModelMenu: View {
    @ObservedObject var chat: ChatSession
    static let models: [(String, String)] = [("", "Come nel Terminale"), ("opus", "Opus"), ("sonnet", "Sonnet"),
                                              ("haiku", "Haiku"), ("claude-fable-5-2", "Fable")]
    static let efforts: [(String, String)] = [("", "Come nel Terminale"), ("low", "Basso"), ("medium", "Medio"),
                                               ("high", "Alto"), ("xhigh", "Molto alto"), ("max", "Massimo")]
    var label: String {
        let m = ModelMenu.models.first { $0.0 == chat.model && !chat.model.isEmpty }?.1 ?? ModelMenu.short(chat.modelUsed)
        let e = ModelMenu.efforts.first { $0.0 == chat.effort && !chat.effort.isEmpty }?.1.lowercased()
        return [m, e].compactMap { $0 }.joined(separator: " · ")
    }
    static func short(_ id: String?) -> String? {
        guard let id else { return nil }
        for n in ["opus", "sonnet", "haiku", "fable"] where id.contains(n) { return n.capitalized }
        return id
    }
    var body: some View {
        Menu {
            Picker("Modello", selection: $chat.model) { ForEach(ModelMenu.models, id: \.0) { Text($0.1).tag($0.0) } }
                .pickerStyle(.inline)
            Picker("Sforzo", selection: $chat.effort) { ForEach(ModelMenu.efforts, id: \.0) { Text($0.1).tag($0.0) } }
                .pickerStyle(.inline)
        } label: {
            Label(label.isEmpty ? "Modello" : label, systemImage: "cpu")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .help("Modello e sforzo di questa chat (si possono cambiare anche a metà)")
        .onChange(of: chat.model) { _, _ in Chats.shared.save(); chat.prewarm() }
        .onChange(of: chat.effort) { _, _ in Chats.shared.save(); chat.prewarm() }
    }
}

/* quanto contesto resta, e «Compatta» come /compact nel Terminale */
struct ContextMeter: View {
    @ObservedObject var chat: ChatSession
    @State private var open = false
    var body: some View {
        if let used = chat.contextUsed {
            /* finché non si sa la finestra del modello: i token, non una percentuale inventata */
            let window = chat.contextWindow ?? 0
            let f = window > 0 ? min(1, Double(used) / Double(window)) : 0
            let label = window > 0 ? "\(Int(f * 100))%" : "\(used / 1000)k"
            Button { open.toggle() } label: {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(Color.primary.opacity(0.15), lineWidth: 2.5)
                        Circle().trim(from: 0, to: f)
                            .stroke(f > 0.8 ? BeamTheme.stop : f > 0.6 ? BeamTheme.wait : BeamTheme.accent,
                                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 13, height: 13)
                    Text(label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $open, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Contesto").font(.headline)
                    Text((window > 0 ? "\(used / 1000)k di \(window / 1000)k token usati (\(Int(f * 100))%)." : "\(used / 1000)k token usati.") +
                         " Una parte c'è già dal primo messaggio: le istruzioni di Claude Code, i connettori e le skill, il CLAUDE.md della cartella. Quando si riempie, Claude compatta da solo; puoi farlo prima per alleggerire la conversazione.")
                        .font(.callout).foregroundStyle(.secondary).frame(width: 260, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Compatta la conversazione") { open = false; chat.compact() }.disabled(chat.running)
                }
                .padding(14)
            }
            .help("Contesto usato: \(label). Clic per compattare la conversazione.")
        }
    }
}
