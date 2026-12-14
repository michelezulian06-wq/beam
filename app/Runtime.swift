// Beam — come gira l'hub, come si aggiorna l'app, cosa resta scritto.
//
// L'hub: una copia del codice in ~/.beam/runtime/<build> (un aggiornamento
// dell'app non gli toglie i file da sotto i piedi) e launchd che lo tiene
// acceso: se si blocca riparte da solo. Il piano di launchd sta in ~/.beam,
// non in LaunchAgents: parte quando lo avvia Beam, non a ogni accesso al Mac.
// Il collegamento con Chrome lo tiene il relay (server/relay.js): riavviare
// l'hub non fa più chiedere «Consenti».
//
// L'aggiornamento: build.sh, se Beam è aperta, mette la nuova app in
// ~/.beam/update; Beam la installa da sola quando nessuna chat lavora.
//
// Il registro: ~/.beam/logs (hub.log, relay.log, app.log), e in Impostazioni
// «Esporta diagnostica» ne fa uno zip sulla Scrivania.

import SwiftUI
import AppKit

extension Paths {
    static var logs: URL { beamHome.appendingPathComponent("logs") }
    /// build.json che build.sh mette accanto alla copia di Beam: l'impronta del codice dell'hub
    static var bundledBuildInfo: [String: Any]? {
        guard let b = bundled, let d = try? Data(contentsOf: b.appendingPathComponent("build.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }
    static var bundledBuild: String? { bundledBuildInfo?["hub"] as? String }
    static var appBuild: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    }
}

// MARK: - Registro dell'app

enum AppLog {
    private static let q = DispatchQueue(label: "beam.applog")
    private static let max = 1_000_000

    static func write(_ s: String) {
        if Paths.dryRun { return }
        let line = ISO8601DateFormatter().string(from: Date()) + " " + s.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(2000) + "\n"
        q.async {
            let fm = FileManager.default
            let dir = Paths.logs
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent("app.log")
            if let size = (try? fm.attributesOfItem(atPath: f.path))?[.size] as? Int, size > max {
                let old = dir.appendingPathComponent("app.1.log")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: f, to: old)
            }
            if !fm.fileExists(atPath: f.path) { fm.createFile(atPath: f.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: f) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            }
        }
    }
}

// MARK: - L'hub sotto launchd

enum HubService {
    static let label = "it.farmerbit.beam.hub"
    static var plist: URL { Paths.beamHome.appendingPathComponent("hub.plist") }
    static var runtimeRoot: URL { Paths.beamHome.appendingPathComponent("runtime") }
    static var domain: String { "gui/\(getuid())" }

    /// copia la Beam dell'app in ~/.beam/runtime/<build> (una volta per build); server.js lì
    static func installRuntime() -> URL? {
        guard let src = Paths.bundled, let build = Paths.bundledBuild else { return Paths.server }
        let fm = FileManager.default
        let dest = runtimeRoot.appendingPathComponent(build)
        let server = dest.appendingPathComponent("server/server.js")
        if !fm.fileExists(atPath: server.path) {
            try? fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)
            let tmp = runtimeRoot.appendingPathComponent(".\(build)-\(getpid())")
            try? fm.removeItem(at: tmp)
            do {
                try fm.copyItem(at: src, to: tmp)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)
            } catch {
                AppLog.write("runtime: copia non riuscita (\(error.localizedDescription)), uso la copia nell'app")
                return Paths.server
            }
        }
        prune(keep: build)
        return server
    }

    /* le copie vecchie: restano le ultime tre (un hub vecchio può ancora girare da una) */
    static func prune(keep: String) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: runtimeRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = dirs.filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != keep }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da > db
            }
        for d in sorted.dropFirst(2) { try? fm.removeItem(at: d) }
    }

    /// avvia (o rimpiazza) l'hub sotto launchd; nil se è andata, altrimenti perché no
    static func start(node: String) -> String? {
        guard let server = installRuntime() else { return "Copia di Beam non trovata nell'app: ricompila con build.sh" }
        try? FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        let nodeDir = (node as NSString).deletingLastPathComponent
        let p: [String: Any] = [
            "Label": label,
            "ProgramArguments": [node, server.path],
            "EnvironmentVariables": ["PATH": "\(nodeDir):/usr/bin:/bin:/usr/sbin:/sbin"],
            "WorkingDirectory": Paths.beamHome.path,
            "RunAtLoad": true,
            /* riparte se si blocca; non se lo si ferma (uscita 0) */
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            "ProcessType": "Interactive",
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": Paths.logs.appendingPathComponent("hub-stderr.log").path
        ]
        do {
            let d = try PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0)
            try d.write(to: plist)
        } catch { return "Non riesco a scrivere \(plist.path): \(error.localizedDescription)" }
        stop()
        let r = Shell.run("/bin/launchctl", ["bootstrap", domain, plist.path])
        if r.code != 0 {
            AppLog.write("launchctl bootstrap: \(r.code) \(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
            /* senza launchd: come prima, staccato dall'app */
            Shell.run("/bin/zsh", ["-c", "nohup '\(node)' '\(server.path)' >/dev/null 2>>'\(Paths.logs.path)/hub-stderr.log' &"])
        } else {
            AppLog.write("hub avviato con launchd da \(server.path)")
        }
        return nil
    }

    /// toglie il servizio (l'hub che launchd tiene acceso si ferma)
    static func stop() {
        Shell.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
    }

    static var loaded: Bool { Shell.run("/bin/launchctl", ["print", "\(domain)/\(label)"]).code == 0 }
}

// MARK: - Aggiornamento quando le chat sono ferme

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    /// la versione pronta da installare, es. "1.14.13 (202612141530)"
    @Published var ready: String?
    private var quietSince: Date?
    private var applying = false

    static var staged: URL { Paths.beamHome.appendingPathComponent("update/Beam.app") }

    func check() {
        guard !Paths.dryRun, !applying else { return }
        let info = Self.staged.appendingPathComponent("Contents/Info.plist")
        guard let d = try? Data(contentsOf: info),
              let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else {
            if ready != nil { ready = nil }
            return
        }
        let v = "\(p["CFBundleShortVersionString"] as? String ?? "?") (\(p["CFBundleVersion"] as? String ?? "?"))"
        if ready != v { ready = v; AppLog.write("aggiornamento pronto: \(v)") }
        if quiet {
            if quietSince == nil { quietSince = Date() }
            if Date().timeIntervalSince(quietSince!) > 15 { apply() }
        } else {
            quietSince = nil
        }
    }

    /// niente da perdere: nessuna risposta in corso, niente scritto e non mandato, nessuna conferma in attesa,
    /// e la persona non sta usando Beam proprio adesso
    var quiet: Bool {
        let chatsIdle = Chats.shared.list.allSatisfy {
            !$0.running && $0.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.attachments.isEmpty
        }
        let hubIdle = Store.shared.approvals.isEmpty
            && !(Store.shared.state?.events.contains { $0.status == "running" || $0.status == "waiting" } ?? false)
        let idle = [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        let away = !NSApp.isActive || idle > 60
        return chatsIdle && hubIdle && away
    }

    /// chiude Beam, mette la nuova al suo posto e la riapre
    func apply() {
        guard !applying else { return }
        applying = true
        AppLog.write("installo l'aggiornamento \(ready ?? "?")")
        let app = Bundle.main.bundlePath
        let script = Paths.beamHome.appendingPathComponent("update/apply.sh")
        let s = """
        #!/bin/zsh
        # scritto da Beam: aspetta che l'app si chiuda, mette la nuova al suo posto, la riapre
        PID=$1; APP=$2; NEW=$3
        for i in {1..150}; do kill -0 $PID 2>/dev/null || break; sleep 0.1; done
        kill -9 $PID 2>/dev/null
        if [ -d "$NEW" ]; then
          rm -rf "$APP.old"
          mv "$APP" "$APP.old" 2>/dev/null
          if mv "$NEW" "$APP"; then rm -rf "$APP.old"; else mv "$APP.old" "$APP"; fi
        fi
        open "$APP"
        """
        do { try s.write(to: script, atomically: true, encoding: .utf8) } catch { applying = false; return }
        Shell.run("/bin/zsh", ["-c", "nohup /bin/zsh '\(script.path)' \(getpid()) '\(app)' '\(Self.staged.path)' >/dev/null 2>&1 &"])
        NSApp.terminate(nil)
    }
}

// MARK: - Diagnostica

enum Diagnostics {
    /// uno zip sulla Scrivania: registri, versioni, stato dell'hub e di Chrome. Niente password né chat.
    @MainActor
    static func export() -> URL? {
        let fm = FileManager.default
        let stamp: String = { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmm"; return f.string(from: Date()) }()
        let name = "Beam-diagnostica-\(stamp)"
        let tmp = fm.temporaryDirectory.appendingPathComponent(name)
        try? fm.removeItem(at: tmp)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        if let logs = try? fm.contentsOfDirectory(at: Paths.logs, includingPropertiesForKeys: nil) {
            for f in logs where f.pathExtension == "log" { try? fm.copyItem(at: f, to: tmp.appendingPathComponent(f.lastPathComponent)) }
        }
        if fm.fileExists(atPath: Paths.config.path) { try? fm.copyItem(at: Paths.config, to: tmp.appendingPathComponent("config.json")) }

        let s = Store.shared
        var lines: [String] = []
        let os = ProcessInfo.processInfo.operatingSystemVersion
        lines.append("Beam app \(Paths.bundledVersion ?? "?") build \(Paths.appBuild) · hub nell'app \(Paths.bundledBuild ?? "?")")
        lines.append("macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        if let st = s.state {
            lines.append("hub acceso: v\(st.version) build \(st.build ?? "?") pid \(st.pid) porta \(st.port)")
            if let d = st.direct { lines.append("Chrome diretto: \(d)") }
            lines.append("conferme in attesa: \(st.approvals.count) · eventi: \(st.events.count)")
            let errs = st.events.filter { $0.status == "error" }.suffix(30)
            if !errs.isEmpty {
                lines.append("\nultimi errori:")
                for e in errs { lines.append("  \(e.op) [\(e.session)] \(e.what ?? "") → \(e.error ?? "")") }
            }
        } else {
            lines.append(s.hubDown ? "hub spento" : "hub vecchio: \(s.oldHub ?? "?")")
        }
        if let e = s.lastError { lines.append("ultimo errore nell'app: \(e)") }
        lines.append("servizio launchd caricato: \(HubService.loaded ? "sì" : "no")")
        let node = Paths.node(configured: s.nodePath) ?? "non trovato"
        lines.append("node: \(node) \(Shell.run(node, ["-v"]).out.trimmingCharacters(in: .whitespacesAndNewlines))")
        let claude = Shell.run("/bin/zsh", ["-c", "claude --version"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("claude: \(claude.isEmpty ? "non trovato" : claude)")
        lines.append("chat aperte: \(Chats.shared.list.count) · in corso: \(Chats.shared.list.filter { $0.running }.count)")
        lines.append("aggiornamento pronto: \(Updater.shared.ready ?? "no")")
        try? lines.joined(separator: "\n").write(to: tmp.appendingPathComponent("riepilogo.txt"), atomically: true, encoding: .utf8)

        let desktop = fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/\(name).zip")
        try? fm.removeItem(at: desktop)
        let r = Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", tmp.path, desktop.path])
        try? fm.removeItem(at: tmp)
        return r.code == 0 ? desktop : nil
    }
}
