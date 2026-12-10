// Beam — la Panoramica e le righe delle chat nella barra laterale.
//
// La Panoramica risponde a tre domande, in quest'ordine: Claude sta facendo
// qualcosa o aspetta me? Cosa c'è aperto (chat, finestre di Chrome)? Con
// quali regole (conferme, ⌥clic, modo di lavorare, profili)?

import SwiftUI
import AppKit

// MARK: - Panoramica

struct OverviewView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared

    var body: some View {
        GeometryReader { g in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HubWarning()
                    StatusHero()
                    if g.size.width > 940 {
                        HStack(alignment: .top, spacing: 22) {
                            mainColumn.frame(maxWidth: .infinity)
                            sideColumn.frame(width: 310)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 22) { mainColumn; sideColumn }
                    }
                }
                .padding(.horizontal, 32).padding(.vertical, 28)
                .frame(maxWidth: 1240, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Panoramica")
        .navigationSubtitle("")
    }

    var mainColumn: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !store.approvals.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    PanelHeader("Tocca a te", count: store.approvals.count)
                    ForEach(store.approvals) { ApprovalCard(a: $0) }
                }
            }
            ChatsPanel()
            WindowsPanel()
        }
    }

    var sideColumn: some View {
        VStack(alignment: .leading, spacing: 22) {
            ChromePanel()
            RulesPanel()
            if !store.picks.isEmpty { PicksPanel() }
            ActivityPanel()
        }
    }
}

/* hub spento o di un'altra versione: prima di tutto il resto */
struct HubWarning: View {
    @EnvironmentObject var store: Store
    var body: some View {
        if store.hubDown {
            warn("bolt.slash.fill", .red, "L'hub non risponde: Claude non può usare il browser.", "Avvia hub") { Task { await store.startOrReplaceHub() } }
        } else if let old = store.oldHub {
            warn("arrow.triangle.2.circlepath", .orange, "È acceso l'hub v\(old) del plugin; l'app vuole la v\(Paths.bundledVersion ?? "?").", "Usa la v\(Paths.bundledVersion ?? "?")") { Task { await store.restartHub() } }
        } else if store.versionMismatch, let s = store.state {
            warn("arrow.triangle.2.circlepath", .orange, "È acceso l'hub v\(s.version), l'app porta la v\(Paths.bundledVersion ?? "?").", "Riavvia") { Task { await store.restartHub() } }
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

/* lo stato in una frase, con i fatti che contano sotto */
struct StatusHero: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared

    var body: some View {
        let s = summary
        HStack(alignment: .center, spacing: 18) {
            BeamDot(size: 14, color: s.color, live: s.live)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 7) {
                Group {
                    if s.live && s.color == BeamTheme.accent {
                        Text(s.title).beamSweep()
                    } else {
                        Text(s.title)
                    }
                }
                .font(.system(size: 28, weight: .semibold))
                facts
            }
            Spacer(minLength: 16)
            if store.paused {
                Button { store.setPause(false) } label: { Label("Riprendi", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent).tint(BeamTheme.fine).controlSize(.large)
            } else {
                Button { Chats.shared.new() } label: { Label("Nuova chat", systemImage: "square.and.pencil") }
                    .buttonStyle(.borderedProminent).tint(BeamTheme.deep).controlSize(.large)
                    .keyboardShortcut("n")
            }
        }
    }

    var summary: (title: String, color: Color, live: Bool) {
        if store.hubDown { return ("Beam è spento", BeamTheme.stop, false) }
        if store.paused { return ("Beam è in pausa", BeamTheme.stop, false) }
        if !store.approvals.isEmpty { return (store.approvals.count == 1 ? "Claude aspetta te" : "Claude aspetta te, \(store.approvals.count) volte", BeamTheme.wait, true) }
        let n = chats.running.count
        if n > 1 { return ("Claude lavora in \(n) chat", BeamTheme.accent, true) }
        if n == 1 || store.running != nil { return ("Claude sta lavorando", BeamTheme.accent, true) }
        return ("Tutto tranquillo", BeamTheme.fine, false)
    }

    var facts: some View {
        let d = store.direct
        let chrome: (String, String, Color) = {
            guard let d, d.enabled != false else { return ("Chrome diretto spento", "bolt.slash", .secondary) }
            if d.connected { return ("Chrome collegato", "bolt.horizontal.fill", BeamTheme.fine) }
            if d.waiting { return ("Chrome chiede «Consenti»", "hand.tap.fill", BeamTheme.wait) }
            return d.available ? ("Chrome pronto", "bolt.horizontal", .secondary) : ("Chrome da attivare", "exclamationmark.triangle", BeamTheme.wait)
        }()
        return HStack(spacing: 16) {
            fact(chrome.0, chrome.1, chrome.2)
            fact(store.sessions.count == 1 ? "1 finestra aperta" : "\(store.sessions.count) finestre aperte", "macwindow", .secondary)
            fact(store.guardOn ? "Conferme accese" : "Conferme spente", store.guardOn ? "hand.raised.fill" : "hand.raised.slash", store.guardOn ? BeamTheme.wait : .secondary)
            fact("Stop \(HotKey.label)", "stop.circle", .secondary)
        }
        .font(.callout)
    }

    func fact(_ text: String, _ icon: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }
}

// MARK: chat

struct ChatsPanel: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    var body: some View {
        let shown = chats.list.filter { !$0.isEmpty || $0.running }
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Chat", count: shown.count) {
                Button { chats.new() } label: { Label("Nuova", systemImage: "plus") }
                    .buttonStyle(.borderless)
            }
            VStack(spacing: 2) {
                if shown.isEmpty {
                    Text("Nessuna chat ancora. Scrivi a Claude cosa fare nel browser: ogni chat ha la sua finestra di Chrome e la trovi nella barra a sinistra.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(6)
                }
                ForEach(shown.sorted { ($0.running ? 1 : 0, $0.updated) > ($1.running ? 1 : 0, $1.updated) }.prefix(8)) { ChatSummaryRow(chat: $0) }
            }
            .beamPanel(padding: 6)
        }
    }
}

struct ChatSummaryRow: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    @State private var hover = false
    var body: some View {
        HStack(spacing: 12) {
            ChatAvatar(chat: chat, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(chat.title).fontWeight(.medium).lineLimit(1)
                if chat.waitingApproval {
                    Text("Aspetta la tua conferma").font(.callout).foregroundStyle(BeamTheme.wait)
                } else if chat.running {
                    WorkingLine(text: chat.status.isEmpty ? "Pensa" : chat.status, compact: true).font(.callout)
                } else {
                    Text(firstLine(chat.lastAnswer) ?? "—").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 10)
            if chat.unread { Circle().fill(BeamTheme.accent).frame(width: 7, height: 7) }
            Text(agoText(chat.updated)).font(.caption).foregroundStyle(.tertiary).monospacedDigit()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hover ? Color.primary.opacity(0.05) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { store.nav = .chat(chat.id) }
        .help("Apri la chat")
    }
    func firstLine(_ s: String?) -> String? {
        s?.split(separator: "\n").first.map { String($0).replacingOccurrences(of: "**", with: "") }
    }
}

/* il profilo della chat, con il suo stato addosso */
struct ChatAvatar: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    var size: CGFloat = 24
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let p = chat.target {
                Avatar(p: p, size: size, live: false)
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
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader("Finestre aperte", count: store.sessions.count)
            if store.sessions.isEmpty {
                Text("Nessuna finestra aperta da Claude. Quando una chat lavora nel browser, la sua finestra compare qui con l'ultima immagine della pagina.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .beamPanel()
            } else {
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

// MARK: colonna laterale

struct ChromePanel: View {
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Profili") {
                Button("Gestisci") { store.nav = .profiles }.buttonStyle(.borderless)
            }
            VStack(alignment: .leading, spacing: 12) {
                DirectStatusRow()
                if !store.targets.isEmpty { Divider() }
                ForEach(store.targets.prefix(8)) { p in
                    HStack(spacing: 10) {
                        Avatar(p: p, size: 24)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 5) {
                                Text(p.name).lineLimit(1)
                                if p.beamName == store.defaultTarget?.beamName {
                                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow).help("Predefinito")
                                }
                            }
                            Text(line(p)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        switch store.access[p.policyKey ?? ""] {
                        case "block": Pill(text: "bloccato", color: BeamTheme.stop)
                        case "ask": Pill(text: "chiede", color: BeamTheme.wait)
                        default: EmptyView()
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { Chats.shared.new(profile: p.beamName) }
                    .help("Doppio clic: nuova chat in questo profilo")
                }
            }
            .beamPanel()
        }
    }
    func line(_ p: BeamProfile) -> String {
        if p.isManaged { return "gestito · " + stateText(p.state) }
        let n = store.sessions.filter { $0.profile == p.beamName || $0.profile == p.name }.count
        let base = p.open == true ? "aperto" : "chiuso"
        return n > 0 ? base + " · \(n) finestr\(n == 1 ? "a" : "e")" : (p.user?.isEmpty == false ? p.user! : base)
    }
}

struct RulesPanel: View {
    @EnvironmentObject var store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader("Regole")
            VStack(alignment: .leading, spacing: 14) {
                rule("Chiedi prima di salvare", "Salva, Pubblica, Elimina aspettano il tuo sì", $store.guardOn)
                rule("⌥clic per indicare", "In Chrome, per dire «questo» a Claude", $store.pickerOn)
                rule("Immagini delle pagine", "Dopo ogni azione, per Finestre e Cronologia", $store.thumbsOn)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Modifiche ai siti")
                    Picker("", selection: Binding(get: { store.workMode }, set: { store.workMode = $0; store.saveConfig() })) {
                        Text("Auto").tag("auto")
                        Text("Visivo").tag("visual")
                        Text("Dietro le quinte").tag("background")
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text(modeHint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .beamPanel()
        }
    }
    var modeHint: String {
        switch store.workMode {
        case "visual": return "Claude lavora nella pagina o nell'editor: vedi ogni passo."
        case "background": return "Claude usa l'API del sito con il tuo login, senza aprire l'editor, poi ricarica la scheda."
        default: return "Su WordPress l'API, più veloce; altrove nella pagina."
        }
    }
    func rule(_ title: String, _ hint: String, _ on: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle(title, isOn: Binding(get: { on.wrappedValue }, set: { on.wrappedValue = $0; store.saveConfig() }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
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

struct ActivityPanel: View {
    @EnvironmentObject var store: Store
    var body: some View {
        let today = (store.state?.events ?? []).filter { Calendar.current.isDateInToday($0.date) }
        let errors = today.filter { $0.status == "error" }
        let downloads = (store.state?.events ?? []).filter { $0.op == "download" && $0.file != nil }.suffix(4).reversed()
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Oggi") {
                Button("Cronologia") { store.nav = .activity }.buttonStyle(.borderless)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 18) {
                    count(today.count, today.count == 1 ? "azione" : "azioni", .primary)
                    count(errors.count, errors.count == 1 ? "errore" : "errori", errors.isEmpty ? .secondary : BeamTheme.stop)
                    count(downloads.count, downloads.count == 1 ? "download" : "download", .secondary)
                }
                if let e = errors.last, let msg = e.error {
                    Text("Ultimo errore: \(msg)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if !downloads.isEmpty {
                    Divider()
                    ForEach(Array(downloads)) { d in
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc").foregroundStyle(BeamTheme.accent)
                            Text(URL(fileURLWithPath: d.file ?? "").lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button { store.revealFile(d.file ?? "") } label: { Image(systemName: "magnifyingglass") }
                                .buttonStyle(.borderless).help("Mostra nel Finder")
                        }
                        .font(.callout)
                    }
                }
            }
            .beamPanel()
        }
    }
    func count(_ n: Int, _ label: String, _ c: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(n)").font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(c)
            Text(label).font(.callout).foregroundStyle(.secondary)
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
                        Text([chat.target?.name, chat.isEmpty ? nil : agoText(chat.updated)].compactMap { $0 }.joined(separator: " · "))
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
