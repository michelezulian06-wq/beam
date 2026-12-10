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
}

struct DirectState: Decodable {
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

struct HubState: Decodable {
    var version: String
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

enum Shell {
    @discardableResult
    static func run(_ exe: String, _ args: [String]) -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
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
    @Published var lastError: String?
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
    @Published var thumbsOn = true
    @Published var pickerOn = true
    @Published var workMode = "auto"     // auto | visual | background
    @Published var section: Section = .ask
    private let thumbCache = NSCache<NSNumber, NSImage>()

    private var notified = Set<Int>()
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
    var versionMismatch: Bool {
        guard let s = state, let b = Paths.bundledVersion else { return false }
        return s.version != b
    }

    func start() {
        guard !started else { return }
        started = true
        loadConfig()
        loadCredentials()
        Task { await ensureHub() }
        Task {
            var tick = 0
            while true {
                await poll()
                if tick % 4 == 0 { await pollSessions() }
                if tick % 30 == 0 { await pollChrome() }
                tick += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func poll() async {
        do {
            let s = try await hub.state()
            state = s
            hubDown = false
            oldHub = nil
            notifyApprovals(s.approvals)
        } catch {
            state = nil
            if let h = await hub.health() {
                // risponde, ma non è l'hub di questa app
                hubDown = false
                oldHub = (h["version"] as? String) ?? "vecchio"
            } else {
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
        // staccato dall'app: l'hub resta acceso anche se chiudi Beam, come quando lo avvia la CLI
        let cmd = "nohup '\(node)' '\(server.path)' >/dev/null 2>&1 &"
        Shell.run("/bin/zsh", ["-c", cmd])
        for _ in 0..<30 {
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
            c.title = a.isHandoff ? "Beam ha bisogno di te" : a.isAccess ? "Claude vuole usare un profilo" : "Beam chiede conferma"
            c.body = a.isHandoff ? "\(a.label) · poi premi Continua"
                : a.isAccess ? "Profilo «\(a.label)» · sessione \(a.session)\(a.url.map { " · " + $0 } ?? "")"
                : "Clic su «\(a.label)» · \(a.profile ?? "") · sessione \(a.session)"
            c.categoryIdentifier = a.isHandoff ? "HANDOFF" : "APPROVAL"
            c.userInfo = ["id": a.id]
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
        HotKey.register()
        Task { @MainActor in Store.shared.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["id"] as? Int
        let action = response.actionIdentifier
        Task { @MainActor in
            if let id, action == "APPROVE" { Store.shared.approve(id: id, true) }
            else if let id, action == "REFUSE" { Store.shared.approve(id: id, false) }
            else { AppDelegate.showMainWindow() }
        }
        completionHandler()
    }

    static func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "Beam" }) {
            w.makeKeyAndOrderFront(nil)
        }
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
                Image(systemName: a.isHandoff ? "person.fill.questionmark" : a.isAccess ? "person.badge.key.fill" : "hand.raised.fill").foregroundStyle(.orange)
                Text(a.isHandoff ? "Tocca a te: \(a.label)" : a.isAccess ? "Claude vuole usare il profilo «\(a.label)»" : "Clic su «\(a.label)»")
                    .font(compact ? .callout.weight(.semibold) : .headline).lineLimit(3)
            }
            Text("\(a.profile ?? "—") · sessione \(a.session)\(a.url.map { " · " + $0 } ?? "")")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Button { store.approve(a, true) } label: {
                    Label(a.isHandoff ? "Continua" : a.isAccess ? "Consenti" : "Approva", systemImage: a.isHandoff ? "arrow.right" : "checkmark")
                }
                    .buttonStyle(.borderedProminent).tint(.green)
                    .keyboardShortcut(compact ? nil : .defaultAction)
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

enum Section: String, CaseIterable, Identifiable {
    case ask = "Chiedi", overview = "Panoramica", profiles = "Profili", sessions = "Sessioni", activity = "Cronologia",
         credentials = "Credenziali", settings = "Impostazioni"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .ask: return "text.bubble"
        case .overview: return "gauge.with.dots.needle.33percent"
        case .profiles: return "person.2"
        case .sessions: return "macwindow.on.rectangle"
        case .activity: return "list.bullet.rectangle"
        case .credentials: return "key"
        case .settings: return "gearshape"
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: Store
    private var selection: Binding<Section?> {
        Binding(get: { store.section }, set: { if let s = $0 { store.section = s } })
    }
    private var section: Section { store.section }

    var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                ForEach(Section.allCases) { s in
                    Label(s.rawValue, systemImage: s.icon)
                        .badge(s == .overview && !store.approvals.isEmpty ? store.approvals.count : 0)
                        .tag(s)
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .safeAreaInset(edge: .bottom) { hubFooter.padding(10) }
        } detail: {
            VStack(spacing: 0) {
                if store.paused { PausedBar() }
                if !store.approvals.isEmpty && section != .overview {
                    VStack(spacing: 8) { ForEach(store.approvals) { ApprovalCard(a: $0, compact: true) } }
                        .padding([.horizontal, .top], 16)
                }
                detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if let f = store.flash ?? store.lastError {
                    HStack {
                        Image(systemName: store.lastError == f ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        Text(f).lineLimit(2)
                        Spacer()
                        if store.lastError == f { Button("OK") { store.lastError = nil }.buttonStyle(.borderless) }
                    }
                    .font(.callout)
                    .foregroundStyle(store.lastError == f ? .red : .green)
                    .padding(10)
                    .background(.bar)
                }
            }
            .navigationTitle(section.rawValue)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { store.togglePause() } label: {
                        Label(store.paused ? "Riprendi" : "Ferma Claude", systemImage: store.paused ? "play.fill" : "stop.fill")
                            .labelStyle(.titleAndIcon)
                    }
                    .tint(store.paused ? .green : .red)
                    .help(store.paused ? "Riprendi Beam (\(HotKey.label))" : "Ferma subito ogni comando di Claude nel browser (\(HotKey.label), anche da un'altra app)")
                    .disabled(store.hubDown || store.oldHub != nil)
                }
            }
        }
    }

    var hubFooter: some View {
        HStack(spacing: 6) {
            Dot(color: store.hubDown ? .red : store.oldHub != nil ? .orange : (store.state?.connected == true || !store.managedProfiles.isEmpty ? .green : .yellow))
            Text(store.hubDown ? "Hub spento" : store.oldHub.map { "Hub v\($0) (vecchio)" } ?? "Hub v\(store.state?.version ?? "?")")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
    }

    @ViewBuilder var detail: some View {
        switch section {
        case .ask: ChatView()
        case .overview: OverviewView()
        case .profiles: ProfilesView()
        case .sessions: SessionsView()
        case .activity: ActivityView()
        case .credentials: CredentialsView()
        case .settings: SettingsView()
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
            Button("Riprendi") { store.setPause(false) }.buttonStyle(.borderedProminent).tint(.green)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.red.opacity(0.85))
    }
}

// MARK: Panoramica

struct OverviewView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if store.hubDown {
                    GroupBox {
                        HStack {
                            Image(systemName: "bolt.slash").foregroundStyle(.red)
                            Text("L'hub non risponde.")
                            Spacer()
                            Button("Avvia hub") { Task { await store.startOrReplaceHub() } }
                        }.padding(4)
                    }
                } else if let old = store.oldHub {
                    GroupBox {
                        HStack {
                            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                            Text("È acceso l'hub v\(old) (quello del plugin). Il pannello, i profili gestiti e le conferme vogliono la v\(Paths.bundledVersion ?? "?") dell'app. Le estensioni Chrome si ricollegano da sole.")
                            Spacer()
                            Button("Usa la v\(Paths.bundledVersion ?? "?")") { Task { await store.restartHub() } }
                                .buttonStyle(.borderedProminent)
                        }.padding(4)
                    }
                } else if store.versionMismatch, let s = store.state {
                    GroupBox {
                        HStack {
                            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                            Text("È acceso l'hub v\(s.version), l'app porta la v\(Paths.bundledVersion ?? "?"). I profili gestiti e le approvazioni vogliono quello dell'app.")
                            Spacer()
                            Button("Riavvia con la v\(Paths.bundledVersion ?? "?")") { Task { await store.restartHub() } }
                        }.padding(4)
                    }
                }

                if !store.approvals.isEmpty {
                    Text("In attesa di te").font(.title3.weight(.semibold))
                    ForEach(store.approvals) { ApprovalCard(a: $0) }
                }

                HStack(spacing: 12) {
                    if store.direct?.available == true && store.direct?.enabled != false {
                        stat("Chrome diretto", store.direct?.connected == true ? "collegato" : store.direct?.waiting == true ? "Consenti?" : "pronto",
                             "bolt.horizontal.circle", store.direct?.connected == true ? .green : .blue)
                    } else {
                        stat("Chrome collegati", "\(store.connectedProfiles.count)", "person.crop.circle.badge.checkmark", .green)
                    }
                    stat("Gestiti attivi", "\(store.managedProfiles.filter { $0.state != "off" }.count)/\(store.managedProfiles.count)", "cpu", .blue)
                    stat("Sessioni", "\(store.sessions.count)", "macwindow", .purple)
                    stat("Beam", store.paused ? "in pausa" : "attivo", store.paused ? "pause.circle" : "play.circle", store.paused ? .red : .green)
                    stat("Chiedi prima di salvare", store.guardOn ? "acceso" : "spento", "hand.raised", store.guardOn ? .orange : .secondary)
                }

                Text("Ultimi comandi").font(.title3.weight(.semibold))
                let recent = Array((store.state?.events ?? []).suffix(12).reversed())
                if recent.isEmpty {
                    Text("Nessun comando ancora. Quando Claude usa `beam`, lo vedi qui.").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) { ForEach(recent) { EventRow(e: $0, thumbs: true) } }
                }
            }
            .padding(20)
        }
    }

    func stat(_ title: String, _ value: String, _ icon: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).foregroundStyle(color)
            Text(value).font(.title2.weight(.semibold))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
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

// MARK: Sessioni

struct SessionsView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        Group {
            if store.sessions.isEmpty {
                ContentUnavailableView("Nessuna sessione aperta", systemImage: "macwindow",
                                       description: Text("Ogni chat di Claude che usa Beam ha la sua finestra: la trovi qui."))
            } else {
                List(store.sessions) { s in SessionLine(s: s) }
            }
        }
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

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @State private var loginItem = LoginItem.enabled

    var body: some View {
        Form {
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
                LabeledContent("Versione nell'app", value: Paths.bundledVersion ?? "—")
                HStack {
                    TextField("Percorso di node (vuoto = automatico)", text: $store.nodePath)
                        .onSubmit { store.saveConfig() }
                    Text(Paths.node(configured: store.nodePath) ?? "non trovato").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack {
                    Spacer()
                    Button("Riavvia hub") { Task { await store.startOrReplaceHub() } }
                }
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
    @ObservedObject var chat = ChatStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var quick = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Beam").font(.headline)
                Spacer()
                Dot(color: store.hubDown ? .red : store.oldHub != nil ? .orange : store.paused ? .red : .green)
                Text(store.hubDown ? "hub spento" : store.oldHub.map { "hub v\($0) vecchio" } ?? (store.paused ? "in pausa" : "v\(store.state?.version ?? "?")"))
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
            .tint(store.paused ? .green : .red)
            .controlSize(.large)
            .disabled(store.hubDown || store.oldHub != nil)

            ForEach(store.approvals) { ApprovalCard(a: $0, compact: true) }

            if let r = store.running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("\(r.op) \(r.what ?? "")").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(r.profile ?? "").foregroundStyle(.secondary)
                }.font(.caption)
            } else if let last = store.state?.events.last {
                HStack(alignment: .top, spacing: 8) {
                    if last.thumb == true { ThumbView(n: last.n, width: 96) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ultimo: \(last.op) \(last.what ?? "")").lineLimit(2).truncationMode(.middle)
                        Text([last.profile, timeFmt.string(from: last.date)].compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                }.font(.caption)
            }

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Chiedi a Claude").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    ProfileMenu(selection: $chat.profile).controlSize(.small)
                }
                HStack {
                    TextField("es. indicizza fractotum.com/shop su Search Console", text: $quick)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(sendQuick)
                    Button(action: sendQuick) { Image(systemName: "arrow.up.circle.fill").font(.title3) }
                        .buttonStyle(.borderless)
                        .disabled(quick.trimmingCharacters(in: .whitespaces).isEmpty || chat.running)
                }
                if chat.running {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(chat.status).lineLimit(1).truncationMode(.tail)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider()
            HStack {
                Button("Apri pannello") { showMain() }
                Spacer()
                Toggle("Conferme", isOn: $store.guardOn).toggleStyle(.switch).controlSize(.mini)
                    .onChange(of: store.guardOn) { _, _ in store.saveConfig() }
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.buttonStyle(.borderless).help("Esci (l'hub resta acceso)")
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    func showMain() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    func sendQuick() {
        let q = quick.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !chat.running else { return }
        quick = ""
        chat.send(q)
        store.section = .ask
        showMain()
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
                .frame(minWidth: 760, idealWidth: 960, minHeight: 480, idealHeight: 640)
                .onAppear { store.start() }
        }
        .defaultSize(width: 960, height: 640)

        MenuBarExtra {
            MenuPanel().environmentObject(store)
        } label: {
            Image(systemName: store.approvals.isEmpty ? (store.hubDown ? "bolt.horizontal.circle" : "bolt.horizontal.circle.fill")
                                                     : "exclamationmark.circle.fill")
        }
        .menuBarExtraStyle(.window)
    }
}
