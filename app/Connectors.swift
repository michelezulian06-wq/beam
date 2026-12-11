// Beam — i connettori di Claude Code su questo Mac.
//
// L'elenco viene da `claude mcp list` (claude.ai, plugin, locali). Spegnere un
// connettore lo scrive in ~/.claude/settings.json, in "deniedMcpServers": vale
// per ogni Claude Code aperto da questo Mac (chat di Beam e Terminale) e non
// tocca l'account: su claude.ai e sugli altri dispositivi resta collegato.
// Ogni connettore acceso porta a Claude, a ogni messaggio, i suoi strumenti e
// le sue istruzioni: quelli che non usi costano contesto per niente.

import SwiftUI
import AppKit

@MainActor
final class Connectors: ObservableObject {
    static let shared = Connectors()

    struct Row: Identifiable, Hashable {
        var name: String
        var detail: String
        var status: String      // collegato, da autorizzare, non raggiungibile, …
        var id: String { name }
        var kind: String {
            if name.hasPrefix("claude.ai ") { return "claude.ai" }
            if name.hasPrefix("plugin:") { return "plugin" }
            return "su questo Mac"
        }
        var label: String {
            if name.hasPrefix("claude.ai ") { return String(name.dropFirst(10)) }
            if name.hasPrefix("plugin:") { return name.split(separator: ":").last.map(String.init) ?? name }
            return name
        }
        /* Beam non si spegne da qui: senza, le chat di Beam non vedono il browser */
        var locked: Bool { name == "plugin:beam-chrome:beam" }
    }

    /// l'ultimo elenco, salvato: la pagina si apre subito e si aggiorna in sottofondo
    @Published var rows: [Row] = (UserDefaults.standard.array(forKey: "connectorRows") as? [[String]] ?? [])
        .compactMap { $0.count == 3 ? Row(name: $0[0], detail: $0[1], status: $0[2]) : nil }
    @Published var denied: Set<String> = []
    @Published var loading = false
    @Published var error: String?
    /// strumenti per connettore, contati all'avvio di una chat (dall'evento init)
    @Published var tools: [String: Int] = UserDefaults.standard.dictionary(forKey: "connectorTools") as? [String: Int] ?? [:]
    /// cambia a ogni modifica: le chat accese si riavviano con le impostazioni nuove
    @Published var epoch = 0

    nonisolated static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        error = nil
        denied = Connectors.readDenied()
        Task.detached {
            let r = Shell.run("/bin/zsh", ["-lc", "cd ~ && claude mcp list"])   // dalla cartella Inizio: quella fidata, senza i server di un progetto
            let parsed = Connectors.parse(r.out)
            await MainActor.run {
                self.loading = false
                if parsed.isEmpty && r.code != 0 {
                    self.error = "«claude mcp list» non ha risposto: " + (r.err.isEmpty ? "codice \(r.code)" : r.err)
                }
                var rows = parsed
                /* quelli spenti qui non compaiono più nell'elenco di Claude Code */
                for d in self.denied where !rows.contains(where: { $0.name == d }) {
                    rows.append(Row(name: d, detail: "", status: "spento su questo Mac"))
                }
                if !parsed.isEmpty {
                    self.rows = rows
                    UserDefaults.standard.set(parsed.map { [$0.name, $0.detail, $0.status] }, forKey: "connectorRows")
                } else if self.rows.isEmpty { self.rows = rows }
            }
        }
    }

    /* «claude.ai Magnific: https://mcp.magnific.com - ✔ Connected» */
    nonisolated static func parse(_ out: String) -> [Row] {
        var rows: [Row] = []
        for line in out.split(separator: "\n").map(String.init) {
            guard let colon = line.range(of: ": "), let dash = line.range(of: " - ", options: .backwards),
                  colon.upperBound <= dash.lowerBound else { continue }
            let name = String(line[..<colon.lowerBound]).trimmingCharacters(in: .whitespaces)
            let detail = String(line[colon.upperBound..<dash.lowerBound])
            let raw = String(line[dash.upperBound...]).lowercased()
            let status = raw.contains("connected") && !raw.contains("not") ? "collegato"
                : raw.contains("auth") ? "da autorizzare"
                : raw.contains("pending") ? "in attesa"
                : raw.contains("not checked") ? "non controllato"
                : "non raggiungibile"
            rows.append(Row(name: name, detail: detail, status: status))
        }
        return rows
    }

    nonisolated static func readDenied() -> Set<String> {
        guard let d = try? Data(contentsOf: settingsURL),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = j["deniedMcpServers"] as? [[String: Any]] else { return [] }
        return Set(list.compactMap { $0["serverName"] as? String })
    }

    /* acceso/spento su questo Mac: le altre impostazioni di Claude Code restano come sono */
    func set(_ name: String, on: Bool) {
        /* un link (dotfiles) si scrive dove punta, senza sostituirlo con un file */
        let url = Connectors.settingsURL.resolvingSymlinksInPath()
        var j: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path) {
            /* c'è ma non si legge (permessi, JSON rotto): meglio non toccarlo che riscriverlo da zero */
            guard let d = try? Data(contentsOf: url),
                  let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                error = "Non riesco a leggere ~/.claude/settings.json: non lo tocco."
                return
            }
            j = parsed
            /* la prima volta, una copia di com'era */
            let backup = Paths.beamHome.appendingPathComponent("backup/claude-settings-prima-dei-connettori.json")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? d.write(to: backup)
            }
        }
        var list = (j["deniedMcpServers"] as? [[String: Any]]) ?? []
        list.removeAll { ($0["serverName"] as? String) == name }
        if !on { list.append(["serverName": name]) }
        if list.isEmpty { j.removeValue(forKey: "deniedMcpServers") } else { j["deniedMcpServers"] = list }
        guard let out = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return }
        do { try out.write(to: url, options: .atomic) } catch {
            self.error = "Non riesco a scrivere ~/.claude/settings.json: \(error.localizedDescription)"
            return
        }
        denied = Connectors.readDenied()
        epoch += 1
        /* le chat ferme ripartono subito con i connettori nuovi; quelle al lavoro dopo la risposta */
        Chats.shared.applyConnectors()
    }

    /* dall'evento init di una chat: quanti strumenti porta ogni connettore */
    func noteTools(_ names: [String]) {
        var count: [String: Int] = [:]
        for n in names where n.hasPrefix("mcp__") {
            let parts = n.components(separatedBy: "__")
            if parts.count >= 3 { count[parts[1], default: 0] += 1 }
        }
        guard !count.isEmpty else { return }
        tools.merge(count) { _, new in new }
        UserDefaults.standard.set(tools, forKey: "connectorTools")
    }

    /* il nome del connettore come compare nei nomi degli strumenti: mcp__claude_ai_Magnific__… */
    func toolCount(_ name: String) -> Int? {
        let key = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return tools[key]
    }
}

struct ConnectorsView: View {
    @ObservedObject var c = Connectors.shared

    var body: some View {
        Form {
            if let e = c.error {
                Text(e).foregroundStyle(BeamTheme.stop).font(.callout)
            }
            SwiftUI.Section {
                if c.rows.isEmpty {
                    HStack(spacing: 8) {
                        if c.loading { ProgressView().controlSize(.small) }
                        Text(c.loading ? "Chiedo a Claude Code quali connettori ha (controlla ognuno: fino a mezzo minuto)…" : "Nessun connettore.")
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(sorted) { r in row(r) }
            } header: {
                HStack {
                    Text("Connettori di Claude su questo Mac")
                    Spacer()
                    if c.loading && !c.rows.isEmpty { ProgressView().controlSize(.small) }
                    Button { c.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).disabled(c.loading).help("Aggiorna l'elenco")
                }
            } footer: {
                Text("Spento vale solo su questo Mac, per le chat di Beam e per Claude nel Terminale: su claude.ai e sugli altri dispositivi resta collegato. Ogni connettore acceso porta a Claude i suoi strumenti a ogni messaggio: spegni quelli che non usi. Le chat di Beam lo applicano al messaggio dopo; nel Terminale serve riaprire claude.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { c.refresh() }
    }

    var sorted: [Connectors.Row] {
        c.rows.sorted { a, b in
            let ta = c.toolCount(a.name) ?? -1, tb = c.toolCount(b.name) ?? -1
            return ta != tb ? ta > tb : a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
    }

    func row(_ r: Connectors.Row) -> some View {
        let on = !c.denied.contains(r.name)
        return HStack(spacing: 10) {
            Image(systemName: r.kind == "claude.ai" ? "cloud" : r.kind == "plugin" ? "puzzlepiece.extension" : "desktopcomputer")
                .foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(r.label).fontWeight(.medium)
                    Text(r.kind).font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Text(line(r, on: on)).font(.caption).foregroundStyle(r.status == "collegato" || !on ? .secondary : BeamTheme.wait)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if r.locked {
                Text("serve a Beam").font(.caption).foregroundStyle(.tertiary)
            } else {
                Toggle(r.label, isOn: Binding(get: { on }, set: { c.set(r.name, on: $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
        }
        .opacity(on ? 1 : 0.6)
        .help(r.detail)
    }

    func line(_ r: Connectors.Row, on: Bool) -> String {
        if !on { return "spento su questo Mac" }
        var bits = [r.status]
        if let n = c.toolCount(r.name) { bits.append(n == 1 ? "1 strumento" : "\(n) strumenti") }
        return bits.joined(separator: " · ")
    }
}
