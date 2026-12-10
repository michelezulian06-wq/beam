// Beam — i profili come schede: chi è, se è aperto, cosa può fare Claude lì.
//
// Una scheda per ogni profilo Chrome (foto dell'account Google, colore del
// profilo) e per ogni profilo gestito. Un clic apre il dettaglio: accesso di
// Claude (libero / chiede prima / bloccato), conferme prima di salvare, i
// siti che si aprono in quel profilo, gli altri nomi, le finestre aperte.
// Tutto finisce in ~/.beam/config.json, che l'hub rilegge al comando dopo.

import SwiftUI
import AppKit

// MARK: - Pezzi

func hexColor(_ hex: String?) -> Color {
    guard var h = hex?.trimmingCharacters(in: .whitespaces), !h.isEmpty else { return .gray }
    if h.hasPrefix("#") { h.removeFirst() }
    guard let v = UInt32(h, radix: 16) else { return .gray }
    return Color(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
}

enum Pictures {
    static var cache: [String: NSImage] = [:]
    static func image(_ path: String?) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        if let i = cache[path] { return i }
        guard let i = NSImage(contentsOfFile: path) else { return nil }
        cache[path] = i
        return i
    }
}

struct Avatar: View {
    let p: BeamProfile
    var size: CGFloat = 40
    var live = true
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let img = Pictures.image(p.picture) {
                    Image(nsImage: img).resizable().scaledToFill()
                } else if p.isManaged {
                    ZStack {
                        Circle().fill(Color.blue.opacity(0.18))
                        Image(systemName: "cpu").font(.system(size: size * 0.42)).foregroundStyle(.blue)
                    }
                } else {
                    ZStack {
                        Circle().fill(hexColor(p.color))
                        Text(String(p.name.prefix(1)).uppercased())
                            .font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white)
                    }
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().stroke(hexColor(p.color).opacity(0.8), lineWidth: p.picture != nil ? 2 : 0))
            if live {
                Circle().fill(liveColor)
                    .frame(width: size * 0.28, height: size * 0.28)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
            }
        }
    }
    var liveColor: Color {
        if p.isManaged { return stateColor(p.state) }
        return p.open == true ? .green : .gray.opacity(0.6)
    }
}

/* the picture an action left in the timeline; a click shows it bigger */
struct ThumbView: View {
    @EnvironmentObject var store: Store
    let n: Int
    var width: CGFloat = 128
    @State private var img: NSImage?
    @State private var big = false
    var body: some View {
        Group {
            if let img {
                Image(nsImage: img).resizable().scaledToFit()
                    .onTapGesture { big = true }
                    .popover(isPresented: $big) {
                        Image(nsImage: img).resizable().scaledToFit().frame(width: 620).padding(6)
                    }
                    .help("Clic per ingrandire")
            } else {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary).overlay(ProgressView().controlSize(.mini))
            }
        }
        .frame(width: width, height: width * 0.62)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.separator))
        .task(id: n) { img = await store.thumb(n) }
    }
}

struct IdBox: Identifiable { let id: String }

// MARK: - Elenco

struct ProfilesView: View {
    @EnvironmentObject var store: Store
    @State private var openId: IdBox?
    @State private var newName = ""
    @State private var newNote = ""
    private let cols = [GridItem(.adaptive(minimum: 250), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                GroupBox { DirectStatusRow().padding(.horizontal, 4) }

                VStack(alignment: .leading, spacing: 10) {
                    header("I tuoi profili Chrome", "Clic su una scheda per decidere cosa può fare Claude lì e quali siti ci si aprono.")
                    if store.chromeCards.isEmpty {
                        Text("Nessun profilo Chrome trovato.").foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                        ForEach(store.chromeCards) { p in
                            ProfileCard(p: p).onTapGesture { openId = IdBox(id: p.id) }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    header("Gestiti da Beam", "Chrome separati, senza finestra: login propri, clic e tasti veri. Fai il login una volta, poi Claude li usa da solo.")
                    LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
                        ForEach(store.managedProfiles) { p in
                            ProfileCard(p: p).onTapGesture { openId = IdBox(id: p.id) }
                        }
                        newManagedCard
                    }
                }

                if !store.connectedProfiles.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        header("Con l'estensione", "Con il collegamento diretto attivo non serve più.")
                        ForEach(store.connectedProfiles) { p in
                            HStack {
                                Dot(color: .green)
                                Text(p.name).fontWeight(.medium)
                                Text("Beam v\(p.version ?? "?")").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .sheet(item: $openId) { box in ProfileDetail(id: box.id).environmentObject(store) }
    }

    func header(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(t).font(.title3.weight(.semibold))
            Text(sub).font(.callout).foregroundStyle(.secondary)
        }
    }

    var newManagedCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Nuovo profilo gestito", systemImage: "plus.circle").font(.headline)
            TextField("nome (es. seo)", text: $newName)
            TextField("a cosa serve (facoltativo)", text: $newNote)
            HStack {
                Spacer()
                Button("Crea") {
                    store.managed("new", newName.trimmingCharacters(in: .whitespaces), note: newNote)
                    newName = ""; newNote = ""
                }
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4])).foregroundStyle(.tertiary))
    }
}

// MARK: - Scheda

struct ProfileCard: View {
    @EnvironmentObject var store: Store
    let p: BeamProfile
    @State private var hover = false

    var body: some View {
        let sessions = store.sessions.filter { $0.profile == p.name }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Avatar(p: p, size: 42)
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.name).font(.headline).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            FlowPills(pills: pills)
            if let n = sessions.compactMap({ store.lastThumb(session: $0.session, profile: p.name) }).first {
                ThumbView(n: n, width: 120)
            }
            HStack(spacing: 8) {
                if !p.isManaged {
                    Button("Apri") { store.openChrome(p.chrome ?? p.name) }
                }
                Button("Nuova chat qui") { Chats.shared.new(profile: p.beamName) }
                    .disabled(p.access == "block")
                Spacer()
                if !sessions.isEmpty {
                    Label("\(sessions.count)", systemImage: "macwindow").font(.caption).foregroundStyle(.secondary)
                        .help("Finestre aperte da Claude in questo profilo")
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(hover ? Color.primary.opacity(0.07) : Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.isDefault == true ? hexColor(p.color).opacity(0.9) : Color.primary.opacity(0.08),
                                                            lineWidth: p.isDefault == true ? 2 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onHover { hover = $0 }
        .opacity(p.access == "block" ? 0.6 : 1)
    }

    var subtitle: String {
        if p.isManaged { return stateText(p.state) + (p.note?.isEmpty == false ? " · " + p.note! : "") }
        var parts: [String] = []
        if let u = p.user, !u.isEmpty { parts.append(u) }
        parts.append(p.open == true ? "aperto" : "chiuso")
        return parts.joined(separator: " · ")
    }

    var pills: [(String, Color)] {
        var out: [(String, Color)] = []
        if p.isDefault == true { out.append(("predefinito", .blue)) }
        switch store.access[p.policyKey ?? ""] {
        case "block": out.append(("bloccato", .red))
        case "ask": out.append(("chiede prima", .orange))
        default: break
        }
        if let g = store.profileGuard[p.policyKey ?? ""] { out.append((g ? "conferme sempre" : "conferme mai", g ? .orange : .secondary)) }
        let n = siteKeys(of: p, in: store).count
        if n > 0 { out.append((n == 1 ? "1 sito" : "\(n) siti", .purple)) }
        let al = aliases(of: p, in: store)
        if !al.isEmpty { out.append(("= " + al.joined(separator: ", "), .secondary)) }
        return out
    }
}

struct FlowPills: View {
    let pills: [(String, Color)]
    var body: some View {
        if pills.isEmpty {
            Text("libero · nessuna regola").font(.caption).foregroundStyle(.tertiary)
        } else {
            HStack(spacing: 5) {
                ForEach(Array(pills.enumerated()), id: \.offset) { _, x in Pill(text: x.0, color: x.1).lineLimit(1) }
            }
        }
    }
}

/* the sites config.json sends to this profile, however the rule names it */
@MainActor func siteKeys(of p: BeamProfile, in store: Store) -> [String] {
    store.sites.filter { _, v in
        let lv = v.lowercased()
        if v == p.beamName || lv == p.name.lowercased() { return true }
        guard let dir = p.chrome else { return false }
        if v == dir { return true }
        return store.profileMap.first { $0.key.lowercased() == lv }?.value == dir
    }.keys.sorted()
}

@MainActor func aliases(of p: BeamProfile, in store: Store) -> [String] {
    guard let dir = p.chrome else { return [] }
    return store.profileMap.filter { $0.value == dir && $0.key.lowercased() != p.name.lowercased() }.keys.sorted()
}

// MARK: - Dettaglio

struct ProfileDetail: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var newSite = ""
    @State private var about = ""
    @State private var aboutLoaded = false
    @State private var siteErr: String?
    @State private var newAlias = ""
    @State private var loginURL = ""
    @State private var deleting = false

    var body: some View {
        if let p = store.targets.first(where: { $0.id == id }) {
            content(p)
        } else {
            VStack(spacing: 12) {
                Text("Profilo non più disponibile.").foregroundStyle(.secondary)
                Button("Chiudi") { dismiss() }
            }.padding(30)
        }
    }

    func content(_ p: BeamProfile) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Avatar(p: p, size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).font(.title2.weight(.semibold))
                    Text(p.isManaged ? "Profilo gestito da Beam · " + stateText(p.state)
                         : [p.user, p.chrome.map { "cartella «\($0)»" }, p.open == true ? "aperto" : "chiuso"]
                            .compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Fine") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(18)
            Divider()
            Form {
                SwiftUI.Section {
                    HStack {
                        if !p.isManaged {
                            Button { store.openChrome(p.chrome ?? p.name) } label: { Label("Apri in Chrome", systemImage: "macwindow") }
                            if p.isDefault == true {
                                Label("Predefinito", systemImage: "checkmark.seal.fill").foregroundStyle(.blue)
                            } else {
                                Button { store.setDefault(p) } label: { Label("Rendi predefinito", systemImage: "star") }
                                    .help("Il profilo che Beam usa quando Claude non ne indica uno e nessun sito lo decide")
                            }
                        }
                        Button {
                            Chats.shared.new(profile: p.beamName)
                            dismiss()
                        } label: { Label("Chiedi a Claude qui", systemImage: "text.bubble") }
                            .disabled(store.access[p.policyKey ?? ""] == "block")
                        Spacer()
                    }
                    if p.isManaged { managedActions(p) }
                }

                SwiftUI.Section {
                    TextField("es. Account dell'agenzia: WordPress dei clienti, Search Console, Google Ads", text: $about, axis: .vertical)
                        .lineLimit(2...5)
                        .onAppear { if !aboutLoaded { about = store.note(of: p); aboutLoaded = true } }
                        .onChange(of: about) { _, v in store.setNote(p, v) }
                } header: { Text("Quando usarlo") } footer: {
                    Text("Claude legge questa descrizione per scegliere il profilo giusto quando non glielo dici (anche dal Terminale, in «beam profiles»).")
                        .font(.caption).foregroundStyle(.secondary)
                }

                SwiftUI.Section {
                    Picker("Claude in questo profilo", selection: Binding(
                        get: { store.access[p.policyKey ?? ""] ?? "allow" },
                        set: { store.setAccess(p, $0) })) {
                        Text("Libero").tag("allow")
                        Text("Chiede prima").tag("ask")
                        Text("Bloccato").tag("block")
                    }
                    .pickerStyle(.segmented)
                    Picker("Conferma prima di salvare, pubblicare, eliminare", selection: Binding(
                        get: { store.profileGuard[p.policyKey ?? ""].map { $0 ? "on" : "off" } ?? "inherit" },
                        set: { store.setProfileGuard(p, $0 == "inherit" ? nil : $0 == "on") })) {
                        Text("Come nelle Impostazioni (\(store.guardOn ? "acceso" : "spento"))").tag("inherit")
                        Text("Sempre").tag("on")
                        Text("Mai").tag("off")
                    }
                } header: { Text("Permessi") } footer: {
                    Text(accessHelp(store.access[p.policyKey ?? ""] ?? "allow"))
                        .font(.caption).foregroundStyle(.secondary)
                }

                SwiftUI.Section {
                    let keys = siteKeys(of: p, in: store)
                    if keys.isEmpty { Text("Nessun sito: si apre qui solo quando Claude lo chiede.").foregroundStyle(.secondary) }
                    ForEach(keys, id: \.self) { h in
                        HStack {
                            Image(systemName: "globe").foregroundStyle(.secondary)
                            Text(h)
                            Spacer()
                            Button(role: .destructive) { store.removeSite(h) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("es. search.google.com oppure *.miosito.it", text: $newSite)
                            .onSubmit { addSite(p) }
                        Button("Aggiungi") { addSite(p) }.disabled(newSite.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let siteErr { Text(siteErr).font(.caption).foregroundStyle(.red) }
                } header: { Text("Siti che si aprono qui") } footer: {
                    Text("Quando Claude apre uno di questi siti senza indicare il profilo, Beam usa questo. «*.dominio» vale anche per i sottodomini.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if !p.isManaged {
                    SwiftUI.Section {
                        ForEach(aliases(of: p, in: store), id: \.self) { a in
                            HStack {
                                Text(a).fontWeight(.medium)
                                Spacer()
                                Button(role: .destructive) { store.removeAlias(a) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                            }
                        }
                        HStack {
                            TextField("es. produzione", text: $newAlias).onSubmit { store.addAlias(newAlias, to: p); newAlias = "" }
                            Button("Aggiungi") { store.addAlias(newAlias, to: p); newAlias = "" }
                                .disabled(newAlias.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    } header: { Text("Altri nomi") } footer: {
                        Text("Claude può chiamare questo profilo anche così (--profile <nome>), oltre a «\(p.name)».")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                SwiftUI.Section("Finestre aperte da Claude") {
                    let ss = store.sessions.filter { $0.profile == p.name }
                    if ss.isEmpty { Text("Nessuna.").foregroundStyle(.secondary) }
                    ForEach(ss) { s in SessionLine(s: s) }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 600, height: 680)
        .confirmationDialog("Eliminare il profilo «\(p.name)»?", isPresented: $deleting) {
            Button("Elimina, login compresi", role: .destructive) { store.managed("rm", p.name, force: true); dismiss() }
        } message: { Text("Cookie e accessi di questo profilo vengono cancellati.") }
    }

    @ViewBuilder func managedActions(_ p: BeamProfile) -> some View {
        HStack {
            if p.state == "login" {
                Text("Finestra di login aperta: accedi, poi").foregroundStyle(.secondary)
                Button("Fatto") { store.managed("stop", p.name) }.buttonStyle(.borderedProminent)
            } else {
                TextField("Pagina per il login (facoltativa)", text: $loginURL)
                Button("Login…") { store.managed("login", p.name, url: loginURL); loginURL = "" }
            }
        }
        HStack {
            if p.state != "off" && p.state != "login" { Button("Ferma") { store.managed("stop", p.name) } }
            Button(p.visible == true ? "Usa senza finestra" : "Mostra la finestra") {
                store.managed(p.visible == true ? "hide" : "show", p.name)
            }
            Spacer()
            if store.busy.contains("managed:" + p.name) { ProgressView().controlSize(.small) }
            Button("Elimina…", role: .destructive) { deleting = true }
        }
    }

    func addSite(_ p: BeamProfile) {
        siteErr = store.addSite(newSite, to: p)
        if siteErr == nil { newSite = "" }
    }

    func accessHelp(_ mode: String) -> String {
        switch mode {
        case "block": return "Claude non può usare questo profilo: ogni comando viene rifiutato e Claude ti chiede quale usare."
        case "ask": return "La prima volta che una chat di Claude lo usa, Beam ti chiede il permesso (qui o dalla notifica). Vale finché quella finestra resta aperta."
        default: return "Claude lo usa quando serve, senza chiedere."
        }
    }
}

struct SessionLine: View {
    @EnvironmentObject var store: Store
    let s: SessionRow
    var body: some View {
        HStack(spacing: 10) {
            if let n = store.lastThumb(session: s.session, profile: s.profile) {
                ThumbView(n: n, width: 110)
            } else {
                Image(systemName: s.managed == true ? "cpu" : "globe").font(.title2).foregroundStyle(.secondary).frame(width: 110, height: 68)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(s.title?.isEmpty == false ? s.title! : "(senza titolo)").fontWeight(.medium).lineLimit(1)
                    if s.incognito == true { Pill(text: "incognito", color: .purple) }
                }
                Text(s.url ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text("sessione \(s.session) · \(s.profile ?? "")").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Button("Mostra") { store.focusSession(s) }
            Button("Chiudi") { store.endSession(s) }
        }
        .padding(.vertical, 3)
    }
}
