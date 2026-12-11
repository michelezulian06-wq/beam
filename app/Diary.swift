// Beam — il diario dei progetti.
//
// Chiudere una chat in cui si è lavorato non la cancella: finisce nel diario
// del suo progetto (~/.beam/diario), con un riassunto di Haiku (fatto, dove,
// da fare). Dal diario si riapre con tutta la conversazione, e le chat nuove
// del progetto ricevono gli ultimi riassunti, così Claude sa cosa c'è già.

import SwiftUI
import AppKit

struct DiaryEntry: Codable, Identifiable, Hashable {
    var id: UUID                // lo stesso della chat
    var title: String
    var projectId: UUID?
    var closed: Date
    var summary: String?        // nil: in corso (o non riuscito, vedi failed)
    var failed: Bool?
}

@MainActor
final class Diary: ObservableObject {
    static let shared = Diary()
    @Published var entries: [DiaryEntry] = []       // la più recente prima
    @Published var working: Set<UUID> = []

    private var dir: URL { Paths.beamHome.appendingPathComponent("diario") }
    private var index: URL { dir.appendingPathComponent("index.json") }
    func file(_ id: UUID) -> URL { dir.appendingPathComponent(id.uuidString + ".json") }

    func load() {
        guard let d = try? Data(contentsOf: index),
              let list = try? JSONDecoder().decode([DiaryEntry].self, from: d) else { return }
        entries = list.sorted { $0.closed > $1.closed }
        /* l'app chiusa mentre Haiku riassumeva: si riprende */
        for e in entries where e.summary == nil && e.failed != true { retry(e) }
    }

    func save() {
        guard !Paths.dryRun else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(entries) { try? d.write(to: index, options: .atomic) }
    }

    func of(_ project: UUID?) -> [DiaryEntry] { entries.filter { $0.projectId == project } }

    /* una domanda e via, o una chat vuota, non è lavoro da ricordare */
    static func worthKeeping(_ c: ChatSession) -> Bool {
        let users = c.items.filter { $0.kind == .user }.count
        return users >= 2 || (users >= 1 && c.items.contains { $0.kind == .tool })
    }

    func archive(_ c: ChatSession) {
        guard !Paths.dryRun else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(c.saved), (try? d.write(to: file(c.id), options: .atomic)) != nil else {
            Store.shared.lastError = "Non riesco a salvare la chat nel diario"
            return
        }
        entries.removeAll { $0.id == c.id }
        entries.insert(DiaryEntry(id: c.id, title: c.title, projectId: c.projectId, closed: Date()), at: 0)
        save()
        summarize(c.id, Diary.transcript(c.items))
    }

    func retry(_ e: DiaryEntry) {
        guard let d = try? Data(contentsOf: file(e.id)),
              let s = try? JSONDecoder().decode(ChatSession.Saved.self, from: d) else { return }
        update(e.id) { $0.failed = nil }
        summarize(e.id, Diary.transcript(s.items))
    }

    private func update(_ id: UUID, _ f: (inout DiaryEntry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        f(&entries[i])
        save()
    }

    private func summarize(_ id: UUID, _ transcript: String) {
        working.insert(id)
        Task.detached {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("beam-diario-\(id.uuidString).txt")
            try? transcript.write(to: tmp, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let ask = "Riassumi la sessione di lavoro qui sopra per il diario del progetto, in italiano. Usa al massimo tre parti, " +
                "in markdown, ognuna con un titolo in grassetto su una riga e sotto un elenco puntato breve: **Fatto**, " +
                "**Dove** (siti, pagine, file), **Da fare** (solo se resta qualcosa di aperto). Massimo 8 punti in tutto. " +
                "Scrivi solo quello che è stato fatto davvero, non quello che è stato solo proposto. Niente preamboli."
            let r = Shell.run("/bin/zsh", ["-lc", "cd ~ && claude -p --model haiku --no-session-persistence --strict-mcp-config --tools '' " +
                                           "--disable-slash-commands --setting-sources '' \"$1\" < \"$2\"", "beam", ask, tmp.path])
            let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            await MainActor.run {
                let d = Diary.shared
                d.working.remove(id)
                d.update(id) { e in
                    if r.code == 0 && !out.isEmpty { e.summary = out; e.failed = nil } else { e.failed = true }
                }
            }
        }
    }

    static func transcript(_ items: [ChatItem]) -> String {
        var lines: [String] = []
        var tools: [String] = []
        func flush() { if !tools.isEmpty { lines.append("Claude (passi): " + tools.joined(separator: "; ")); tools = [] } }
        for it in items {
            switch it.kind {
            case .tool:
                let name = (it.tool ?? "").replacingOccurrences(of: "mcp__plugin_beam-chrome_beam__", with: "")
                let what = [name, it.arg, it.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
                tools.append(String(what.prefix(160)) + (it.ok ? "" : " (non riuscito)"))
            case .user: flush(); lines.append("Persona: " + String(it.text.prefix(1500)))
            case .assistant: flush(); lines.append("Claude: " + String(it.text.prefix(1500)))
            case .error: flush(); lines.append("Errore: " + String(it.text.prefix(300)))
            case .info: continue
            }
        }
        flush()
        let t = lines.joined(separator: "\n")
        return t.count > 40_000 ? String(t.prefix(12_000)) + "\n[…]\n" + String(t.suffix(28_000)) : t
    }

    /* torna tra le chat aperte, con tutta la conversazione: Claude ricorda */
    func reopen(_ e: DiaryEntry) {
        guard let d = try? Data(contentsOf: file(e.id)),
              let s = try? JSONDecoder().decode(ChatSession.Saved.self, from: d) else {
            Store.shared.lastError = "Questa chat non si trova più nel diario"
            return
        }
        let c = Chats.shared.get(e.id) ?? ChatSession(s)
        if Chats.shared.get(e.id) == nil { Chats.shared.list.insert(c, at: 0) }
        Chats.shared.save()
        entries.removeAll { $0.id == e.id }
        save()
        try? FileManager.default.removeItem(at: file(e.id))
        Store.shared.nav = .chat(c.id)
    }

    func delete(_ e: DiaryEntry) {
        if let d = try? Data(contentsOf: file(e.id)), let s = try? JSONDecoder().decode(ChatSession.Saved.self, from: d) {
            for p in s.items.flatMap({ $0.images ?? [] }) where p.hasPrefix(Attach.dir.path) {
                try? FileManager.default.removeItem(atPath: p)
            }
        }
        try? FileManager.default.removeItem(at: file(e.id))
        entries.removeAll { $0.id == e.id }
        save()
    }

    /* per il primo messaggio di una chat nuova nel progetto */
    func note(for project: Project?) -> String? {
        guard let pr = project else { return nil }
        let last = of(pr.id).filter { $0.summary != nil }.prefix(4)
        guard !last.isEmpty else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.dateFormat = "d MMM"
        let body = last.map { e in
            "— \(f.string(from: e.closed)), «\(e.title)»:\n" + String((e.summary ?? "").prefix(900))
        }.joined(separator: "\n")
        return "[Dal diario del progetto «\(pr.name)»: le ultime sessioni chiuse, la più recente prima. " +
            "Tienine conto se servono (cosa c'è già, cosa era rimasto da fare), senza riassumerle alla persona.]\n" + body
    }
}

// MARK: - Pagina di un progetto: chat aperte e diario

struct ProjectDetailView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var projects = Projects.shared
    @ObservedObject var chats = Chats.shared
    @ObservedObject var diary = Diary.shared
    let projectId: UUID?
    @State private var editing: Project?

    var project: Project? { projectId.flatMap { projects.get($0) } }

    var body: some View {
        let open = chats.list.filter { $0.projectId == projectId }
        let entries = diary.of(projectId)
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if !open.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        PanelHeader(title: "Chat aperte", count: open.count) { EmptyView() }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                            ForEach(open) { c in OpenChatCard(chat: c, index: chats.list.firstIndex { $0.id == c.id } ?? 99) }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    PanelHeader(title: "Diario", count: entries.count) { EmptyView() }
                    if entries.isEmpty {
                        Text("Quando chiudi una chat in cui avete lavorato, qui trovi il suo riassunto: cosa è stato fatto, dove, cosa resta. Le chat nuove del progetto lo ricevono, così Claude sa già a che punto siete.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .beamPanel()
                    } else {
                        ForEach(entries) { DiaryRow(entry: $0) }
                    }
                }
            }
            .padding(.horizontal, 36).padding(.vertical, 30)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(project?.name ?? "Senza progetto")
        .navigationSubtitle("")
        .sheet(item: $editing) { pr in ProjectEditor(project: pr, isNew: false).environmentObject(store) }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { store.nav = .projects } label: { Label("Tutti i progetti", systemImage: "chevron.left") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Image(systemName: project == nil ? "tray.fill" : "folder.fill").font(.title)
                    .foregroundStyle(project?.color ?? .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project?.name ?? "Senza progetto").font(.title2.weight(.semibold))
                    if let pr = project {
                        Text([pr.sites.prefix(3).joined(separator: ", "), pr.folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? ""]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Le chat chiuse che non erano in un progetto").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let pr = project {
                    Button { editing = pr } label: { Label("Modifica", systemImage: "slider.horizontal.3") }
                }
                Button { _ = Chats.shared.new(project: project) } label: { Label("Nuova chat", systemImage: "square.and.pencil") }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

struct DiaryRow: View {
    @ObservedObject var diary = Diary.shared
    let entry: DiaryEntry
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(entry.title).font(.headline).lineLimit(1)
                Text(entry.closed.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                    .font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Button { diary.reopen(entry) } label: { Label("Riapri", systemImage: "arrow.uturn.backward") }
                    .controlSize(.small)
                    .help("Torna tra le chat aperte, con tutta la conversazione: Claude ricorda")
                Menu {
                    Button("Riapri") { diary.reopen(entry) }
                    if entry.summary != nil { Button("Rifai il riassunto") { diary.retry(entry) } }
                    Button("Copia il riassunto") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.title + "\n\n" + (entry.summary ?? ""), forType: .string)
                    }.disabled(entry.summary == nil)
                    Divider()
                    Button("Elimina…", role: .destructive) { confirmDelete = true }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            if diary.working.contains(entry.id) {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Riassunto in corso…").foregroundStyle(.secondary) }
            } else if let s = entry.summary {
                MarkdownText(text: s).textSelection(.enabled)
            } else {
                HStack(spacing: 8) {
                    Text("Riassunto non riuscito").foregroundStyle(.secondary)
                    Button("Riprova") { diary.retry(entry) }.controlSize(.small)
                }
            }
        }
        .beamPanel()
        .confirmationDialog("Eliminare «\(entry.title)» dal diario?", isPresented: $confirmDelete) {
            Button("Elimina", role: .destructive) { diary.delete(entry) }
        } message: { Text("La conversazione non si potrà più riaprire da Beam.") }
    }
}
