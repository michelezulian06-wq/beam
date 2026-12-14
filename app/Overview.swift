// Beam — la Panoramica e le righe delle chat nella barra laterale.
//
// La Panoramica serve a partire: com'è collegato Chrome, una nuova chat
// scritta subito, i progetti su cui torni, le finestre che Claude ha aperto.
// Profili, cronologia e credenziali stanno nella barra laterale; le regole
// nelle Impostazioni. Qui niente che non serva.

import SwiftUI
import AppKit

// MARK: - Panoramica

struct OverviewView: View {
    @EnvironmentObject var store: Store
    @State private var editing: Project?
    @State private var editingIsNew = false
    @State private var files: [String] = []
    @State private var dropping = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                HubWarning()
                StatusStrip()
                NewChatCard(files: $files, dropping: dropping)
                if !store.approvals.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        PanelHeader("Tocca a te", count: store.approvals.count)
                        ForEach(store.approvals) { ApprovalCard(a: $0) }
                    }
                }
                if !store.picks.isEmpty { PicksPanel() }
                OpenChatsPanel()
                ProjectsPanel { pr, isNew in editingIsNew = isNew; editing = pr }
                WindowsPanel()
            }
            .padding(.horizontal, 36).padding(.vertical, 30)
            .frame(maxWidth: 1080, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Panoramica")
        .navigationSubtitle("")
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { Attach.drop($0) { p in if !files.contains(p) { files.append(p) } } }
        .sheet(item: $editing) { pr in ProjectEditor(project: pr, isNew: editingIsNew).environmentObject(store) }
    }
}

/* hub spento o di un'altra versione: prima di tutto il resto */
struct HubWarning: View {
    @EnvironmentObject var store: Store
    @ObservedObject var updater = Updater.shared
    var body: some View {
        if store.hubDown {
            warn("bolt.slash.fill", .red, "L'hub non risponde: Claude non può usare il browser.", "Avvia hub") { Task { await store.startOrReplaceHub() } }
        } else if let old = store.oldHub {
            warn("arrow.triangle.2.circlepath", .orange, "È acceso l'hub v\(old) del plugin; l'app vuole la v\(Paths.bundledVersion ?? "?").", "Usa la v\(Paths.bundledVersion ?? "?")") { Task { await store.restartHub() } }
        } else if store.versionMismatch, let s = store.state {
            warn("arrow.triangle.2.circlepath", .orange, "L'hub acceso (v\(s.version)) ha un codice diverso dall'app: si aggiorna da solo appena è libero.", "Aggiorna ora") { Task { await store.restartHub() } }
        }
        if let v = updater.ready {
            warn("arrow.down.app.fill", BeamTheme.accent, "Beam \(v) è pronta: si installa da sola quando le chat sono ferme e non stai usando Beam.", "Installa ora") { updater.apply() }
        }
    }
    func warn(_ icon: String, _ c: Color, _ text: String, _ button: String, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(c).font(.title3)
            Text(text)
            Spacer()
            Button(button, action: action).buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(c.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(c.opacity(0.3)))
    }
}

/* una riga: cosa fa Claude, com'è collegato Chrome, quanto c'è aperto */
struct StatusStrip: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared

    var body: some View {
        let s = summary
        HStack(spacing: 18) {
            HStack(spacing: 10) {
                BeamDot(size: 10, color: s.color, live: s.live).frame(width: 16, height: 16)
                Text(s.title).font(.title3.weight(.semibold))
            }
            chrome
            let n = connections
            fact(n == 1 ? "1 connessione" : "\(n) connessioni", "point.3.connected.trianglepath.dotted",
                 help: "Profili Chrome che Beam usa adesso: il tuo Chrome e i profili gestiti accesi")
            fact(store.sessions.count == 1 ? "1 finestra" : "\(store.sessions.count) finestre", "macwindow",
                 help: "Finestre e schede in cui lavora Claude")
            Spacer(minLength: 8)
            if store.paused {
                Button { store.setPause(false) } label: { Label("Riprendi", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent).tint(BeamTheme.fine)
            }
        }
        .font(.callout)
        .lineLimit(1)
    }

    var summary: (title: String, color: Color, live: Bool) {
        if store.hubDown { return ("Beam è spento", BeamTheme.stop, false) }
        if store.paused { return ("In pausa", BeamTheme.stop, false) }
        if !store.approvals.isEmpty { return ("Claude aspetta te", BeamTheme.wait, true) }
        let n = chats.running.count
        if n > 1 { return ("Claude lavora in \(n) chat", BeamTheme.accent, true) }
        if n == 1 || store.running != nil { return ("Claude lavora", BeamTheme.accent, true) }
        return ("Pronto", BeamTheme.fine, false)
    }

    /* il tuo Chrome più i profili gestiti accesi */
    var connections: Int {
        let direct = store.direct?.connected == true ? max(1, store.direct?.profiles.count ?? 1) : 0
        let managed = store.targets.filter { $0.isManaged && ($0.state == "headless" || $0.state == "visible") }.count
        return direct + managed
    }

    @ViewBuilder var chrome: some View {
        let d = store.direct
        if let d, d.enabled != false, d.connected {
            fact("Chrome collegato", "bolt.horizontal.fill", color: BeamTheme.fine)
        } else if let d, d.enabled != false, d.waiting {
            fact("In Chrome clicca «Consenti»", "hand.tap.fill", color: BeamTheme.wait)
        } else if let d, d.enabled != false, d.available {
            HStack(spacing: 6) {
                fact("Chrome non collegato", "bolt.horizontal", color: BeamTheme.wait)
                Button("Collega") { store.directConnect() }.controlSize(.small)
                    .disabled(store.busy.contains("direct"))
            }
        } else {
            fact("Chrome da attivare", "exclamationmark.triangle", color: BeamTheme.wait,
                 help: "Apri chrome://inspect/#remote-debugging in Chrome e attiva il debug remoto")
        }
    }

    func fact(_ text: String, _ icon: String, color: Color = .secondary, help: String = "") -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).foregroundStyle(.secondary)
        }
        .help(help)
    }
}

/* la chat nuova si scrive qui: Invio e parte, nel progetto scelto */
struct NewChatCard: View {
    @EnvironmentObject var store: Store
    @ObservedObject var projects = Projects.shared
    @Binding var files: [String]
    var dropping = false
    @State private var text = ""
    @State private var projectId: UUID?
    @FocusState private var focused: Bool

    var project: Project? { projects.list.first { $0.id == projectId } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("", text: $text, prompt: Text("Cosa facciamo?"), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.title3)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(start)
            if !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(files, id: \.self) { f in
                            HStack(spacing: 6) {
                                if Attach.isImage(f), let img = NSImage(contentsOfFile: f) {
                                    Image(nsImage: img).resizable().scaledToFill().frame(width: 22, height: 22)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                } else {
                                    Image(systemName: Attach.isFolder(f) ? "folder" : "doc").foregroundStyle(.secondary)
                                }
                                Text(URL(fileURLWithPath: f).lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180)
                                Button { files.removeAll { $0 == f } } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                            }
                            .font(.callout)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                    }
                }
            }
            HStack(spacing: 10) {
                Menu {
                    Button("Nessun progetto") { projectId = nil }
                    if !projects.list.isEmpty { Divider() }
                    ForEach(projects.list) { pr in Button(pr.name) { projectId = pr.id } }
                } label: {
                    Label(project?.name ?? "Nessun progetto", systemImage: project == nil ? "tray" : "folder.fill")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Il progetto dà a Claude cartella, profilo, siti e note")
                if let f = project?.folder {
                    Text((f as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text(files.isEmpty ? "Trascina qui file o foto · Invio per mandare" : "Invio per mandare").font(.caption).foregroundStyle(.tertiary)
                Button(action: start) { Image(systemName: "arrow.up").font(.body.weight(.semibold)) }
                    .buttonStyle(.borderedProminent).tint(BeamTheme.deep).clipShape(Circle())
                    .disabled((text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty) || store.paused)
                    .help(store.paused ? "Beam è in pausa" : "Nuova chat con questo messaggio")
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(BeamTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(dropping ? BeamTheme.accent : focused ? BeamTheme.accent.opacity(0.5) : BeamTheme.line, lineWidth: dropping ? 2 : 1))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { focused = true }
    }

    func start() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || !files.isEmpty, !store.paused else { return }
        let c = Chats.shared.new(project: project)
        let f = files
        text = ""
        files = []
        c.send(t, images: f)
    }
}

/* i progetti, dal più usato di recente: clic = torna all'ultima chat */
struct ProjectsPanel: View {
    @ObservedObject var projects = Projects.shared
    @ObservedObject var chats = Chats.shared
    var edit: (Project, Bool) -> Void

    func last(_ pr: Project) -> ChatSession? {
        chats.list.filter { $0.projectId == pr.id && !$0.isEmpty }.max { $0.updated < $1.updated }
    }

    var body: some View {
        let sorted = projects.list.sorted { (last($0)?.updated ?? .distantPast) > (last($1)?.updated ?? .distantPast) }
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Progetti", count: projects.list.count) {
                Button { edit(Project(name: ""), true) } label: { Label("Nuovo", systemImage: "plus") }
                    .buttonStyle(.borderless)
            }
            if sorted.isEmpty {
                Text("Un progetto per cliente: cartella del codice, profilo Chrome, siti con l'accesso e le regole. Ogni chat del progetto li conosce già.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .beamPanel()
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14)], spacing: 14) {
                    ForEach(sorted.prefix(9)) { pr in ProjectCard(project: pr, last: last(pr), edit: { edit(pr, false) }) }
                }
            }
        }
    }
}

struct ProjectCard: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    let project: Project
    let last: ChatSession?
    var edit: () -> Void
    @State private var hover = false

    var body: some View {
        let n = chats.list.filter { $0.projectId == project.id && !$0.isEmpty }.count
        let running = chats.list.contains { $0.projectId == project.id && $0.running }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(project.color)
                Text(project.name).font(.headline).lineLimit(1)
                if running { BeamDot(size: 7) }
                Spacer(minLength: 4)
                if hover {
                    Button { _ = Chats.shared.new(project: project) } label: { Image(systemName: "square.and.pencil") }
                        .buttonStyle(.borderless).help("Nuova chat nel progetto")
                }
            }
            Text(last?.title ?? "Nessuna chat ancora")
                .foregroundStyle(last == nil ? .tertiary : .secondary).lineLimit(1)
            HStack(spacing: 6) {
                if let site = project.sites.first {
                    Text(site + (project.sites.count > 1 ? " +\(project.sites.count - 1)" : ""))
                } else if let f = project.folder {
                    Text((f as NSString).lastPathComponent)
                }
                Spacer(minLength: 4)
                if let last { Text(n == 1 ? agoText(last.updated) : "\(n) chat · " + agoText(last.updated)) }
            }
            .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(hover ? BeamTheme.accent.opacity(0.4) : BeamTheme.line))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            if let last { store.nav = .chat(last.id) } else { _ = Chats.shared.new(project: project) }
        }
        .contextMenu {
            Button("Nuova chat") { _ = Chats.shared.new(project: project) }
            Button("Modifica il progetto…", action: edit)
        }
        .help(last != nil ? "Torna all'ultima chat del progetto" : "Nuova chat nel progetto")
    }
}

/* il profilo della chat, con il suo stato addosso */
struct ChatAvatar: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    var size: CGFloat = 24
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let pr = chat.project {
                Circle().fill(pr.color).frame(width: size, height: size)
                    .overlay(Text(pr.initial).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white))
            } else {
                Circle().fill(BeamTheme.panel).frame(width: size, height: size)
                    .overlay(Image(systemName: "text.bubble").font(.system(size: size * 0.42)).foregroundStyle(.secondary))
            }
            if chat.waitingApproval {
                badge(Image(systemName: "hand.raised.fill"), BeamTheme.wait)
            } else if chat.running {
                BeamDot(size: size * 0.34)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
            }
        }
    }
    func badge(_ i: Image, _ c: Color) -> some View {
        i.font(.system(size: size * 0.26, weight: .bold)).foregroundStyle(.white)
            .frame(width: size * 0.46, height: size * 0.46)
            .background(Circle().fill(c))
            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
            .offset(x: 3, y: 3)
    }
}

// MARK: finestre

struct WindowsPanel: View {
    @EnvironmentObject var store: Store
    var body: some View {
        /* zero finestre lo dice già la striscia in alto */
        if !store.sessions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader("Finestre aperte", count: store.sessions.count)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14)], spacing: 14) {
                    ForEach(store.sessions) { WindowCard(s: $0) }
                }
            }
        }
    }
}

struct WindowCard: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    let s: SessionRow
    @State private var hover = false

    var owner: ChatSession? { chats.list.first { $0.beamSession == s.session } }
    var profile: BeamProfile? {
        guard let p = s.profile else { return nil }
        return store.targets.first { $0.beamName == p || $0.name == p || $0.chrome == p }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let n = store.lastThumb(session: s.session, profile: s.profile) {
                        ThumbFill(n: n)
                    } else {
                        ZStack {
                            Rectangle().fill(Color.primary.opacity(0.04))
                            Image(systemName: s.managed == true ? "cpu" : "globe").font(.system(size: 26)).foregroundStyle(.tertiary)
                        }
                    }
                }
                .frame(height: 138)
                .frame(maxWidth: .infinity)
                .clipped()
                if hover {
                    HStack(spacing: 6) {
                        Button { store.focusSession(s) } label: { Image(systemName: "macwindow") }
                            .help("Porta davanti la finestra")
                        Button { store.endSession(s) } label: { Image(systemName: "xmark") }
                            .help("Chiudi la finestra")
                    }
                    .buttonStyle(.borderless)
                    .padding(6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
                    .transition(.opacity)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(s.title?.isEmpty == false ? s.title! : "(senza titolo)").fontWeight(.medium).lineLimit(1)
                HStack(spacing: 6) {
                    if let p = profile { Avatar(p: p, size: 14, live: false) }
                    Text(host(s.url)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if let o = owner {
                        Text(o.title).font(.caption).foregroundStyle(BeamTheme.accent).lineLimit(1)
                    } else {
                        Text(s.session).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.panel))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(hover ? BeamTheme.accent.opacity(0.4) : BeamTheme.line))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .onTapGesture {
            if let o = owner { store.nav = .chat(o.id) } else { store.focusSession(s) }
        }
        .help(owner != nil ? "Apri la chat «\(owner!.title)»" : "Porta davanti la finestra")
    }

    func host(_ u: String?) -> String {
        guard let u, let h = URL(string: u)?.host else { return u ?? "" }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}

/* l'ultima immagine di una pagina, a tutta larghezza */
struct ThumbFill: View {
    @EnvironmentObject var store: Store
    let n: Int
    @State private var img: NSImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.04))
            if let img {
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .task(id: n) { img = await store.thumb(n) }
    }
}

struct PicksPanel: View {
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Indicati con ⌥clic", count: store.picks.count) {
                Button("Togli") { store.clearPicks() }.buttonStyle(.borderless)
            }
            VStack(alignment: .leading, spacing: 9) {
                ForEach(store.picks) { p in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(p.n)").font(.caption2.bold()).foregroundStyle(.white)
                            .frame(width: 17, height: 17).background(Circle().fill(BeamTheme.deep))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.what).lineLimit(1)
                            Text(p.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            .beamPanel()
        }
    }
}

// MARK: - Barra laterale

struct SidebarChatRow: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    @State private var hover = false
    var body: some View {
        HStack(spacing: 9) {
            ChatAvatar(chat: chat, size: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(chat.title).lineLimit(1)
                    .fontWeight(chat.unread ? .semibold : .regular)
                Group {
                    if chat.waitingApproval {
                        Text("aspetta te").foregroundStyle(BeamTheme.wait)
                    } else if chat.running {
                        Text(chat.status.isEmpty ? "lavora" : chat.status).foregroundStyle(.secondary)
                    } else {
                        Text([chat.projectId.flatMap { Projects.shared.get($0)?.name } ?? chat.target?.name,
                              chat.isEmpty ? nil : agoText(chat.updated)].compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 2)
            if hover && !chat.running {
                Button { Chats.shared.close(chat) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Chiudi la chat (e la sua finestra di Chrome)")
            } else if chat.unread {
                Circle().fill(BeamTheme.accent).frame(width: 7, height: 7)
            }
        }
        .padding(.vertical, 2)
        .onHover { hover = $0 }
    }
}

/* Progetti: tutti, a schede. Ogni scheda porta le sue chat aperte */
struct ProjectsView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var projects = Projects.shared
    @ObservedObject var chats = Chats.shared
    @ObservedObject var diary = Diary.shared
    @State private var editing: Project?
    @State private var editingIsNew = false

    func last(_ pr: Project) -> Date {
        chats.list.filter { $0.projectId == pr.id && !$0.isEmpty }.map(\.updated).max() ?? .distantPast
    }

    var body: some View {
        let sorted = projects.list.sorted { last($0) > last($1) }
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 16, alignment: .top)], alignment: .leading, spacing: 16) {
                ForEach(sorted) { pr in ProjectTile(project: pr) { editingIsNew = false; editing = pr } }
                let loose = Diary.shared.of(nil)
                if !loose.isEmpty {
                    Button { store.nav = .project(nil) } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "tray.fill").foregroundStyle(.secondary)
                                Text("Senza progetto").font(.headline)
                            }
                            Text("\(loose.count) chat chiuse, con il riassunto").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.panel))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(BeamTheme.line))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button { editingIsNew = true; editing = Project(name: "") } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus").font(.title2)
                        Text("Nuovo progetto").font(.headline)
                        Text("cartella, profilo Chrome, siti con l'accesso e note")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .foregroundStyle(BeamTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 150)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(BeamTheme.accent.opacity(0.35), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 36).padding(.vertical, 30)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Progetti")
        .navigationSubtitle("")
        .sheet(item: $editing) { pr in ProjectEditor(project: pr, isNew: editingIsNew).environmentObject(store) }
    }
}

struct ProjectTile: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    @ObservedObject var diary = Diary.shared
    let project: Project
    var edit: () -> Void
    @State private var hover = false

    var body: some View {
        let mine = chats.list.filter { $0.projectId == project.id }.sorted { $0.updated > $1.updated }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { store.nav = .project(project.id) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(project.color)
                        Text(project.name).font(.headline).lineLimit(1)
                    }
                }
                .buttonStyle(.plain).help("Apri il progetto: chat e diario")
                if mine.contains(where: \.running) { BeamDot(size: 7) }
                Spacer(minLength: 4)
                Button(action: edit) { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Modifica il progetto")
            }
            /* dove lavora: siti, cartella, profilo */
            VStack(alignment: .leading, spacing: 4) {
                if !project.sites.isEmpty {
                    fact("globe", project.sites.prefix(2).joined(separator: ", ") + (project.sites.count > 2 ? " +\(project.sites.count - 2)" : ""))
                }
                if let f = project.folder { fact("folder", (f as NSString).lastPathComponent) }
                if let p = project.profile, !p.isEmpty { fact("person.crop.circle", store.profile(p)?.name ?? p) }
            }
            Divider()
            if mine.isEmpty {
                Text("Nessuna chat aperta").font(.callout).foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(mine.prefix(4)) { c in
                        Button { store.nav = .chat(c.id) } label: {
                            HStack(spacing: 8) {
                                ChatAvatar(chat: c, size: 18)
                                Text(c.title).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(c.isEmpty ? "nuova" : agoText(c.updated)).font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 3).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if mine.count > 4 {
                        Text("e altre \(mine.count - 4)").font(.caption).foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button { store.nav = .project(project.id) } label: {
                    Label("Diario · \(Diary.shared.of(project.id).count)", systemImage: "book.closed").frame(maxWidth: .infinity)
                }
                .help("Le chat chiuse del progetto, con il riassunto di cosa è stato fatto")
                Button { _ = Chats.shared.new(project: project) } label: {
                    Label("Nuova chat", systemImage: "square.and.pencil").frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(hover ? BeamTheme.accent.opacity(0.4) : BeamTheme.line))
        .onHover { hover = $0 }
        .contextMenu {
            Button("Nuova chat") { _ = Chats.shared.new(project: project) }
            Button("Modifica il progetto…", action: edit)
            if let f = project.folder { Button("Mostra la cartella nel Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: f)) } }
        }
    }

    func fact(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).frame(width: 14).foregroundStyle(.tertiary)
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .font(.callout).foregroundStyle(.secondary)
    }
}

/* le chat aperte, nell'ordine di ⌘1…9: un clic e ci sei */
struct OpenChatsPanel: View {
    @ObservedObject var chats = Chats.shared
    var body: some View {
        if !chats.list.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "Chat aperte", count: chats.list.count) { EmptyView() }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                    ForEach(Array(chats.list.enumerated()), id: \.element.id) { i, c in OpenChatCard(chat: c, index: i) }
                }
            }
        }
    }
}

struct OpenChatCard: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    let index: Int
    @State private var hover = false
    @State private var renaming = false
    @State private var renameText = ""

    var body: some View {
        HStack(spacing: 11) {
            ChatAvatar(chat: chat, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(chat.title).lineLimit(1).fontWeight(chat.unread ? .semibold : .regular)
                Group {
                    if chat.waitingApproval {
                        Text("aspetta te").foregroundStyle(BeamTheme.wait)
                    } else if chat.running {
                        Text(chat.status.isEmpty ? "lavora" : chat.status)
                    } else {
                        Text([chat.projectId.flatMap { Projects.shared.get($0)?.name } ?? chat.target?.name,
                              chat.isEmpty ? "nuova" : agoText(chat.updated)].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if hover && !chat.running {
                Button { Chats.shared.close(chat) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Chiudi la chat (e la sua finestra di Chrome)")
            } else if chat.unread {
                Circle().fill(BeamTheme.accent).frame(width: 8, height: 8)
            } else if index < 9 {
                Text("⌘\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(BeamTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .stroke(chat.waitingApproval ? BeamTheme.wait.opacity(0.6) : hover ? BeamTheme.accent.opacity(0.4) : BeamTheme.line))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { store.nav = .chat(chat.id) }
        .contextMenu { ChatMenu(chat: chat, rename: { renameText = chat.title; renaming = true }) }
        .alert("Rinomina la chat", isPresented: $renaming) {
            TextField("Titolo", text: $renameText)
            Button("Rinomina") {
                let t = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { chat.title = t; Chats.shared.save() }
            }
            Button("Annulla", role: .cancel) {}
        }
    }
}
