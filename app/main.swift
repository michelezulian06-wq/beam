// Beam — app per Mac: il pannello di comando di Beam.
//
// Avvia e tiene acceso l'hub (la copia di Beam dentro l'app), mostra i profili
// Chrome collegati, quelli gestiti (Chrome guidato da Beam, senza estensione),
// le sessioni aperte dagli agenti, il registro dei comandi, e fa da cancello:
// con "Chiedi prima di salvare" acceso, un clic su Salva/Pubblica/Elimina
// aspetta che tu lo approvi qui (o dalla notifica).
// Le credenziali per `beam login` vanno nel Portachiavi di macOS: la password
// passa dal Portachiavi alla pagina e non arriva mai all'agente.

import SwiftUI
import AppKit
import ServiceManagement
import UserNotifications
import Carbon

// MARK: - Modelli

struct BeamProfile: Decodable, Identifiable, Hashable {
    var profile: String?
    var id: String
    var label: String?
    var `default`: Bool?
    var version: String?
    var sessions: [String]?
    var managed: Bool?
    var state: String?
    var visible: Bool?
    var note: String?
    var chrome: String?
    var connected: Bool?
    var direct: Bool?
    var open: Bool?
    var user: String?
    var picture: String?
    var color: String?
    var aliases: [String]?
    var sites: [String]?
    var isDefault: Bool?
    var access: String?         // nil = allow, "ask", "block"
    var `guard`: Bool?          // save approvals for this profile, nil = the global switch

    var name: String { (profile?.isEmpty == false ? profile! : label) ?? id }
    /* the key config.json uses for this profile's permissions */
    var policyKey: String? { isManaged ? "managed:" + name : chrome }
    /* what to pass as --profile: a managed name, or the Chrome directory (always unique) */
    var beamName: String { isManaged ? name : (chrome ?? name) }
    var isManaged: Bool { managed == true }
    var isDirect: Bool { direct == true }
    var isConnected: Bool { !isManaged && !isDirect && connected != false }
}

struct Approval: Decodable, Identifiable, Hashable {
    var id: Int
    var t: Double
    var session: String
    var profile: String?
    var op: String
    var label: String
    var what: String?
    var kind: String?          // "handoff": Beam waits for the person; "access": a profile that asks first
    var url: String?
    var isHandoff: Bool { kind == "handoff" }
    var isAccess: Bool { kind == "access" }
    var isTool: Bool { kind == "tool" }
}

struct HubEvent: Decodable, Identifiable, Hashable {
    var n: Int
    var t: Double
    var session: String
    var profile: String?
    var op: String
    var what: String?
    var status: String
    var ms: Int?
    var error: String?
    var url: String?
    var title: String?
    var note: String?
    var thumb: Bool?
    var file: String?
    var id: Int { n }
    var date: Date { Date(timeIntervalSince1970: t / 1000) }

    /* una riga strana nel registro dell'hub non deve spegnere il pannello */
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        n = try c.decode(Int.self, forKey: .n)
        t = (try? c.decode(Double.self, forKey: .t)) ?? 0
        session = (try? c.decode(String.self, forKey: .session)) ?? "?"
        profile = try? c.decodeIfPresent(String.self, forKey: .profile)
        op = (try? c.decode(String.self, forKey: .op)) ?? "?"
        what = try? c.decodeIfPresent(String.self, forKey: .what)
        status = (try? c.decode(String.self, forKey: .status)) ?? "ok"
        ms = try? c.decodeIfPresent(Int.self, forKey: .ms)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        url = try? c.decodeIfPresent(String.self, forKey: .url)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        thumb = try? c.decodeIfPresent(Bool.self, forKey: .thumb)
        file = try? c.decodeIfPresent(String.self, forKey: .file)
    }
    enum CodingKeys: String, CodingKey { case n, t, session, profile, op, what, status, ms, error, url, title, note, thumb, file }
}

struct DirectState: Decodable, Equatable {
    var available: Bool
    var connected: Bool
    var waiting: Bool
    var profiles: [String]
    var error: String?
    var enabled: Bool?
}

struct Pick: Decodable, Identifiable, Hashable {
    var n: Int
    var what: String
    var url: String
    var title: String?
    var text: String?
    var ago: Int?
    var id: Int { n }
    var host: String { URL(string: url)?.host ?? url }
}

struct HubState: Decodable, Equatable {
    var version: String
    var build: String?
    var pid: Int
    var port: Int
    var connected: Bool
    var profiles: [BeamProfile]
    var approvals: [Approval]
    var events: [HubEvent]
    var direct: DirectState?
    var paused: Double?
    var picks: [Pick]?
}

struct SessionRow: Decodable, Identifiable, Hashable {
    var session: String
    var profile: String?
    var managed: Bool?
    var tab: Int?
    var title: String?
    var url: String?
    var incognito: Bool?
    var id: String { (profile ?? "") + "|" + session }
}

struct ChromeProfile: Decodable, Identifiable, Hashable {
    var dir: String
    var name: String
    var user: String?
    var id: String { dir }
}

struct Credential: Codable, Identifiable, Hashable {
    var host: String
    var account: String
    var id: String { host + "|" + account }
}

// MARK: - Percorsi

enum Paths {
    /// modalità di prova (immagini, misura): non si salva niente di vero
    static var dryRun: Bool {
        let e = ProcessInfo.processInfo.environment
        return e["BEAM_SHOT"] != nil || e["BEAM_SELFTEST"] != nil
    }
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var beamHome: URL {
        if let h = ProcessInfo.processInfo.environment["BEAM_HOME"] { return URL(fileURLWithPath: h) }
        return home.appendingPathComponent(".beam")
    }
    static var token: URL { beamHome.appendingPathComponent("token") }
    static var config: URL { beamHome.appendingPathComponent("config.json") }
    static var credentials: URL { beamHome.appendingPathComponent("credentials.json") }
    /// la copia di Beam che l'app porta con sé (build.sh la mette in Resources/beam)
    static var bundled: URL? { Bundle.main.resourceURL?.appendingPathComponent("beam") }
    static var server: URL? {
        guard let b = bundled else { return nil }
        let s = b.appendingPathComponent("server/server.js")
        return FileManager.default.fileExists(atPath: s.path) ? s : nil
    }
    static var bundledVersion: String? {
        guard let b = bundled,
              let d = try? Data(contentsOf: b.appendingPathComponent("package.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return j["version"] as? String
    }

    /// node: quello scelto nelle impostazioni, poi nvm (il più recente), poi Homebrew
    static func node(configured: String?) -> String? {
        let fm = FileManager.default
        if let c = configured, !c.isEmpty, fm.isExecutableFile(atPath: c) { return c }
        var cands: [String] = []
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        if let dirs = try? fm.contentsOfDirectory(atPath: nvm.path) {
            let sorted = dirs.sorted { a, b in
                let pa = a.dropFirst().split(separator: ".").compactMap { Int($0) }
                let pb = b.dropFirst().split(separator: ".").compactMap { Int($0) }
                return pa.lexicographicallyPrecedes(pb) == false && pa != pb
            }
            cands += sorted.map { nvm.appendingPathComponent("\($0)/bin/node").path }
        }
        cands += ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        if let hit = cands.first(where: { fm.isExecutableFile(atPath: $0) }) { return hit }
        let out = Shell.run("/bin/zsh", ["-lc", "command -v node"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }
}

extension Paths {
    /* aperta dal Finder o da `open`, l'app ha il PATH minimo di macOS: `claude` sta
       spesso in ~/.local/bin, che solo le shell interattive aggiungono. Lo si aggiunge
       qui una volta, e ogni processo figlio (chat, titoli, diario, connettori) lo trova */
    static func addClaudeToPath() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
            .filter { FileManager.default.isExecutableFile(atPath: $0 + "/claude") }
        if dirs.isEmpty {
            let r = Shell.run("/bin/zsh", ["-ic", "command -v claude"])
            if let line = r.out.split(separator: "\n").last.map(String.init), line.hasPrefix("/") {
                dirs = [(line as NSString).deletingLastPathComponent]
            }
        }
        let cur = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let add = dirs.filter { !cur.contains($0) }
        guard !add.isEmpty else { return }
        setenv("PATH", (add + cur).joined(separator: ":"), 1)
    }
}

enum Shell {
    @discardableResult
    static func run(_ exe: String, _ args: [String]) -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let o = Pipe(), e = Pipe()
        p.standardOutput = o
        p.standardError = e
        do { try p.run() } catch { return (-1, "", error.localizedDescription) }
        let od = o.fileHandleForReading.readDataToEndOfFile()
        let ed = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: od, as: UTF8.self), String(decoding: ed, as: UTF8.self))
    }
}

// MARK: - Client dell'hub

struct HubError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class HubClient {
    var port: Int {
        if let p = ProcessInfo.processInfo.environment["BEAM_PORT"], let n = Int(p) { return n }
        return 8777
    }
    var base: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var token: String {
        (try? String(contentsOf: Paths.token, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func request(_ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 5) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.timeoutInterval = timeout
        r.setValue(token, forHTTPHeaderField: "x-beam-token")
        r.setValue("1", forHTTPHeaderField: "x-beam-app")
        if let body {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "content-type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    func state() async throws -> HubState {
        let (d, resp) = try await URLSession.shared.data(for: request("state"))
        if (resp as? HTTPURLResponse)?.statusCode == 401 { throw HubError(message: "token rifiutato") }
        return try JSONDecoder().decode(HubState.self, from: d)
    }

    func health() async -> [String: Any]? {
        guard let (d, _) = try? await URLSession.shared.data(for: request("health", timeout: 1.5)),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return j
    }

    /// un comando come quelli della CLI; risponde con `result` o lancia l'errore dell'hub
    func cmd(_ body: [String: Any], timeout: TimeInterval = 60) async throws -> Any? {
        let (d, _) = try await URLSession.shared.data(for: request("cmd", body: body, timeout: timeout))
        guard let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw HubError(message: "risposta non valida") }
        if j["ok"] as? Bool != true { throw HubError(message: j["error"] as? String ?? "errore") }
        return j["result"]
    }

    func decode<T: Decodable>(_ type: T.Type, _ any: Any?) -> T? {
        guard let any, let d = try? JSONSerialization.data(withJSONObject: any) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }

    func approve(_ id: Int, _ allow: Bool) async {
        _ = try? await URLSession.shared.data(for: request("approve", body: ["id": id, "allow": allow]))
    }

    func pause(_ on: Bool) async -> Bool {
        guard let (d, _) = try? await URLSession.shared.data(for: request("pause", body: ["on": on])),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return j["ok"] as? Bool == true
    }

    func thumb(_ n: Int) async -> NSImage? {
        guard let (d, r) = try? await URLSession.shared.data(for: request("thumb/\(n)")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return NSImage(data: d)
    }
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    static let shared = Store()
    let hub = HubClient()

    @Published var state: HubState?
    @Published var hubDown = false
    /// un hub acceso ma di una versione che non ha /state (es. la 1.8.0 del plugin)
    @Published var oldHub: String?
    @Published var lastError: String? { didSet { if let e = lastError, e != oldValue { AppLog.write("errore: \(e)") } } }
    @Published var sessions: [SessionRow] = []
    @Published var chromeProfiles: [ChromeProfile] = []
    @Published var credentials: [Credential] = []
    @Published var busy: Set<String> = []
    @Published var flash: String?

    // impostazioni (~/.beam/config.json, lette anche dall'hub)
    @Published var guardOn = false
    @Published var approvalTimeout = 180
    @Published var autoLaunch = true
    @Published var profileMap: [String: String] = [:]
    @Published var nodePath = ""
    @Published var directOn = true
    @Published var defaultProfile = ""
    @Published var sites: [String: String] = [:]
    @Published var access: [String: String] = [:]
    @Published var profileGuard: [String: Bool] = [:]
    /// quando usare un profilo, scritto dalla persona: Claude lo legge per scegliere
    @Published var profileNotes: [String: String] = [:]
    @Published var thumbsOn = true
    @Published var pickerOn = true
    @Published var workMode = "auto"     // auto | visual | background
    @Published var nav: Nav = .overview
    private let thumbCache = NSCache<NSNumber, NSImage>()

    private var notified = Set<Int>()
    private var pollingSessions = false
    private var started = false
    private var startingHub = false

    var approvals: [Approval] { state?.approvals ?? [] }
    var connectedProfiles: [BeamProfile] { (state?.profiles ?? []).filter { $0.isConnected } }
    var otherChrome: [BeamProfile] { (state?.profiles ?? []).filter { !$0.isManaged && !$0.isDirect && $0.connected == false } }
    var directProfiles: [BeamProfile] { (state?.profiles ?? []).filter { $0.isDirect } }
    var direct: DirectState? { state?.direct }
    var managedProfiles: [BeamProfile] { (state?.profiles ?? []).filter { $0.isManaged } }
    var paused: Bool { state?.paused != nil }
    var picks: [Pick] { state?.picks ?? [] }

    func clearPicks() {
        Task { await run("picks", ["op": "picked", "clear": true, "quiet": true]) }
    }
    var running: HubEvent? { state?.events.last(where: { $0.status == "running" || $0.status == "waiting" }) }
    /* the person's Chrome profiles as cards: direct rows, else the extension's */
    var chromeCards: [BeamProfile] {
        let d = directProfiles
        if !d.isEmpty { return d }
        return (state?.profiles ?? []).filter { !$0.isManaged && $0.chrome != nil }
    }
    /* every profile a request can go to */
    var targets: [BeamProfile] { chromeCards + managedProfiles }
    func profile(_ beamName: String) -> BeamProfile? { targets.first { $0.beamName == beamName } }
    /* the profile Beam uses when none is named */
    var defaultTarget: BeamProfile? {
        chromeCards.first { $0.isDefault == true } ?? chromeCards.first ?? managedProfiles.first
    }
    /* il codice dell'hub acceso non è quello dell'app: conta l'impronta del codice
       (build.json), il numero di versione solo se manca */
    var versionMismatch: Bool {
        guard let s = state else { return false }
        if let mine = Paths.bundledBuild, let theirs = s.build { return mine != theirs }
        guard let b = Paths.bundledVersion else { return false }
        return s.version != b
    }
    private var autoRestartTried: String?

    /* hub vecchio e nessuno lo sta usando: si sostituisce da solo. Chrome non
       richiede «Consenti», il collegamento lo tiene il relay */
    private func replaceStaleHub() {
        guard versionMismatch, let s = state, !startingHub, !Paths.dryRun else { return }
        let key = "\(s.pid)-\(Paths.bundledBuild ?? "")"
        guard autoRestartTried != key else { return }
        let busyHub = !s.approvals.isEmpty || s.events.contains { $0.status == "running" || $0.status == "waiting" }
        guard !busyHub, Chats.shared.running.isEmpty else { return }
        autoRestartTried = key
        AppLog.write("hub \(s.version) build \(s.build ?? "?") ≠ app build \(Paths.bundledBuild ?? "?"): lo sostituisco")
        Task { await restartHub() }
    }

    func start() {
        guard !started else { return }
        started = true
        Paths.addClaudeToPath()
        loadConfig()
        loadCredentials()
        Projects.shared.load()
        Chats.shared.load()
        Diary.shared.load()
        Chats.shared.startReaper()
        if let first = Chats.shared.list.first { nav = .chat(first.id) } else { Chats.shared.new() }
        Task { await ensureHub() }
        Task {
            var tick = 0
            while true {
                await poll()
                /* lenti (Chrome che chiede «Consenti»): mai davanti alle conferme */
                if tick % 4 == 0 && !pollingSessions {
                    pollingSessions = true
                    Task { await self.pollSessions(); self.pollingSessions = false }
                }
                if tick % 30 == 0 { Task { await self.pollChrome() } }
                if tick % 5 == 2 { Updater.shared.check(); self.replaceStaleHub() }
                tick += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func poll() async {
        do {
            let s = try await hub.state()
            /* un hub nuovo ricomincia a contare: avvisi e immagini di prima non valgono più */
            if let old = state, old.pid != s.pid { notified.removeAll(); thumbCache.removeAllObjects() }
            if state != s { state = s }
            if hubDown { hubDown = false }
            if oldHub != nil { oldHub = nil }
            notifyApprovals(s.approvals)
            let n = s.approvals.count + Chats.shared.list.filter { $0.unread }.count
            let badge = n > 0 ? "\(n)" : nil
            if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
        } catch {
            if let h = await hub.health() {
                hubDown = false
                let v = (h["version"] as? String) ?? "vecchio"
                if v == Paths.bundledVersion {
                    /* è l'hub giusto: è la risposta che non si legge */
                    lastError = "Risposta dell'hub non leggibile: \(error.localizedDescription)"
                } else {
                    // risponde, ma non è l'hub di questa app
                    state = nil
                    oldHub = v
                }
            } else {
                state = nil
                hubDown = true
                oldHub = nil
                if !startingHub { Task { await ensureHub() } }
            }
        }
    }

    func pollSessions() async {
        guard !hubDown, oldHub == nil else { sessions = []; return }
        if let r = try? await hub.cmd(["op": "sessions", "quiet": true], timeout: 8),
           let rows = hub.decode([SessionRow].self, r) {
            sessions = rows
        } else {
            sessions = []
        }
    }

    func pollChrome() async {
        guard !hubDown, oldHub == nil else { return }
        if let r = try? await hub.cmd(["op": "chrome", "quiet": true], timeout: 5),
           let rows = hub.decode([ChromeProfile].self, r) {
            chromeProfiles = rows
        }
    }

    // MARK: hub

    func ensureHub() async {
        if await hub.health() != nil { return }
        await startHub()
    }

    func startHub() async {
        guard !startingHub else { return }
        startingHub = true
        defer { startingHub = false }
        guard let server = Paths.server else { lastError = "Copia di Beam non trovata nell'app: ricompila con build.sh"; return }
        guard let node = Paths.node(configured: nodePath) else { lastError = "Node non trovato: indicalo nelle Impostazioni"; return }
        _ = server
        /* sotto launchd, da una copia in ~/.beam/runtime: resta acceso se chiudi Beam,
           riparte da solo se si blocca, e un aggiornamento dell'app non gli toglie i file */
        let node2 = node
        if let e = await Task.detached(operation: { HubService.start(node: node2) }).value { lastError = e; return }
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if await hub.health() != nil {
                lastError = nil
                await poll()
                if oldHub == nil { await pollSessions(); await pollChrome() }
                return
            }
        }
        lastError = "L'hub non è partito (node: \(node))"
    }

    /// il pulsante: avvia l'hub se è spento, lo sostituisce se è uno vecchio
    func startOrReplaceHub() async {
        if await hub.health() != nil { await restartHub() } else { await startHub() }
    }

    func restartHub() async {
        if let h = await hub.health(), let pid = h["pid"] as? Int {
            kill(pid_t(pid), SIGTERM)
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if await hub.health() == nil { break }
            }
        }
        await startHub()
        say("Hub riavviato")
    }

    // MARK: azioni

    func run(_ key: String, _ body: [String: Any], ok: String? = nil) async {
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            _ = try await hub.cmd(body)
            if let ok { say(ok) }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        await poll()
        await pollSessions()
    }

    /// apre (o riapre) la finestra principale; lo imposta una vista che ha openWindow
    var openMain: (() -> Void)?

    func approve(_ a: Approval, _ allow: Bool) {
        Task {
            await hub.approve(a.id, allow)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["approval-\(a.id)"])
            await poll()
        }
    }

    func approve(id: Int, _ allow: Bool) {
        Task { await hub.approve(id, allow); await poll() }
    }

    func openChrome(_ name: String) {
        Task { await run("chrome:" + name, ["op": "chrome", "name": name], ok: "Chrome aperto su \(name)") }
    }

    func managed(_ action: String, _ name: String, url: String? = nil, note: String? = nil, force: Bool = false) {
        var body: [String: Any] = ["op": "managed", "action": action, "name": name]
        if let url, !url.isEmpty { body["url"] = url }
        if let note, !note.isEmpty { body["note"] = note }
        if force { body["force"] = true }
        let msg: [String: String] = ["new": "Profilo \(name) creato", "login": "Finestra di login aperta: accedi, poi premi Fatto",
                                     "stop": "\(name) chiuso", "show": "\(name): con finestra", "hide": "\(name): senza finestra",
                                     "rm": "\(name) eliminato"]
        Task { await run("managed:" + name, body, ok: msg[action]) }
    }

    func directConnect() {
        Task { await run("direct", ["op": "direct", "action": "connect"], ok: "Collegato a Chrome") }
    }

    func openInspect() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("chrome://inspect/#remote-debugging", forType: .string)
        Shell.run("/usr/bin/open", ["-a", "/Applications/Google Chrome.app", "chrome://inspect/#remote-debugging"])
        say("Indirizzo copiato: se Chrome non lo apre, incollalo nella barra")
    }

    func endSession(_ s: SessionRow) {
        var body: [String: Any] = ["op": "end", "session": s.session]
        if let p = s.profile { body["profile"] = p }
        Task { await run("session:" + s.id, body, ok: "Sessione \(s.session) chiusa") }
    }

    func focusSession(_ s: SessionRow) {
        var body: [String: Any] = ["op": "focus", "session": s.session]
        if let p = s.profile { body["profile"] = p }
        Task { await run("session:" + s.id, body) }
    }

    // MARK: pausa

    func setPause(_ on: Bool) {
        if on { Chats.shared.stopAll() }
        Task {
            if await hub.pause(on) {
                say(on ? "Beam in pausa: Claude non può più toccare le pagine" : "Beam ripreso")
            } else {
                lastError = "L'hub non ha risposto alla pausa"
            }
            await poll()
        }
    }

    func togglePause() { setPause(!paused) }

    // MARK: miniature

    func thumb(_ n: Int) async -> NSImage? {
        if let i = thumbCache.object(forKey: NSNumber(value: n)) { return i }
        guard let i = await hub.thumb(n) else { return nil }
        thumbCache.setObject(i, forKey: NSNumber(value: n))
        return i
    }

    /* the newest picture of a session (in that profile, if given) */
    func lastThumb(session: String, profile: String? = nil) -> Int? {
        state?.events.last(where: { $0.thumb == true && $0.session == session && (profile == nil || $0.profile == profile) })?.n
    }

    // MARK: permessi per profilo (config.json: access, profileGuard, sites, profileMap)

    func setAccess(_ p: BeamProfile, _ mode: String) {
        guard let k = p.policyKey else { return }
        if mode == "allow" { access.removeValue(forKey: k) } else { access[k] = mode }
        saveConfig()
        say(mode == "block" ? "\(p.name): bloccato per Claude" : mode == "ask" ? "\(p.name): Claude chiede prima" : "\(p.name): libero")
    }

    func note(of p: BeamProfile) -> String { profileNotes[p.policyKey ?? ""] ?? "" }
    func setNote(_ p: BeamProfile, _ text: String) {
        guard let k = p.policyKey else { return }
        profileNotes[k] = text
        saveConfig()
    }

    func setProfileGuard(_ p: BeamProfile, _ v: Bool?) {
        guard let k = p.policyKey else { return }
        if let v { profileGuard[k] = v } else { profileGuard.removeValue(forKey: k) }
        saveConfig()
    }

    func addSite(_ raw: String, to p: BeamProfile) -> String? {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wild = h.hasPrefix("*.")
        if wild { h.removeFirst(2) }
        h = Store.normalizeHost(h)
        guard !h.isEmpty, h.contains(".") else { return "Scrivi un sito, es. search.google.com" }
        let key = (wild ? "*." : "") + h
        if let other = sites[key], other != p.beamName { say("\(key) passa da \(profile(other)?.name ?? other) a \(p.name)") }
        sites[key] = p.beamName
        saveConfig()
        return nil
    }

    func removeSite(_ host: String) { sites.removeValue(forKey: host); saveConfig() }

    func setDefault(_ p: BeamProfile) {
        defaultProfile = p.beamName
        saveConfig()
        say("\(p.name) è il profilo predefinito")
    }

    func addAlias(_ raw: String, to p: BeamProfile) {
        let a = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, let dir = p.chrome else { return }
        profileMap[a] = dir
        saveConfig()
    }

    func removeAlias(_ a: String) {
        profileMap.removeValue(forKey: a)
        if defaultProfile == a { defaultProfile = "" }
        saveConfig()
    }

    func revealFile(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func say(_ s: String) {
        flash = s
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if flash == s { flash = nil }
        }
    }

    // MARK: notifiche

    private func notifyApprovals(_ list: [Approval]) {
        for a in list where !notified.contains(a.id) {
            notified.insert(a.id)
            let c = UNMutableNotificationContent()
            c.title = a.isHandoff ? "Beam ha bisogno di te" : a.isAccess ? "Claude vuole usare un profilo"
                : a.isTool ? "Claude chiede il permesso" : "Beam chiede conferma"
            c.body = a.isHandoff ? "\(a.label) · poi premi Continua"
                : a.isTool ? a.label
                : a.isAccess ? "Profilo «\(a.label)» · sessione \(a.session)\(a.url.map { " · " + $0 } ?? "")"
                : "Clic su «\(a.label)» · \(a.profile ?? "") · sessione \(a.session)"
            c.categoryIdentifier = a.isHandoff ? "HANDOFF" : "APPROVAL"
            c.userInfo = ["id": a.id, "session": a.session]
            c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "approval-\(a.id)", content: c, trigger: nil))
            NSApp.requestUserAttention(.criticalRequest)
        }
    }

    // MARK: config

    func loadConfig() {
        let j = readConfig()
        guardOn = j["guard"] as? Bool ?? false
        approvalTimeout = j["approvalTimeout"] as? Int ?? 180
        autoLaunch = j["autoLaunch"] as? Bool ?? true
        profileMap = j["profileMap"] as? [String: String] ?? [:]
        nodePath = j["nodePath"] as? String ?? ""
        directOn = j["direct"] as? Bool ?? true
        defaultProfile = j["defaultProfile"] as? String ?? ""
        sites = j["sites"] as? [String: String] ?? [:]
        access = j["access"] as? [String: String] ?? [:]
        profileGuard = j["profileGuard"] as? [String: Bool] ?? [:]
        profileNotes = j["profileNotes"] as? [String: String] ?? [:]
        thumbsOn = j["thumbs"] as? Bool ?? true
        pickerOn = j["picker"] as? Bool ?? true
        workMode = j["workMode"] as? String ?? "auto"
    }

    private func readConfig() -> [String: Any] {
        guard let d = try? Data(contentsOf: Paths.config),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return j
    }

    func saveConfig() {
        var j = readConfig()
        j["guard"] = guardOn
        j["approvalTimeout"] = approvalTimeout
        j["autoLaunch"] = autoLaunch
        j["profileMap"] = profileMap
        if nodePath.isEmpty { j.removeValue(forKey: "nodePath") } else { j["nodePath"] = nodePath }
        j["direct"] = directOn
        if defaultProfile.isEmpty { j.removeValue(forKey: "defaultProfile") } else { j["defaultProfile"] = defaultProfile }
        j["sites"] = sites
        j["access"] = access
        j["profileGuard"] = profileGuard
        j["profileNotes"] = profileNotes.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        j["thumbs"] = thumbsOn
        j["picker"] = pickerOn
        j["workMode"] = workMode
        try? FileManager.default.createDirectory(at: Paths.beamHome, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: Paths.config)
        }
    }

    // MARK: credenziali (Portachiavi, servizio "beam:<host>")

    func loadCredentials() {
        guard let d = try? Data(contentsOf: Paths.credentials),
              let list = try? JSONDecoder().decode([Credential].self, from: d) else { credentials = []; return }
        credentials = list.sorted { $0.host == $1.host ? $0.account < $1.account : $0.host < $1.host }
    }

    private func saveCredentialIndex() {
        try? FileManager.default.createDirectory(at: Paths.beamHome, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(credentials) { try? d.write(to: Paths.credentials) }
    }

    static func normalizeHost(_ raw: String) -> String {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let u = URL(string: h.contains("://") ? h : "https://" + h), let host = u.host { h = host }
        return h
    }

    func addCredential(host raw: String, account: String, password: String) -> String? {
        let host = Store.normalizeHost(raw)
        guard !host.isEmpty, !account.isEmpty, !password.isEmpty else { return "Servono sito, utente e password" }
        // creata da /usr/bin/security, così l'hub la legge senza chiedere ogni volta il permesso
        let r = Shell.run("/usr/bin/security", ["add-generic-password", "-U", "-s", "beam:" + host, "-a", account,
                                                "-w", password, "-l", "Beam – " + host, "-T", "/usr/bin/security"])
        if r.code != 0 { return "Portachiavi: " + r.err.trimmingCharacters(in: .whitespacesAndNewlines) }
        credentials.removeAll { $0.host == host && $0.account == account }
        credentials.append(Credential(host: host, account: account))
        credentials.sort { $0.host == $1.host ? $0.account < $1.account : $0.host < $1.host }
        saveCredentialIndex()
        say("Credenziali salvate per \(host)")
        return nil
    }

    func deleteCredential(_ c: Credential) {
        Shell.run("/usr/bin/security", ["delete-generic-password", "-s", "beam:" + c.host, "-a", c.account])
        credentials.removeAll { $0 == c }
        saveCredentialIndex()
    }
}

// MARK: - App delegate (notifiche con Approva / Rifiuta)

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let yes = UNNotificationAction(identifier: "APPROVE", title: "Approva", options: [])
        let no = UNNotificationAction(identifier: "REFUSE", title: "Rifiuta", options: [.destructive])
        let go = UNNotificationAction(identifier: "APPROVE", title: "Continua", options: [])
        let stop = UNNotificationAction(identifier: "REFUSE", title: "Annulla", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "APPROVAL", actions: [yes, no], intentIdentifiers: []),
            UNNotificationCategory(identifier: "HANDOFF", actions: [go, stop], intentIdentifiers: [])
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        /* se `claude` muore prima di leggere il messaggio, la scrittura non deve chiudere l'app */
        signal(SIGPIPE, SIG_IGN)
        HotKey.register()
        Paths.addClaudeToPath()
        /* Esc nella chat aperta ferma la risposta, come in Claude Code */
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard e.keyCode == 53, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let w = e.window, w.identifier?.rawValue.hasPrefix("main") == true, w.attachedSheet == nil,
                  case .chat(let id) = Store.shared.nav, let c = Chats.shared.get(id), c.running else { return e }
            c.stop()
            return nil
        }
        Task { @MainActor in Store.shared.start() }
        if let dir = ProcessInfo.processInfo.environment["BEAM_SHOT"] { Task { @MainActor in await Snapshot.run(dir) } }
        if ProcessInfo.processInfo.environment["BEAM_SELFTEST"] != nil { Task { @MainActor in await SelfTest.run() } }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /* le risposte in corso si fermano con l'app, invece di restare orfane */
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            Chats.shared.stopAll()
            Chats.shared.closeAll()
            /* la modalità immagini non tocca le chat vere */
            if !Paths.dryRun { Chats.shared.save() }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["id"] as? Int
        let action = response.actionIdentifier
        let chat = (response.notification.request.content.userInfo["chat"] as? String).flatMap(UUID.init)
        let session = response.notification.request.content.userInfo["session"] as? String
        Task { @MainActor in
            if let chat, Chats.shared.get(chat) != nil { Store.shared.nav = .chat(chat); AppDelegate.showMainWindow() }
            else if let id, action == "APPROVE" { Store.shared.approve(id: id, true) }
            else if let id, action == "REFUSE" { Store.shared.approve(id: id, false) }
            else {
                if let session, let c = Chats.shared.list.first(where: { $0.beamSession == session }) { Store.shared.nav = .chat(c.id) }
                AppDelegate.showMainWindow()
            }
        }
        completionHandler()
    }

    @MainActor static func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else {
            Store.shared.openMain?()
        }
    }
}

/* BEAM_SELFTEST=1: una chat vera (non salvata) misura quanto ci mette Claude:
   accensione in anticipo, primo messaggio, secondo, interruzione. Poi esce. */
@MainActor
enum SelfTest {
    static func run() async {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let c = ChatSession(profile: Store.shared.defaultTarget?.beamName ?? "")
        c.model = "haiku"
        Chats.shared.list.insert(c, at: 0)
        Store.shared.nav = .chat(c.id)
        c.prewarm()
        print("acceso in anticipo: \(c.isWarm)")
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        func timed(_ text: String) async -> (Double?, Double) {
            let t0 = Date(), before = c.items.count
            c.send(text)
            var first: Double?
            while Date().timeIntervalSince(t0) < 60 {
                if first == nil, c.items.dropFirst(before).contains(where: { $0.kind == .assistant && !$0.text.isEmpty }) {
                    first = Date().timeIntervalSince(t0)
                }
                if !c.running && Date().timeIntervalSince(t0) > 0.3 { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return (first, Date().timeIntervalSince(t0))
        }
        let a = await timed("Rispondi solo: uno")
        print(String(format: "messaggio 1: prima parola %.2f s, fine %.2f s — %@", a.0 ?? -1, a.1, c.lastAnswer ?? "—"))
        let b = await timed("Rispondi solo: due")
        print(String(format: "messaggio 2: prima parola %.2f s, fine %.2f s — %@", b.0 ?? -1, b.1, c.lastAnswer ?? "—"))
        print("stesso processo: \(c.isWarm), sessione \(c.claudeSession ?? "—")")
        let t0 = Date()
        c.send("Conta da 1 a 3000, un numero per riga, senza altro testo.")
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        c.stop()
        while c.running && Date().timeIntervalSince(t0) < 15 { try? await Task.sleep(nanoseconds: 50_000_000) }
        print(String(format: "interrotto dopo %.1f s, processo ancora acceso: %@, ultima riga: %@", Date().timeIntervalSince(t0),
                     c.isWarm ? "sì" : "no", c.items.last?.text ?? "—"))
        /* Ferma e subito un messaggio: deve arrivare, non perdersi */
        let t1 = Date()
        c.send("Conta da 1 a 3000, un numero per riga, senza altro testo.")
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        c.stop()
        c.send("Rispondi solo: dopo")
        while Date().timeIntervalSince(t1) < 40 {
            if !c.running, c.lastAnswer?.lowercased().hasPrefix("dopo") == true { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        print(String(format: "messaggio subito dopo Ferma: %@ (%.1f s)", c.lastAnswer?.lowercased().hasPrefix("dopo") == true ? "arrivato" : "PERSO: \(c.lastAnswer ?? "—")", Date().timeIntervalSince(t1)))
        let d = await timed("Rispondi solo: tre")
        print(String(format: "dopo l'interruzione: prima parola %.2f s — %@", d.0 ?? -1, c.lastAnswer ?? "—"))
        c.closeProcess()
        NSApp.terminate(nil)
    }
}

/* BEAM_SHOT=<cartella>: immagini della finestra (Panoramica, una chat di
   esempio), per controllare la grafica senza toccare lo schermo; poi esce */
@MainActor
enum Snapshot {
    static func run(_ dir: String) async {
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        let demo = ChatSession(ChatSession.Saved(id: UUID(), title: "Pulsante arrotondato su farmerbit.it", items: [
            ChatItem(kind: .user, text: "Questo pulsante fallo con gli angoli arrotondati e il testo in maiuscolo"),
            ChatItem(kind: .tool, text: "", detail: "working in the person's own tab now: Farmerbit — Home", tool: "mcp__plugin_beam-chrome_beam__beam_here", done: true),
            ChatItem(kind: .tool, text: "", detail: "200 GET /wp-json/wp/v2/pages/7?context=edit", tool: "mcp__plugin_beam-chrome_beam__beam_fetch", arg: "/wp-json/wp/v2/pages/7?context=edit", done: true),
            ChatItem(kind: .tool, text: "", detail: "→ saved: page 7", tool: "mcp__plugin_beam-chrome_beam__beam_fetch", arg: "/wp-json/wp/v2/pages/7", done: true),
            ChatItem(kind: .tool, text: "", tool: "mcp__plugin_beam-chrome_beam__beam_command", arg: "reload", done: true),
            ChatItem(kind: .assistant, text: "Fatto. Il pulsante **«Scopri di più»** ora ha:\n\n- angoli arrotondati a 30 px\n- testo in maiuscolo\n\nHo ricaricato la tua scheda: lo vedi già. La modifica è nel blocco Pulsante della pagina 7, quindi resta anche se riapri l'editor."),
            ChatItem(kind: .info, text: "18 s · 4 passi"),
        ], profile: Store.shared.defaultTarget?.beamName ?? "", claudeSession: nil, beamSession: "app-demo01", updated: Date()))
        var pr = Project(name: "Polin")
        pr.folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Local Sites").path
        pr.notes = "Il codice si prova prima in locale"
        pr.sites = ["polin.it", "stage.polin.it", "polinfse.local"]
        Store.shared.credentials.append(Credential(host: "stage.polin.it", account: "dev"))   // solo in memoria
        Projects.shared.list.insert(pr, at: 0)
        demo.projectId = pr.id
        demo.contextUsed = 64_000
        demo.contextWindow = 200_000
        Chats.shared.list.insert(demo, at: 0)
        /* una voce di diario, solo in memoria */
        Diary.shared.entries.insert(DiaryEntry(id: UUID(), title: "Font 5 stelle nella pagina prodotti", projectId: pr.id,
            closed: Date().addingTimeInterval(-86_400 * 2),
            summary: "**Fatto**\n- Aggiunto il 5 nella tabella della pagina prodotti\n- Titoli in Montserrat\n\n**Dove**\n- stage.polin.it, pagina Prodotti (ID 12)\n- `wp-content/themes/polin/style.css`\n\n**Da fare**\n- Controllare i titoli su mobile"), at: 0)
        Diary.shared.entries.insert(DiaryEntry(id: UUID(), title: "Banner diversi per categoria", projectId: pr.id, closed: Date()), at: 0)
        Diary.shared.working.insert(Diary.shared.entries[0].id)
        let t0 = Date()
        let term = await Task.detached { TerminalBridge.recent() }.value
        print("terminale: \(term.count) conversazioni in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        for s in term.prefix(4) { print("  · \(s.title) — \(s.cwd)") }
        if let first = term.first {
            let its = await Task.detached { TerminalBridge.items(first.file) }.value
            print("  prima: \(its.count) elementi, \(its.filter { $0.kind == .user }.count) messaggi tuoi, \(its.filter { $0.kind == .tool }.count) passi")
        }
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let img = NSImage(contentsOf: icon), let p = Attach.save(img) {
            demo.items[0].images = [p]
            demo.attachments = [p]
        }
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 500 }) else { NSApp.terminate(nil); return }
        w.setContentSize(NSSize(width: 1320, height: 860))
        for (name, nav) in [("panoramica", Nav.overview), ("chat", Nav.chat(demo.id)), ("progetti", Nav.projects), ("diario", Nav.project(pr.id)), ("profili", Nav.profiles)] {
            Store.shared.nav = nav
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            /* le finestre della propria app si leggono senza permessi */
            typealias Grab = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { continue }
            let grab = unsafeBitCast(sym, to: Grab.self)
            guard let img = grab(.null, 1 << 3, UInt32(w.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue() else { continue }
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        /* la scheda del progetto, in una finestra sua */
        let ed = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 580, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        ed.contentView = NSHostingView(rootView: ProjectEditor(project: pr, isNew: false).environmentObject(Store.shared))
        ed.orderFront(nil)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        typealias Grab2 = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
           let img = unsafeBitCast(sym, to: Grab2.self)(.null, 1 << 3, UInt32(ed.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue() {
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("progetto.png"))
        }
        NSApp.terminate(nil)
    }
}

/* ⌃⌥⌘P from any app: Beam in pausa / riprendi. Carbon's hot key needs no
   Accessibility permission. */
enum HotKey {
    static var ref: EventHotKeyRef?
    static let label = "⌃⌥⌘P"
    static func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in
                Store.shared.togglePause()
                NSSound(named: "Tink")?.play()
            }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x4245_414D), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(cmdKey | optionKey | controlKey), id, GetApplicationEventTarget(), 0, &ref)
    }
}

enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }
    @discardableResult static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch { return error.localizedDescription }
    }
}

// MARK: - Pezzi comuni

struct Dot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

struct Pill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption.weight(.medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

func stateColor(_ s: String?) -> Color {
    switch s {
    case "headless": return .blue
    case "visible": return .green
    case "login": return .orange
    default: return .secondary
    }
}

func stateText(_ s: String?) -> String {
    switch s {
    case "headless": return "attivo, senza finestra"
    case "visible": return "attivo, con finestra"
    case "login": return "login in corso"
    default: return "spento"
    }
}

let timeFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

struct ApprovalCard: View {
    @EnvironmentObject var store: Store
    let a: Approval
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: a.isHandoff ? "person.fill.questionmark" : a.isAccess ? "person.badge.key.fill" : a.isTool ? "terminal.fill" : "hand.raised.fill").foregroundStyle(.orange)
                Text(a.isHandoff ? "Tocca a te: \(a.label)" : a.isAccess ? "Claude vuole usare il profilo «\(a.label)»"
                     : a.isTool ? (a.what == "Bash" ? "Claude vuole eseguire questo comando" : "Claude vuole usare \(a.what ?? "uno strumento")")
                     : "Clic su «\(a.label)»")
                    .font(compact ? .callout.weight(.semibold) : .headline).lineLimit(3)
            }
            if let owner = Chats.shared.list.first(where: { $0.beamSession == a.session }),
               store.nav != .chat(owner.id) {
                Button { store.nav = .chat(owner.id) } label: {
                    Label("dalla chat «\(owner.title)»", systemImage: "text.bubble").font(.caption)
                }
                .buttonStyle(.link)
            }
            if a.isTool {
                Text(a.label).font(.callout.monospaced()).lineLimit(compact ? 3 : 8).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            } else {
                Text("\(a.profile ?? "—") · sessione \(a.session)\(a.url.map { " · " + $0 } ?? "")")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack {
                Button { store.approve(a, true) } label: {
                    Label(a.isHandoff ? "Continua" : (a.isAccess || a.isTool) ? "Consenti" : "Approva", systemImage: a.isHandoff ? "arrow.right" : "checkmark")
                }
                    .buttonStyle(.borderedProminent).tint(.green)
                    .help(a.isTool ? "Consenti questo comando" : "")
                Button(role: .destructive) { store.approve(a, false) } label: {
                    Label(a.isHandoff ? "Annulla" : "Rifiuta", systemImage: "xmark")
                }
                    .buttonStyle(.bordered)
            }
            .controlSize(compact ? .small : .regular)
        }
        .padding(compact ? 10 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.35)))
    }
}

struct EventRow: View {
    @EnvironmentObject var store: Store
    let e: HubEvent
    var thumbs = false
    var body: some View {
        HStack(alignment: thumbs ? .top : .firstTextBaseline, spacing: 8) {
            Text(timeFmt.string(from: e.date)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            statusIcon.frame(width: 14)
            if thumbs {
                if e.thumb == true { ThumbView(n: e.n, width: 128) }
                else if e.op == "download" { Image(systemName: "arrow.down.doc.fill").font(.largeTitle).foregroundStyle(.blue).frame(width: 128, height: 40) }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(e.op).font(.callout.weight(.semibold))
                    Text(e.what ?? "").font(.callout).lineLimit(1).truncationMode(.middle)
                }
                if thumbs, let t = e.title ?? e.url { Text(t).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                if let err = e.error { Text(err).font(.caption).foregroundStyle(.red).lineLimit(3) }
                if let n = e.note { Text(n).font(.caption).foregroundStyle(.orange) }
                if let f = e.file {
                    HStack(spacing: 6) {
                        Text(f).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        Button("Mostra nel Finder") { store.revealFile(f) }.buttonStyle(.link).font(.caption)
                    }
                }
            }
            Spacer(minLength: 8)
            Text([e.profile, e.session].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if let ms = e.ms { Text(ms >= 1000 ? String(format: "%.1fs", Double(ms) / 1000) : "\(ms)ms")
                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 48, alignment: .trailing) }
        }
    }

    @ViewBuilder var statusIcon: some View {
        switch e.status {
        case "ok": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "error": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "waiting": Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        default: ProgressView().controlSize(.mini)
        }
    }
}

// MARK: - Finestra principale

enum Nav: Hashable {
    case overview, chat(UUID), projects, project(UUID?), profiles, activity, credentials
}

struct RootView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    @ObservedObject var projects = Projects.shared
    @Environment(\.openWindow) private var openWindow
    @State private var editing: Project?
    @State private var editingIsNew = false
    @State private var showTerminal = false
    @State private var renaming: ChatSession?
    @State private var renameText = ""

    private var selection: Binding<Nav?> {
        Binding(get: { store.nav }, set: { if let s = $0 { store.nav = s } })
    }
    private var currentChat: ChatSession? {
        if case .chat(let id) = store.nav { return chats.get(id) }
        return nil
    }

    var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                Label("Panoramica", systemImage: "square.grid.2x2")
                    .badge(store.approvals.count)
                    .tag(Nav.overview)

                Label("Progetti", systemImage: "folder")
                    .badge(projects.list.count)
                    .tag(Nav.projects)

                SwiftUI.Section("Beam") {
                    Label("Profili", systemImage: "person.2").tag(Nav.profiles)
                    Label("Cronologia", systemImage: "clock.arrow.circlepath").tag(Nav.activity)
                    Label("Credenziali", systemImage: "key").tag(Nav.credentials)
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            .safeAreaInset(edge: .top) {
                HStack(spacing: 6) {
                    Button { chats.new() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "square.and.pencil")
                            Text("Nuova chat").lineLimit(1).fixedSize()
                            Spacer(minLength: 4)
                            Text("⌘N").font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(BeamTheme.accent.opacity(0.14)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    sideButton("folder.badge.plus", "Nuovo progetto: cartella, profilo, siti e note insieme") {
                        editingIsNew = true; editing = Project(name: "")
                    }
                    sideButton("terminal", "Continua qui una conversazione aperta nel Terminale") { showTerminal = true }
                }
                .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 2)
            }
            .safeAreaInset(edge: .bottom) { hubFooter.padding(.horizontal, 14).padding(.vertical, 10) }
        } detail: {
            VStack(spacing: 0) {
                if store.paused { PausedBar() }
                let others = store.approvals.filter { $0.session != currentChat?.beamSession }
                if !others.isEmpty && store.nav != .overview {
                    VStack(spacing: 8) { ForEach(others) { ApprovalCard(a: $0, compact: true) } }
                        .padding([.horizontal, .top], 16)
                }
                detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay(alignment: .top) {
                if let f = store.flash ?? store.lastError {
                    Toast(text: f, error: store.lastError == f, dismiss: store.lastError == f ? { store.lastError = nil } : nil)
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.2), value: store.flash ?? store.lastError)
            .alert("Rinomina la chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Titolo", text: $renameText)
                Button("Rinomina") {
                    let t = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let c = renaming, !t.isEmpty { c.title = t; chats.save() }
                    renaming = nil
                }
                Button("Annulla", role: .cancel) { renaming = nil }
            }
            .onAppear(perform: growWindowOnce)
            .sheet(item: $editing) { pr in ProjectEditor(project: pr, isNew: editingIsNew).environmentObject(store) }
            .sheet(isPresented: $showTerminal) { TerminalSessionsView() }
            .onAppear { store.openMain = { openWindow(id: "main") } }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    /* niente da fermare: resta solo la scorciatoia */
                    if store.paused || chats.list.contains(where: { $0.running }) || !store.sessions.isEmpty {
                    Button { store.togglePause() } label: {
                        Label(store.paused ? "Riprendi" : "Ferma Claude", systemImage: store.paused ? "play.fill" : "stop.fill")
                            .labelStyle(.titleAndIcon)
                    }
                    .tint(store.paused ? BeamTheme.fine : BeamTheme.stop)
                    .help(store.paused ? "Riprendi Beam (\(HotKey.label))" : "Ferma subito ogni comando di Claude nel browser (\(HotKey.label), anche da un'altra app)")
                    .disabled(store.hubDown || store.oldHub != nil)
                    }
                }
            }
        }
    }

    func sideButton(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(width: 32, height: 31)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    func chatRow(_ c: ChatSession) -> some View {
        SidebarChatRow(chat: c)
            .tag(Nav.chat(c.id))
            .contextMenu {
                if let w = c.window { Button("Mostra la finestra di Chrome") { store.focusSession(w) } }
                if c.running { Button("Ferma la risposta") { c.stop() } }
                Button("Rinomina…") { renameText = c.title; renaming = c }
                Button("Apri nel Terminale") { TerminalBridge.open(c) }.disabled(c.running)
                Menu("Sposta nel progetto") {
                    ForEach(projects.list) { pr in
                        Button(pr.name) { c.projectId = pr.id; chats.save() }.disabled(c.projectId == pr.id)
                    }
                    if !projects.list.isEmpty { Divider() }
                    Button("Nessun progetto") { c.projectId = nil; chats.save() }.disabled(c.projectId == nil)
                    Button("Nuovo progetto…") { editingIsNew = true; editing = Project(name: "") }
                }
                Divider()
                Button("Chiudi la chat") { chats.close(c) }
            }
    }

    /* chi aveva la finestra piccola di prima la ritrova grande, una volta */
    func growWindowOnce() {
        let key = "beam.window.grown.1"
        guard !UserDefaults.standard.bool(forKey: key), ProcessInfo.processInfo.environment["BEAM_SHOT"] == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }),
                  let screen = w.screen?.visibleFrame else { return }
            UserDefaults.standard.set(true, forKey: key)
            guard w.frame.width < 1200 || w.frame.height < 780 else { return }
            let size = NSSize(width: min(1320, screen.width - 40), height: min(880, screen.height - 40))
            w.setFrame(NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width, height: size.height),
                       display: true, animate: true)
        }
    }

    var hubFooter: some View {
        HStack(spacing: 8) {
            BeamDot(size: 7, color: store.hubDown ? BeamTheme.stop : store.oldHub != nil ? BeamTheme.wait : store.paused ? BeamTheme.stop : BeamTheme.fine, live: false)
            Text(store.hubDown ? "Hub spento" : store.oldHub.map { "Hub v\($0) (vecchio)" } ?? (store.paused ? "In pausa" : "Beam \(store.state?.version ?? "?")"))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Impostazioni (⌘,)")
        }
    }

    @ViewBuilder var detail: some View {
        switch store.nav {
        case .chat(let id):
            if let c = chats.get(id) { ChatView(chat: c).id(id) } else { OverviewView() }
        case .overview: OverviewView()
        case .profiles: ProfilesView().navigationTitle("Profili")
        case .activity: ActivityView().navigationTitle("Cronologia")
        case .credentials: CredentialsView().navigationTitle("Credenziali")
        case .projects: ProjectsView()
        case .project(let id): ProjectDetailView(projectId: id).id(id)
        }
    }
}

struct PausedBar: View {
    @EnvironmentObject var store: Store
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.circle.fill").font(.title2)
            VStack(alignment: .leading, spacing: 1) {
                Text("Beam è in pausa").fontWeight(.semibold)
                Text("Ogni comando di Claude nel browser viene rifiutato finché non riprendi.").font(.caption)
            }
            Spacer()
            Button("Riprendi") { store.setPause(false) }.buttonStyle(.borderedProminent).tint(BeamTheme.fine)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(BeamTheme.stop.opacity(0.85))
    }
}

// MARK: Profili

// ProfilesView, ProfileCard, ProfileDetail: ProfilesUI.swift

func directLine(_ p: BeamProfile) -> String {
    var parts: [String] = ["Chrome \"" + (p.chrome ?? p.id) + "\""]
    if p.open == true { parts.append("aperto") }
    if let v = p.version { parts.append("estensione v" + v + " (non più necessaria)") }
    let ss: [String] = p.sessions ?? []
    if !ss.isEmpty { parts.append("sessioni: " + ss.joined(separator: ", ")) }
    return parts.joined(separator: " · ")
}

struct DirectStatusRow: View {
    @EnvironmentObject var store: Store
    var body: some View {
        let d = store.direct
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon(d)).foregroundStyle(color(d)).font(.title3)
            VStack(alignment: .leading, spacing: 3) {
                Text(title(d)).fontWeight(.semibold)
                Text(detail(d)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if d?.available != true {
                Button("Apri chrome://inspect") { store.openInspect() }
            } else if d?.connected != true && d?.waiting != true {
                Button("Collega ora") { store.directConnect() }.disabled(store.busy.contains("direct"))
            }
        }
        .padding(.vertical, 4)
    }
    func icon(_ d: DirectState?) -> String {
        guard let d, d.enabled != false else { return "bolt.slash" }
        if d.connected { return "bolt.horizontal.circle.fill" }
        if d.waiting { return "hand.tap" }
        return d.available ? "bolt.horizontal.circle" : "exclamationmark.triangle"
    }
    func color(_ d: DirectState?) -> Color {
        guard let d, d.enabled != false else { return .secondary }
        if d.connected { return .green }
        if d.waiting { return .orange }
        return d.available ? .blue : .orange
    }
    func title(_ d: DirectState?) -> String {
        guard let d else { return "Collegamento diretto: hub non pronto" }
        if d.enabled == false { return "Collegamento diretto spento (Impostazioni)" }
        if d.connected { return "Collegato al tuo Chrome" }
        if d.waiting { return "Chrome chiede il permesso: clicca «Consenti»" }
        return d.available ? "Pronto: si collega al primo comando" : "Da attivare in Chrome (una volta)"
    }
    func detail(_ d: DirectState?) -> String {
        guard let d else { return "" }
        if let e = d.error, !d.connected { return e }
        if d.connected { return d.profiles.isEmpty ? "Nessun profilo usato ancora." : "Profili in uso: " + d.profiles.joined(separator: ", ") }
        if d.available { return "Chrome chiederà «Consenti» una volta, poi resta collegato finché Chrome o l'hub non si riavviano." }
        return "Apri chrome://inspect/#remote-debugging in Chrome e attiva il debug remoto. Finché è spento, Beam usa l'estensione dove c'è."
    }
}

// MARK: Attività

struct ActivityView: View {
    @EnvironmentObject var store: Store
    @State private var filter = ""
    @State private var onlyErrors = false
    @State private var pictures = true
    var body: some View {
        let all = Array((store.state?.events ?? []).reversed())
        let sessions = Array(Set(all.map { $0.session })).sorted()
        let shown = all.filter { (filter.isEmpty || $0.session == filter) && (!onlyErrors || $0.status == "error") }
        VStack(spacing: 0) {
            HStack {
                Picker("Sessione", selection: $filter) {
                    Text("Tutte").tag("")
                    ForEach(sessions, id: \.self) { Text($0).tag($0) }
                }.frame(maxWidth: 280)
                Toggle("Solo errori", isOn: $onlyErrors)
                Toggle("Immagini", isOn: $pictures)
                Spacer()
                Text("\(shown.count) comandi").foregroundStyle(.secondary).font(.caption)
            }
            .padding(12)
            Divider()
            List(shown) { EventRow(e: $0, thumbs: pictures).padding(.vertical, 2) }
        }
    }
}

// MARK: Credenziali

struct CredentialsView: View {
    @EnvironmentObject var store: Store
    @State private var host = ""
    @State private var account = ""
    @State private var password = ""
    @State private var err: String?

    var body: some View {
        Form {
            SwiftUI.Section {
                if store.credentials.isEmpty { Text("Nessuna credenziale.").foregroundStyle(.secondary) }
                ForEach(store.credentials) { c in
                    HStack {
                        Image(systemName: "key.fill").foregroundStyle(.secondary)
                        Text(c.host).fontWeight(.medium)
                        Text(c.account).foregroundStyle(.secondary)
                        Spacer()
                        Button(role: .destructive) { store.deleteCredential(c) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
            } header: { Text("Nel Portachiavi") } footer: {
                Text("`beam login` compila il modulo di accesso della pagina aperta con queste credenziali. Vale solo per il sito della pagina: una pagina non può farsi dare la password di un altro sito. La password va dal Portachiavi alla pagina e non passa mai da Claude.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section("Aggiungi") {
                TextField("Sito (es. clienti.example.com)", text: $host)
                TextField("Utente o email", text: $account)
                SecureField("Password", text: $password)
                HStack {
                    if let err { Text(err).foregroundStyle(.red).font(.caption) }
                    Spacer()
                    Button("Salva nel Portachiavi") {
                        err = store.addCredential(host: host, account: account, password: password)
                        if err == nil { host = ""; account = ""; password = "" }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(host.isEmpty || account.isEmpty || password.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Impostazioni

extension SettingsView {
    func checkNotify() async {
        let s = await UNUserNotificationCenter.current().notificationSettings()
        notifyOn = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @State private var loginItem = LoginItem.enabled
    @State private var exporting = false
    @State private var nodeFound = ""

    @State private var diskFull = DiskAccess.full
    @State private var notifyOn: Bool?

    var body: some View {
        Form {
            SwiftUI.Section {
                LabeledContent("Accesso completo al disco") {
                    HStack {
                        Text(diskFull ? "sì" : "no").foregroundStyle(diskFull ? BeamTheme.fine : BeamTheme.wait)
                        if !diskFull { Button("Apri Impostazioni") { DiskAccess.openSettings() }.controlSize(.small) }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in diskFull = DiskAccess.full }
                LabeledContent("Notifiche") {
                    HStack {
                        Text(notifyOn == nil ? "…" : notifyOn! ? "attive" : "spente").foregroundStyle(notifyOn == false ? BeamTheme.wait : BeamTheme.fine)
                        if notifyOn == false {
                            Button("Apri Impostazioni") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=" + (Bundle.main.bundleIdentifier ?? ""))!)
                            }.controlSize(.small)
                        }
                    }
                }
                .task { await checkNotify() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await checkNotify() } }
            } header: { Text("Chat con Claude") } footer: {
                Text("Claude parte dalla cartella Inizio, con la tua memoria, i tuoi CLAUDE.md e i tuoi strumenti, nella modalità auto come nel Terminale: le cose sicure le fa da solo, quelle rischiose te le chiede nella chat. Con l'accesso completo macOS non chiede più il permesso per Foto, Musica, Documenti…")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section {
                Toggle("Chiedi prima di salvare, pubblicare o eliminare", isOn: $store.guardOn)
                    .onChange(of: store.guardOn) { _, _ in store.saveConfig() }
                Stepper("Attesa massima: \(store.approvalTimeout) s", value: $store.approvalTimeout, in: 30...900, step: 30)
                    .onChange(of: store.approvalTimeout) { _, _ in store.saveConfig() }
                    .disabled(!store.guardOn)
            } header: { Text("Conferme") } footer: {
                Text("Un clic su un pulsante come Salva, Aggiorna, Pubblica, Invia, Elimina, Paga resta in attesa finché non lo approvi qui o dalla notifica. Con l'app chiusa viene rifiutato.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section {
                Toggle("Usa il mio Chrome direttamente (senza estensione)", isOn: $store.directOn)
                    .onChange(of: store.directOn) { _, _ in store.saveConfig() }
                Picker("Profilo quando Claude non ne indica uno", selection: $store.defaultProfile) {
                    Text("l'ultimo usato in Chrome").tag("")
                    ForEach(store.chromeProfiles) { Text($0.name).tag($0.dir) }
                }
                .onChange(of: store.defaultProfile) { _, _ in store.saveConfig() }
            } header: { Text("Collegamento diretto") } footer: {
                Text("Richiede il debug remoto attivo in chrome://inspect/#remote-debugging. Chrome mostra la barra «controllato da software di test» mentre Beam è collegato.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section {
                Toggle("Apri Chrome da solo sul profilo richiesto", isOn: $store.autoLaunch)
                    .onChange(of: store.autoLaunch) { _, _ in store.saveConfig() }
                Toggle("Un'immagine della pagina dopo ogni azione (Cronologia)", isOn: $store.thumbsOn)
                    .onChange(of: store.thumbsOn) { _, _ in store.saveConfig() }
                LabeledContent("Ferma Claude da qualsiasi app", value: HotKey.label)
                Toggle("⌥clic su un elemento in Chrome per indicarlo a Claude («questo»)", isOn: $store.pickerOn)
                    .onChange(of: store.pickerOn) { _, _ in store.saveConfig() }
                Picker("Come Claude fa le modifiche", selection: $store.workMode) {
                    Text("Auto: decide Claude").tag("auto")
                    Text("Visivo: nella pagina o nell'editor").tag("visual")
                    Text("Dietro le quinte: via API, senza editor").tag("background")
                }
                .onChange(of: store.workMode) { _, _ in store.saveConfig() }
            } header: { Text("Comodità") } footer: {
                Text("Le immagini restano solo in memoria nell'hub (le ultime 150) e non arrivano a Claude. Siti, nomi e permessi di ogni profilo sono nella sezione Profili.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section("Hub") {
                LabeledContent("Stato", value: store.hubDown ? "spento" : store.oldHub != nil ? "acceso · v\(store.oldHub!) (vecchio, senza pannello)" : "acceso · v\(store.state?.version ?? "?") · pid \(store.state?.pid ?? 0) · porta \(store.state?.port ?? 0)")
                LabeledContent("Versione nell'app", value: "\(Paths.bundledVersion ?? "—") · build \(Paths.appBuild) · hub \(Paths.bundledBuild ?? "—")")
                if let b = store.state?.build {
                    LabeledContent("Codice dell'hub acceso", value: b == Paths.bundledBuild ? "\(b) · uguale all'app" : "\(b) · diverso: si aggiorna quando è libero")
                }
                HStack {
                    TextField("Percorso di node (vuoto = automatico)", text: $store.nodePath)
                        .onSubmit { store.saveConfig(); nodeFound = Paths.node(configured: store.nodePath) ?? "non trovato" }
                        .onAppear { nodeFound = Paths.node(configured: store.nodePath) ?? "non trovato" }
                    Text(nodeFound).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack {
                    Spacer()
                    Button("Riavvia hub") { Task { await store.startOrReplaceHub() } }
                }
            }

            SwiftUI.Section {
                HStack {
                    Button("Apri la cartella dei registri") {
                        try? FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(Paths.logs)
                    }
                    Spacer()
                    Button(exporting ? "Preparo…" : "Esporta diagnostica") {
                        exporting = true
                        Task { @MainActor in
                            if let z = Diagnostics.export() { store.revealFile(z.path); store.say("Diagnostica sulla Scrivania") }
                            else { store.lastError = "Non sono riuscito a creare lo zip della diagnostica" }
                            exporting = false
                        }
                    }.disabled(exporting)
                }
            } header: { Text("Diagnostica") } footer: {
                Text("I registri (hub, relay, app) stanno in ~/.beam/logs e tengono errori, avvii e collegamenti, non il contenuto delle pagine. Lo zip aggiunge versioni e stato; niente password né chat.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section("App") {
                Toggle("Apri Beam all'avvio del Mac", isOn: $loginItem)
                    .onChange(of: loginItem) { _, v in if let e = LoginItem.set(v) { store.lastError = e; loginItem = LoginItem.enabled } }
            }
        }
        .formStyle(.grouped)
    }

    func chromeLabel(_ dir: String) -> String {
        if let p = store.chromeProfiles.first(where: { $0.dir == dir }) { return "\(p.name) (\(dir))" }
        return dir
    }
}

// MARK: - Barra dei menu

struct MenuPanel: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    @Environment(\.openWindow) private var openWindow
    @State private var quick = ""
    @State private var quickProfile = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 20, height: 20)
                Text("Beam").font(.headline)
                Spacer()
                BeamDot(size: 7, color: store.hubDown ? BeamTheme.stop : store.oldHub != nil ? BeamTheme.wait : store.paused ? BeamTheme.stop : BeamTheme.fine, live: false)
                Text(store.hubDown ? "hub spento" : store.oldHub.map { "hub v\($0) vecchio" } ?? (store.paused ? "in pausa" : "attivo"))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Button { store.togglePause() } label: {
                HStack {
                    Image(systemName: store.paused ? "play.fill" : "stop.fill")
                    Text(store.paused ? "Riprendi Beam" : "Ferma Claude nel browser")
                    Spacer()
                    Text(HotKey.label).font(.caption).opacity(0.7)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(store.paused ? BeamTheme.fine : BeamTheme.stop)
            .controlSize(.large)
            .disabled(store.hubDown || store.oldHub != nil)

            ForEach(store.approvals) { ApprovalCard(a: $0, compact: true) }

            let busy = chats.list.filter { $0.running || $0.unread || $0.waitingApproval }
            if !busy.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(busy.prefix(5)) { c in
                        MenuChatRow(chat: c) { open(.chat(c.id)) }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("Chiedi a Claude…", text: $quick)
                        .textFieldStyle(.plain)
                        .onSubmit(sendQuick)
                    Button(action: sendQuick) {
                        Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(quick.trimmingCharacters(in: .whitespaces).isEmpty ? Color.primary.opacity(0.1) : BeamTheme.accent))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(quick.trimmingCharacters(in: .whitespaces).isEmpty || store.paused)
                }
                ProfileMenu(selection: $quickProfile).controlSize(.small)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(BeamTheme.line))

            Divider()
            HStack {
                Button("Apri Beam") { open(nil) }
                Spacer()
                Toggle("Conferme", isOn: Binding(get: { store.guardOn }, set: { store.guardOn = $0; store.saveConfig() }))
                    .toggleStyle(.switch).controlSize(.mini)
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.buttonStyle(.borderless).help("Esci (l'hub resta acceso)")
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    func open(_ nav: Nav?) {
        if let nav { store.nav = nav }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }


    func sendQuick() {
        let q = quick.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !store.paused else { return }
        quick = ""
        let c = chats.new(profile: quickProfile.isEmpty ? nil : quickProfile)
        c.send(q)
        open(.chat(c.id))
    }
}

struct MenuChatRow: View {
    @ObservedObject var chat: ChatSession
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ChatAvatar(chat: chat, size: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(chat.title).lineLimit(1)
                    Group {
                        if chat.waitingApproval { Text("aspetta te").foregroundStyle(BeamTheme.wait) }
                        else if chat.running { Text(chat.status.isEmpty ? "lavora" : chat.status).foregroundStyle(.secondary).beamSweep() }
                        else { Text("ha risposto").foregroundStyle(BeamTheme.accent) }
                    }
                    .font(.caption).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/* l'icona nella barra dei menu; c'è sempre, quindi da qui si può riaprire la finestra */
struct MenuBarIcon: View {
    @ObservedObject var store: Store
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Image(systemName: store.approvals.isEmpty ? (store.hubDown ? "bolt.horizontal.circle" : "bolt.horizontal.circle.fill")
                                                 : "exclamationmark.circle.fill")
            .onAppear { if store.openMain == nil { store.openMain = { openWindow(id: "main") } } }
    }
}

// MARK: - App

@main
struct BeamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = Store.shared

    var body: some Scene {
        Window("Beam", id: "main") {
            RootView()
                .environmentObject(store)
                .frame(minWidth: 940, minHeight: 600)
                .tint(BeamTheme.accent)
                .onAppear { store.start() }
        }
        .defaultSize(width: 1320, height: 880)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Nuova chat") { Chats.shared.new(); AppDelegate.showMainWindow() }
                    .keyboardShortcut("n")
            }
            CommandMenu("Chat") {
                Button("Chat successiva") { Chats.shared.select(offset: 1) }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Chat precedente") { Chats.shared.select(offset: -1) }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                Button("Chiudi la chat") {
                    if case .chat(let id) = Store.shared.nav, let c = Chats.shared.get(id) { Chats.shared.close(c) }
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                Divider()
                Button("Panoramica") { Store.shared.nav = .overview }
                    .keyboardShortcut("0")
                ForEach(1...9, id: \.self) { i in
                    Button("Chat \(i)") { Chats.shared.select(index: i - 1) }
                        .keyboardShortcut(KeyEquivalent(Character("\(i)")))
                }
                Button(Store.shared.paused ? "Riprendi Beam" : "Ferma Claude") { Store.shared.togglePause() }
            }
        }

        Settings {
            TabView {
                SettingsView().tabItem { Label("Generali", systemImage: "gearshape") }
                ConnectorsView().tabItem { Label("Connettori", systemImage: "point.3.connected.trianglepath.dotted") }
            }
                .environmentObject(store)
                .frame(width: 580, height: 660)
                .tint(BeamTheme.accent)
        }

        MenuBarExtra {
            MenuPanel().environmentObject(store).tint(BeamTheme.accent)
        } label: {
            MenuBarIcon(store: store)
        }
        .menuBarExtraStyle(.window)
    }
}
