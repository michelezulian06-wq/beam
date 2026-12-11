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
import ImageIO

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

    init(kind: Kind, text: String, detail: String? = nil, ok: Bool = true, toolId: String? = nil,
         tool: String? = nil, arg: String? = nil, done: Bool = false, images: [String]? = nil) {
        self.kind = kind; self.text = text; self.detail = detail; self.ok = ok; self.toolId = toolId
        self.tool = tool; self.arg = arg; self.done = done; self.images = images
    }

    /* tollerante: un campo nuovo o mancante non fa perdere la cronologia */
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .info
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        detail = try? c.decodeIfPresent(String.self, forKey: .detail)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? true
        toolId = try? c.decodeIfPresent(String.self, forKey: .toolId)
        tool = try? c.decodeIfPresent(String.self, forKey: .tool)
        arg = try? c.decodeIfPresent(String.self, forKey: .arg)
        done = (try? c.decode(Bool.self, forKey: .done)) ?? true
        images = try? c.decodeIfPresent([String].self, forKey: .images)
    }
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
    /// la cartella da cui parte Claude: le conversazioni si ritrovano solo da lì (--resume)
    @Published var cwd: String
    @Published var projectId: UUID? { didSet { Chats.shared.objectWillChange.send() } }
    /// "" = come nel Terminale (le impostazioni di Claude Code)
    @Published var model = ""
    @Published var effort = ""
    /// il modello che ha risposto davvero (dall'avvio di claude)
    @Published var modelUsed: String?
    @Published var contextUsed: Int?
    @Published var contextWindow: Int?
    /// l'ultima volta che Beam ha letto o scritto la conversazione (per i messaggi arrivati dal Terminale)
    var syncedAt: Date?

    private var streamed: [UUID] = []

    private var lastPrompt = ""
    private var retriedResume = false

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
        cwd = ChatSession.workDir
    }

    /* come aprire claude dal Terminale: la cartella Inizio, con la tua memoria e i tuoi CLAUDE.md */
    static var workDir: String { FileManager.default.homeDirectoryForCurrentUser.path }
    static var scratchDir: String { Paths.beamHome.appendingPathComponent("lavoro").path }
    var cwdName: String {
        cwd == ChatSession.workDir ? "Inizio" : URL(fileURLWithPath: cwd).lastPathComponent
    }

    struct Saved: Codable {
        var id: UUID, title: String, items: [ChatItem], profile: String
        var claudeSession: String?, beamSession: String, updated: Date
        var cwd: String?
        var projectId: UUID?
        var model: String?
        var effort: String?
        var contextUsed: Int?
        var contextWindow: Int?
        var syncedAt: Date?
    }

    init(_ s: Saved) {
        id = s.id; title = s.title; profile = s.profile
        claudeSession = s.claudeSession; beamSession = s.beamSession; updated = s.updated
        /* le chat di prima della 1.14.1 partivano dalla cartella Inizio */
        cwd = s.cwd ?? ChatSession.workDir
        projectId = s.projectId
        model = s.model ?? ""
        effort = s.effort ?? ""
        contextUsed = s.contextUsed
        contextWindow = s.contextWindow
        syncedAt = s.syncedAt
        /* una risposta interrotta dalla chiusura dell'app non è più in corso */
        items = s.items.map { var i = $0; i.done = true; return i }
    }

    var saved: Saved { Saved(id: id, title: title, items: items, profile: profile, claudeSession: claudeSession, beamSession: beamSession, updated: updated, cwd: cwd,
                             projectId: projectId, model: model.isEmpty ? nil : model, effort: effort.isEmpty ? nil : effort,
                             contextUsed: contextUsed, contextWindow: contextWindow, syncedAt: syncedAt) }
    var project: Project? { projectId.flatMap { Projects.shared.get($0) } }

    var store: Store { Store.shared }
    var target: BeamProfile? { store.profile(profile) ?? (profile.isEmpty ? store.defaultTarget : nil) }
    var isEmpty: Bool { items.isEmpty }
    var waitingApproval: Bool { store.approvals.contains { $0.session == beamSession } }
    var window: SessionRow? { store.sessions.first { $0.session == beamSession } }
    var lastAnswer: String? { items.last { $0.kind == .assistant }?.text }

    // MARK: invio

    func send(_ raw: String, images: [String] = []) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return }
        if profile.isEmpty || store.profile(profile) == nil, let d = store.defaultTarget { profile = d.beamName }
        let pics = images.filter(Attach.isImage), other = images.filter { !Attach.isImage($0) }
        if items.isEmpty {
            title = ChatSession.titleFrom(!text.isEmpty ? text
                : pics.isEmpty ? other.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
                : pics.count == 1 ? "Immagine di riferimento" : "\(pics.count) immagini di riferimento")
        }
        items.append(ChatItem(kind: .user, text: text, images: images.isEmpty ? nil : images))
        var prompt = text.isEmpty ? (pics.isEmpty ? "Guarda questi file." : "Guarda le immagini che ti ho allegato.") : text
        if !pics.isEmpty {
            prompt += "\n\n[" + (pics.count == 1 ? "Ti ho allegato un'immagine" : "Ti ho allegato \(pics.count) immagini") +
                " come riferimento: " + pics.joined(separator: ", ") + ". Guardale con Read prima di rispondere.]"
        }
        if !other.isEmpty { prompt += "\n\n" + other.map { Attach.quoted($0) }.joined(separator: " ") }
        /* la prima volta: cosa è già stato fatto nel progetto */
        if items.filter({ $0.kind == .user }).count == 1, let note = Diary.shared.note(for: project) { prompt += "\n\n" + note }
        /* quello che la persona ha indicato con ⌥clic adesso */
        let picks = store.picks
        if !picks.isEmpty {
            prompt += "\n\n[Indicati con ⌥clic nel suo Chrome: " +
                picks.map { "\($0.n). \($0.what) su \($0.host)" }.joined(separator: "; ") + "]"
        }
        updated = Date()
        lastPrompt = prompt
        retriedResume = false
        deliver(prompt)
        Chats.shared.save()
    }

    /* mentre Claude lavora il messaggio gli arriva al passo dopo, come nel Terminale */
    private func deliver(_ prompt: String) {
        /* dopo Ferma il processo può ancora chiudersi: il messaggio parte appena è fermo */
        if running && stopped {
            afterStop.append(prompt)
            status = "Lo manda appena si è fermato"
            return
        }
        if running, proc?.isRunning == true {
            write(prompt)
            status = "Ha ricevuto il tuo messaggio"
            return
        }
        guard ensureProcess() else { return }
        beginTurn()
        write(prompt)
    }

    private var afterStop: [String] = []
    /// il «result» ha detto che restano turni in coda (un messaggio arrivato mentre finiva)
    private var expectMore = false
    /// l'ultima volta che il processo è morto senza che lavorasse (avvio fallito)
    private var idleDeath: Date?

    private func beginTurn() {
        gotResult = false
        stopped = false
        streamed = []
        status = "Legge la richiesta"
        running = true
    }

    /* /compact, come nel Terminale: riassume la conversazione e libera il contesto */
    func compact() {
        guard !running, claudeSession != nil else { return }
        items.append(ChatItem(kind: .info, text: "Compatta la conversazione…"))
        lastPrompt = "/compact"
        retriedResume = true
        deliver("/compact")
    }

    /* manda di nuovo l'ultimo messaggio (dopo un errore) */
    func retry() {
        guard !running, items.contains(where: { $0.kind == .user }) else { return }
        items.removeAll { $0.kind == .error }
        /* i messaggi rimasti senza risposta si rimandano così come sono, non come copie */
        let from = (items.lastIndex { $0.kind == .assistant || $0.kind == .tool }).map { $0 + 1 } ?? 0
        let waiting = items[from...].filter { $0.kind == .user }
        guard !waiting.isEmpty else {
            if let last = items.last(where: { $0.kind == .user }) { send(last.text, images: last.images ?? []) }
            return
        }
        var texts: [String] = [], pics: [String] = []
        for w in waiting {
            if !texts.contains(w.text) { texts.append(w.text) }
            for p in w.images ?? [] where !pics.contains(p) { pics.append(p) }
        }
        items.removeSubrange(from...)
        send(texts.joined(separator: "\n\n"), images: pics)
    }

    /* senza nemmeno passare dal controllo della modalità auto: Beam, leggere,
       cercare, le skill e i comandi che guardano soltanto. Il resto lo decide
       la modalità auto; quello che resta da chiedere arriva a te nella chat (beam_permit) */
    static let allowed = (["mcp__plugin_beam-chrome_beam", "Read", "Glob", "Grep", "LS", "WebFetch", "WebSearch",
                           "Skill", "TodoWrite", "Task", "Agent", "NotebookRead",
                           "Write(~/.beam/lavoro/**)", "Edit(~/.beam/lavoro/**)"] +
        ["beam", "grep", "rg", "head", "tail", "sort", "uniq", "wc", "cat", "ls", "jq", "cut", "tr", "echo", "file", "find",
         "stat", "du", "df", "pwd", "which", "tree", "diff", "date", "git status", "git log", "git diff", "git show", "git branch",
         "mkdir", "touch", "cp", "mdls", "plutil"].map { "Bash(\($0):*)" })
        .joined(separator: ",")

    /* Ferma: Claude interrompe il passo in corso, il processo resta acceso */
    func stop() {
        /* le sue richieste di permesso in sospeso non servono più */
        for a in store.approvals where a.session == beamSession && a.isTool { store.approve(a, false) }
        guard running else { return }
        stopped = true
        control(["subtype": "interrupt"])
        let me = launchId
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.launchId == me, self.running, self.stopped else { return }
                self.proc?.terminate()
            }
        }
    }

    nonisolated static func titleFrom(_ t: String) -> String {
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

    /* i siti con un accesso nel Portachiavi: Claude entra da solo, senza vedere la password */
    private func loginNote(_ sites: [String]) -> String {
        let creds = store.credentials
        let with = sites.filter { site in creds.contains { site == $0.host || site.hasSuffix("." + $0.host) } }
        guard !with.isEmpty else { return "" }
        return " Per " + with.joined(separator: ", ") + " c'è un accesso salvato nel Portachiavi: se trovi la pagina di login, " +
            "entra con beam_command [\"login\", \"--submit\"] (scrive utente e password nella pagina; tu non li vedi) invece di chiedere alla persona."
    }

    private func systemNote() -> String {
        let name = target?.name ?? profile
        let pointed = "Se la persona dice «questo» o «qui», parla della scheda che ha davanti nel suo Chrome, o degli elementi " +
            "che ha indicato con ⌥clic (te li elenca il messaggio, tra parentesi quadre): chiama beam_here per primo, " +
            "lavori nella sua scheda e hai selettore, stile, html e dati WordPress."
        let mode: String
        switch store.workMode {
        case "visual": mode = "La persona vuole le modifiche in modo visivo: nella pagina o nell'editor del sito, passo per passo, niente chiamate API."
        case "background": mode = "La persona vuole le modifiche dietro le quinte: tramite l'API del sito con beam_fetch (WordPress REST: GET ?context=edit, modifica content.raw, POST), senza aprire editor; poi ricarica la sua scheda perché veda il risultato."
        default: mode = "Per i contenuti WordPress preferisci beam_fetch con la REST API (più veloce, nessun editor da aprire), poi ricarica la scheda; altrimenti lavora nella pagina."
        }
        let others = store.targets.filter { $0.beamName != profile && store.access[$0.policyKey ?? ""] != "block" }
            .compactMap { p -> String? in
                let n = store.note(of: p)
                return n.isEmpty ? nil : "«\(p.name)» (profile: \"\(p.beamName)\"): \(n)"
            }
        let myNote = target.map { store.note(of: $0) } ?? ""
        var projectNote = ""
        if let pr = project {
            projectNote = "Questa chat è nel progetto «\(pr.name)»" +
                (pr.folder.map { " (cartella \($0))" } ?? "") +
                (pr.sites.isEmpty ? "" : "; i suoi siti: " + pr.sites.joined(separator: ", ")) + "." +
                loginNote(pr.sites) +
                (pr.notes.isEmpty ? "" : " Note del progetto, da rispettare: " + pr.notes.replacingOccurrences(of: "\n", with: " "))
        }
        let profilesNote = (myNote.isEmpty ? "" : "Il profilo «\(name)» serve a: \(myNote). ") +
            (others.isEmpty ? "" : "Gli altri profili, se il compito riguarda chiaramente uno di loro (dillo quando cambi): " + others.joined(separator: "; ") + ".")
        return """
        Stai rispondendo dall'app Beam per Mac: chi scrive vede le tue risposte di testo; i passi nel browser \
        compaiono raccolti in un riquadro. Rispondi in italiano, breve e concreto; usa elenchi solo se servono.
        Per il browser usa Beam nel profilo Chrome «\(name)»: passa profile: "\(profile)" alla prima \
        beam_open (con la CLI: --profile "\(profile)"), salvo che la persona chieda un altro profilo. \
        La finestra di questa chat è la sessione Beam "\(beamSession)".
        \(profilesNote)
        \(projectNote)
        Quando la persona ti chiede di modificare, salvare o aggiornare qualcosa, quella richiesta è già il consenso: \
        fallo e salva, senza chiedere di nuovo, e poi di' cosa hai fatto. Chiedi prima (nella risposta, la persona \
        risponde col messaggio dopo) solo per le cose importanti che non ha chiesto in modo esplicito: eliminare, \
        pubblicare qualcosa di nuovo, mandare email o moduli ad altri, pagare, modifiche in massa, o quando la richiesta \
        è ambigua. Premere bottoni, aprire menu, provare, leggere: fallo e basta.
        \(pointed)
        \(mode)
        Parti dalla cartella \(cwd == ChatSession.workDir ? "Inizio della persona, come quando apre claude dal Terminale" : cwd): \
        hai i suoi file, la sua memoria e i suoi strumenti. I percorsi tra virgolette nel messaggio sono file o cartelle \
        che ha trascinato nella chat. Per i file temporanei (es. il contenuto di una pagina da modificare: beam_fetch out) usa ~/.beam/lavoro.
        Per i comandi beam senza uno strumento proprio (html, hover, outline, info…) usa beam_command, non Bash: \
        BEAM_SESSION e BEAM_PROFILE sono già impostati, non serve export. Se un'azione rischiosa viene chiesta alla persona \
        e lei rifiuta, non riprovare.
        """
    }

    // MARK: processo (uno per chat, acceso finché serve)

    /// gli argomenti di avvio, senza --resume: se cambiano, il processo si riavvia
    private func launchArgs() -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages",
                    "--allowedTools", ChatSession.allowed,
                    /* come nel tuo Terminale: le cose sicure le fa da solo, le rischiose le chiede */
                    "--permission-mode", "auto",
                    "--permission-prompt-tool", "mcp__plugin_beam-chrome_beam__beam_permit",
                    "--append-system-prompt", systemNote()]
        if !model.isEmpty { args += ["--model", model] }
        if !effort.isEmpty { args += ["--effort", effort] }
        /* file e cartelle indicati fuori dalla cartella di lavoro */
        let outside = Set(items.flatMap { $0.images ?? [] }.compactMap { p -> String? in
            guard !p.hasPrefix(cwd + "/"), !p.hasPrefix(Attach.dir.path) else { return nil }
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: p, isDirectory: &dir) ? (dir.boolValue ? p : (p as NSString).deletingLastPathComponent) : nil
        })
        if !outside.isEmpty { args += ["--add-dir"] + outside.sorted() }
        return args
    }

    private var procKey = ""
    /// l'ultima volta che la chat è stata usata: le chat ferme da un po' spengono il processo
    var lastUsed = Date.distantPast
    var isWarm: Bool { proc?.isRunning == true }

    /* acceso e pronto: Claude Code impiega ~2 s ad avviarsi e collegare gli strumenti,
       così li spende mentre scrivi, non dopo */
    @discardableResult
    func ensureProcess() -> Bool {
        lastUsed = Date()
        let args = launchArgs()
        /* epoch: un connettore acceso o spento in Beam riavvia il processo */
        let key = ([cwd, profile, String(Connectors.shared.epoch)] + args).joined(separator: "\u{1}")
        if let p = proc, p.isRunning {
            if procKey == key || running { return true }
            closeProcess()
        }
        launch(args, key: key)
        return proc != nil
    }

    func prewarm() {
        guard !running, ProcessInfo.processInfo.environment["BEAM_SHOT"] == nil else { return }
        /* un avvio appena fallito non si riprova a ogni tasto premuto */
        if let d = idleDeath, Date().timeIntervalSince(d) < 15 { return }
        ensureProcess()
        Chats.shared.trimWarm()
    }

    /* spegne il processo (chat chiusa, ferma da tempo, Terminale, uscita) */
    /* `now`: all'uscita dall'app, dove un attesa non arriverebbe mai: si chiude subito */
    func closeProcess(now: Bool = false) {
        guard let p = proc else { return }
        let wasRunning = running
        launchId += 1
        proc = nil
        let h = stdin
        stdin = nil
        if running { finishTurn(stoppedByExit: true) }
        if now { p.terminate(); return }
        /* prima le scritture in coda (l'interruzione di Ferma), poi la chiusura */
        writeQueue.async { try? h?.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + (wasRunning ? 0.5 : 2)) { if p.isRunning { p.terminate() } }
    }

    private var stdin: FileHandle?
    private let writeQueue = DispatchQueue(label: "beam.chat.stdin")

    private func write(_ text: String) {
        let msg: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
        send(json: msg)
    }

    private func control(_ request: [String: Any]) {
        send(json: ["type": "control_request", "request_id": "beam-" + UUID().uuidString.prefix(8).lowercased(), "request": request])
    }

    private func send(json: [String: Any]) {
        guard let h = stdin, var d = try? JSONSerialization.data(withJSONObject: json) else { return }
        d.append(0x0A)
        writeQueue.async { try? h.write(contentsOf: d) }
    }

    private func launch(_ args: [String], key: String) {
        try? FileManager.default.createDirectory(atPath: ChatSession.scratchDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        /* una shell di login, così `claude` si trova come nel Terminale */
        p.arguments = ["-lc", "exec claude \"$@\"", "claude"] + args + (claudeSession.map { ["--resume", $0] } ?? [])
        p.environment = env
        /* dalla cartella Inizio macOS può chiedere a Beam l'accesso a Foto, Musica,
           Documenti…: con l'Accesso completo al disco (DiskAccess) non chiede più */
        p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: cwd) ? cwd : ChatSession.workDir)
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        buffer = Data()
        stderr = ""
        launchId += 1
        let me = launchId
        outEOF = false
        exitCode = nil
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.launchId == me else { return }
                    if d.isEmpty { self.outEOF = true; self.maybeExited() } else { self.take(d) }
                }
            }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.launchId == me else { return }
                    self.stderr += String(decoding: d, as: UTF8.self)
                    if self.stderr.count > 20000 { self.stderr = String(self.stderr.suffix(8000)) }
                }
            }
        }
        p.terminationHandler = { [weak self] pr in
            let code = pr.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.launchId == me else { return }
                    self.exitCode = code
                    self.maybeExited()
                    /* un processo figlio che tiene aperto l'output non deve bloccare la chat */
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        MainActor.assumeIsolated {
                            guard self.launchId == me, self.proc != nil else { return }
                            self.outEOF = true
                            self.maybeExited()
                        }
                    }
                }
            }
        }
        do {
            try p.run()
            proc = p
            procKey = key
            stdin = inp.fileHandleForWriting
        } catch {
            items.append(ChatItem(kind: .error, text: "Non riesco ad avviare Claude: \(error.localizedDescription)"))
        }
    }

    private var launchId = 0
    private var outEOF = false
    private var exitCode: Int32?

    /* il processo è uscito: se stava rispondendo, la risposta finisce qui */
    private func maybeExited() {
        guard proc != nil, outEOF, let code = exitCode else { return }
        if !buffer.isEmpty { line(String(decoding: buffer, as: UTF8.self)); buffer = Data() }
        proc = nil
        stdin = nil
        guard running else {
            idleDeath = Date()
            /* acceso in anticipo su una conversazione che non c'è più: la prossima volta si parte da capo */
            if claudeSession != nil && stderr.contains("No conversation found") {
                claudeSession = nil
                items.append(ChatItem(kind: .info, text: "La conversazione di prima non si trova più: Claude riparte senza ricordare i messaggi precedenti"))
                idleDeath = nil
            }
            return
        }
        /* la conversazione da riprendere non c'è più: si riparte, una volta */
        if !gotResult && !stopped && claudeSession != nil && !retriedResume && stderr.contains("No conversation found") {
            retriedResume = true
            claudeSession = nil
            cwd = ChatSession.workDir
            items.append(ChatItem(kind: .info, text: "La conversazione di prima non si trova più: Claude riparte senza ricordare i messaggi precedenti"))
            running = false
            deliver(lastPrompt)
            return
        }
        if !stopped {
            if code == 127 || stderr.contains("command not found") {
                items.append(ChatItem(kind: .error, text: "Claude Code non trovato: controlla che `claude` funzioni nel Terminale.",
                                      detail: "PATH di Beam: " + (ProcessInfo.processInfo.environment["PATH"] ?? "")))
            } else {
                items.append(ChatItem(kind: .error, text: "Claude si è fermato (codice \(code)).",
                                      detail: String(stderr.suffix(600)).trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        finishTurn(stoppedByExit: true)
    }

    /* fine di una risposta: l'evento «result», o il processo che esce a metà */
    /* il titolo è ancora la prima frase tagliata: Haiku ne fa uno breve, una volta */
    private var titleAsked = false
    private func shortTitle() {
        guard !titleAsked, !Paths.dryRun, items.filter({ $0.kind == .user }).count == 1,
              let first = items.first(where: { $0.kind == .user }) else { return }
        titleAsked = true
        let auto = title
        let answer = (lastAnswer ?? "").prefix(400)
        let ask = "Dai un titolo di 2-5 parole, nella lingua della richiesta, senza virgolette né punto finale, a questa conversazione. " +
            "Rispondi solo con il titolo.\n\nRichiesta: " + String(first.text.prefix(700)) + (answer.isEmpty ? "" : "\n\nRisposta: " + answer)
        Task.detached {
            let r = Shell.run("/bin/zsh", ["-lc", "cd ~ && claude -p --model haiku --no-session-persistence --strict-mcp-config --tools '' --disable-slash-commands --setting-sources '' \"$1\"", "beam", ask])
            let t = r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'«»*#.")) ?? ""
            guard r.code == 0, !t.isEmpty, t.count <= 60 else { return }
            await MainActor.run {
                /* rinominata a mano nel frattempo: resta com'è */
                guard self.title == auto else { return }
                self.title = t
                Chats.shared.save()
            }
        }
    }

    private func finishTurn(stoppedByExit: Bool = false) {
        /* un passo rimasto a metà non è riuscito */
        for i in items.indices where items[i].kind == .tool && !items[i].done {
            items[i].done = true
            if stopped || stoppedByExit { items[i].ok = false; items[i].detail = items[i].detail ?? "interrotto" }
        }
        if stopped { items.append(ChatItem(kind: .info, text: "Fermato da te")) }
        else { shortTitle() }
        /* un testo iniziato e mai finito (interruzione) resta com'è; quelli vuoti spariscono */
        items.removeAll { $0.kind == .assistant && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        streamed = []
        running = false
        status = ""
        updated = Date()
        syncedAt = Date()
        lastUsed = Date()
        if Store.shared.nav != .chat(id) || !NSApp.isActive {
            unread = true
            if !stopped { Notify.answered(self) }
        }
        stopped = false
        Chats.shared.save()
        if !afterStop.isEmpty {
            let next = afterStop.joined(separator: "\n\n")
            afterStop = []
            DispatchQueue.main.async { [weak self] in self?.deliver(next) }
        }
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
        /* i passi di un sotto-agente non sono la risposta di Claude */
        if j["parent_tool_use_id"] is String { return }
        let kind = j["type"] as? String
        /* un messaggio arrivato proprio mentre finiva: Claude riparte da solo */
        if !running, expectMore, kind == "stream_event" || kind == "assistant" { expectMore = false; beginTurn() }
        switch kind {
        case "stream_event":
            /* il testo arriva parola per parola, come nel Terminale */
            guard let e = j["event"] as? [String: Any] else { return }
            if e["type"] as? String == "content_block_start",
               (e["content_block"] as? [String: Any])?["type"] as? String == "text" {
                let it = ChatItem(kind: .assistant, text: "")
                items.append(it)
                streamed.append(it.id)
                status = "Scrive"
            } else if e["type"] as? String == "content_block_delta",
                      let d = e["delta"] as? [String: Any], d["type"] as? String == "text_delta",
                      let t = d["text"] as? String, let last = streamed.last,
                      let i = items.lastIndex(where: { $0.id == last }) {
                items[i].text += t
            }
        case "system":
            if let s = j["session_id"] as? String { claudeSession = s }
            if j["subtype"] as? String == "init", let tl = j["tools"] as? [String] { Connectors.shared.noteTools(tl) }
            if j["subtype"] as? String == "init", let m = j["model"] as? String {
                modelUsed = m
                /* la finestra di contesto del modello, imparata da una risposta di prima:
                   senza, il cerchio farebbe i conti su un numero sbagliato fino alla fine */
                let known = UserDefaults.standard.integer(forKey: "ctxWindow." + m)
                if known > 0 { contextWindow = known }
            }
            if j["subtype"] as? String == "status" {
                if j["status"] as? String == "compacting" { status = "Compatta la conversazione" }
            }
            if j["subtype"] as? String == "compact_boundary" {
                items.append(ChatItem(kind: .info, text: "Conversazione compattata: Claude ricorda il riassunto"))
                contextUsed = nil
            }
        case "assistant":
            let msg = j["message"] as? [String: Any] ?? [:]
            if let u = msg["usage"] as? [String: Any] {
                let n = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { u[$0] as? Int }.reduce(0, +)
                if n > 0 { contextUsed = n }
            }
            let content = msg["content"] as? [[String: Any]] ?? []
            for c in content {
                if c["type"] as? String == "text", let t = c["text"] as? String {
                    /* il testo già arrivato a pezzi diventa quello definitivo */
                    if let sid = streamed.first, let i = items.firstIndex(where: { $0.id == sid }) {
                        streamed.removeFirst()
                        if t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { items.remove(at: i) } else { items[i].text = t }
                    } else if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        items.append(ChatItem(kind: .assistant, text: t))
                    }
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
            expectMore = (j["queued_turn_count"] as? Int ?? 0) > 0
            if let s = j["session_id"] as? String { claudeSession = s }
            if let mu = j["modelUsage"] as? [String: Any] {
                let w = mu.values.compactMap { ($0 as? [String: Any])?["contextWindow"] as? Int }.max()
                if let w, w > 0 { contextWindow = w }
                for (m, v) in mu {
                    if let cw = (v as? [String: Any])?["contextWindow"] as? Int, cw > 0 {
                        UserDefaults.standard.set(cw, forKey: "ctxWindow." + m)
                        if let used = modelUsed, m.hasPrefix(used) || used.hasPrefix(m) { UserDefaults.standard.set(cw, forKey: "ctxWindow." + used) }
                    }
                }
            }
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
            /* la risposta è finita; il processo resta acceso per il messaggio dopo */
            finishTurn()
        default: break
        }
    }

    nonisolated static func resultText(_ c: Any?) -> String {
        if let s = c as? String { return s }
        if let a = c as? [[String: Any]] { return a.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return ""
    }

    /* le righe "→" dicono cosa ha fatto un'azione; altrimenti le prime righe */
    nonisolated static func condense(_ t: String) -> String {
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
        guard let d = try? Data(contentsOf: file) else { return }
        do {
            let saved = try JSONDecoder().decode([ChatSession.Saved].self, from: d)
            list = saved.sorted { $0.updated > $1.updated }.map { ChatSession($0) }
        } catch {
            /* un file che non si legge non si sovrascrive: resta da parte */
            let bak = file.deletingLastPathComponent().appendingPathComponent("chats-\(Int(Date().timeIntervalSince1970)).bak.json")
            try? FileManager.default.moveItem(at: file, to: bak)
            Store.shared.lastError = "Le chat salvate non si leggono: il file è stato messo da parte (\(bak.lastPathComponent))"
        }
    }

    func save() {
        /* la modalità immagini (BEAM_SHOT) non tocca le chat vere */
        guard !Paths.dryRun else { return }
        let keep = list.filter { !$0.isEmpty }.sorted { $0.updated > $1.updated }.prefix(60).map { s -> ChatSession.Saved in
            var x = s.saved
            if x.items.count > 400 { x.items = Array(x.items.suffix(400)) }
            return x
        }
        try? FileManager.default.createDirectory(at: Paths.beamHome, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(Array(keep)) { try? d.write(to: file, options: .atomic) }
    }

    func get(_ id: UUID) -> ChatSession? { list.first { $0.id == id } }

    /* una chat vuota già aperta si riusa, invece di farne un'altra */
    @discardableResult
    func new(profile: String? = nil, project: Project? = nil) -> ChatSession {
        /* in un progetto: la sua cartella e il suo profilo */
        let p = project?.profile.flatMap { $0.isEmpty ? nil : $0 } ?? profile ?? Store.shared.defaultTarget?.beamName ?? ""
        let c: ChatSession
        if let empty = list.first(where: { $0.isEmpty && !$0.running }) {
            c = empty
            if profile != nil || project != nil || c.profile.isEmpty { c.profile = p }
            list.removeAll { $0.id == c.id }
        } else {
            c = ChatSession(profile: p)
        }
        c.projectId = project?.id
        c.cwd = project?.folder.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? ChatSession.workDir
        list.insert(c, at: 0)
        Store.shared.nav = .chat(c.id)
        return c
    }

    func close(_ c: ChatSession) {
        c.stop()
        c.closeProcess()
        /* il lavoro fatto va nel diario del progetto; il resto si butta */
        let keep = Diary.worthKeeping(c)
        let photos = keep ? c.attachments : c.items.flatMap({ $0.images ?? [] }) + c.attachments
        for p in photos where p.hasPrefix(Attach.dir.path) {
            try? FileManager.default.removeItem(atPath: p)
        }
        if keep { Diary.shared.archive(c) }
        if c.window != nil { Task { await Store.shared.run("chat-end", ["op": "end", "session": c.beamSession, "quiet": true]) } }
        let wasOpen = Store.shared.nav == .chat(c.id)
        let i = list.firstIndex { $0.id == c.id } ?? 0
        list.removeAll { $0.id == c.id }
        if wasOpen {
            Store.shared.nav = list.isEmpty ? .overview : .chat(list[min(i, list.count - 1)].id)
        }
        save()
    }

    func select(index: Int) {
        guard list.indices.contains(index) else { return }
        Store.shared.nav = .chat(list[index].id)
    }

    func stopAll() { for c in list where c.running { c.stop() } }

    /* connettori cambiati: le chat ferme ripartono subito, quelle al lavoro dopo la risposta */
    func applyConnectors() {
        for c in list where c.isWarm && !c.running { c.closeProcess() }
        if case .chat(let id) = Store.shared.nav, let c = list.first(where: { $0.id == id }) { c.prewarm() }
    }

    /* all'uscita: ogni Claude Code acceso si spegne con l'app */
    func closeAll() { for c in list { c.closeProcess(now: true) } }

    /* al massimo 4 Claude Code accesi senza lavorare (~330 MB l'uno): restano quelli
       usati da poco; uno fermo da più di 20 minuti si spegne. La chat aperta resta accesa. */
    func trimWarm() {
        let current: UUID? = { if case .chat(let id) = Store.shared.nav { return id }; return nil }()
        let idle = list.filter { $0.isWarm && !$0.running && $0.id != current }.sorted { $0.lastUsed > $1.lastUsed }
        for (i, c) in idle.enumerated() where i >= 3 || c.lastUsed < Date().addingTimeInterval(-20 * 60) {
            c.closeProcess()
        }
    }

    private var reaper: Timer?
    func startReaper() {
        guard reaper == nil else { return }
        reaper = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in Chats.shared.trimWarm() }
        }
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

// MARK: - Notifica "Claude ha risposto"

import UserNotifications

@MainActor
enum Notify {
    static func answered(_ c: ChatSession) {
        let n = UNMutableNotificationContent()
        n.title = c.waitingApproval ? "Claude aspetta te" : "Claude ha risposto"
        let line = c.items.last { $0.kind == .assistant || $0.kind == .error }?.text
            .split(separator: "\n").first.map(String.init)?.replacingOccurrences(of: "**", with: "") ?? ""
        n.body = c.title + (line.isEmpty ? "" : " — " + line)
        n.userInfo = ["chat": c.id.uuidString]
        n.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "chat-" + c.id.uuidString, content: n, trigger: nil))
    }
}

// MARK: - Foto allegate

enum Attach {
    static var dir: URL { Paths.beamHome.appendingPathComponent("lavoro/allegati") }
    static let exts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp"]

    static func isImage(_ path: String) -> Bool { exts.contains((path as NSString).pathExtension.lowercased()) }
    static func isFolder(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }
    static func quoted(_ path: String) -> String { "\"" + path.replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

    /* come in Claude Code: un file o una cartella diventa il suo percorso.
       Le foto che Claude non sa leggere (heic, tiff, bmp) diventano png */
    static func add(file url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        if ext == "heic" || ext == "tif" || ext == "tiff" || ext == "bmp" {
            guard let img = NSImage(contentsOf: url) else { return url.path }
            return save(img)
        }
        return url.standardizedFileURL.path
    }

    static func save(_ img: NSImage) -> String? {
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("incollata-" + UUID().uuidString.prefix(8).lowercased() + ".png")
        do { try png.write(to: dest); return dest.path } catch { return nil }
    }

    /* ⌘V: file o cartelle copiati dal Finder, o un'immagine (es. uno screenshot) */
    static func fromPasteboard() -> [String] {
        let pb = NSPasteboard.general
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let files = urls.compactMap { add(file: $0) }
        if !files.isEmpty { return files }
        /* un'immagine vera (png/tiff); il testo con un'anteprima (Word, Pages) resta testo */
        guard pb.availableType(from: [.png, .tiff]) != nil, let img = NSImage(pasteboard: pb) else { return [] }
        let str = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard str.isEmpty || str.hasPrefix("http") || str.hasPrefix("data:image") else { return [] }
        return save(img).map { [$0] } ?? []
    }

    /* anteprime piccole, fatte una volta */
    private static let thumbs = NSCache<NSString, NSImage>()
    static func thumb(_ path: String) -> NSImage? {
        if let t = thumbs.object(forKey: path as NSString) { return t }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                   kCGImageSourceThumbnailMaxPixelSize: 400,
                                                                   kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbs.setObject(img, forKey: path as NSString)
        return img
    }

    static func choose() -> [String] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Foto, file o cartelle da dare a Claude"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.compactMap { add(file: $0) }
    }

    static func drop(_ providers: [NSItemProvider], into chat: ChatSession) -> Bool {
        drop(providers) { path in if !chat.attachments.contains(path) { chat.attachments.append(path) } }
    }

    static func drop(_ providers: [NSItemProvider], add: @escaping @MainActor (String) -> Void) -> Bool {
        var any = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                any = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            if let path = Attach.add(file: url) { add(path) }
                        }
                    }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                any = true
                _ = p.loadObject(ofClass: NSImage.self) { obj, _ in
                    guard let img = obj as? NSImage else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { if let path = save(img) { add(path) } } }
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
        if Attach.isImage(path) { picture } else { chip }
    }

    /* un file o una cartella: icona del Finder e nome, come un percorso trascinato nel Terminale */
    var chip: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: path).lastPathComponent).font(.callout.weight(.medium)).lineLimit(1)
                Text((path as NSString).abbreviatingWithTildeInPath).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: 220, alignment: .leading)
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).opacity(hover ? 1 : 0.5).help("Togli")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(BeamTheme.panel))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(BeamTheme.line))
        .onTapGesture { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        .help("Mostra nel Finder")
        .onHover { hover = $0 }
    }

    var picture: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let img = Attach.thumb(path) {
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
    static func hidden(_ raw: String) -> Bool { raw == "ToolSearch" || raw == "TodoWrite" || raw.hasSuffix("beam_permit") }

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
        "beam_upload": ("Carica un file", "arrow.up.doc"), "beam_html": ("Legge l'HTML", "chevron.left.forwardslash.chevron.right"),
        "beam_outline": ("Guarda la struttura", "list.bullet.indent"), "beam_viewport": ("Cambia la misura della finestra", "rectangle.expand.vertical"), "beam_eval": ("Esegue codice nella pagina", "curlybraces"),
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
            ChatTabs(current: chat.id)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if chat.isEmpty { EmptyChat(chat: chat, focus: { focused = true }) }
                        let all = blocks
                        let retryId = chat.running ? nil : chat.items.last(where: { $0.kind == .error })?.id
                        ForEach(all) { b in
                            /* solo il blocco che cambia si ridisegna, non tutta la conversazione a ogni parola */
                            BlockView(block: b, chat: chat, live: chat.running && b.id == all.last?.id,
                                      canRetry: b.items.first?.id == retryId).equatable()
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
                .onChange(of: store.approvals.filter { $0.session == chat.beamSession }.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            DiskAccessBanner()
            Composer(chat: chat, focused: $focused, dropping: dropping)
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { Attach.drop($0, into: chat) }
        .navigationTitle(chat.title)
        .navigationSubtitle([chat.project?.name, chat.target.map { "Profilo " + $0.name }].compactMap { $0 }.joined(separator: " · "))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let w = chat.window {
                    Button { store.focusSession(w) } label: { Label("Mostra la finestra", systemImage: "macwindow") }
                        .help("Porta davanti la finestra di Chrome di questa chat")
                }
                Button { TerminalBridge.open(chat) } label: { Label("Apri nel Terminale", systemImage: "terminal") }
                    .help("Continua questa conversazione in Claude Code nel Terminale, stessa cartella e stessa finestra di Chrome. Quando torni qui, Beam carica i messaggi nuovi.")
                    .disabled(chat.running)
                Button { Chats.shared.new(profile: chat.profile, project: chat.project) } label: { Label("Nuova chat", systemImage: "square.and.pencil") }
                    .help("Nuova chat (⌘N)")
            }
        }
        .onAppear {
            chat.unread = false
            focused = true
            TerminalBridge.syncIfChanged(chat)
            /* Claude Code si accende mentre leggi e scrivi: al primo messaggio è già pronto */
            chat.prewarm()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            chat.unread = false
            TerminalBridge.syncIfChanged(chat)
        }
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

struct BlockView: View, Equatable {
    let block: ChatView.Block
    let chat: ChatSession
    let live: Bool
    var canRetry = false
    static func == (a: BlockView, b: BlockView) -> Bool {
        a.live == b.live && a.canRetry == b.canRetry && a.block.items == b.block.items
    }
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
                AnswerView(text: it.text)
            case .info:
                Text(it.text).font(.caption).foregroundStyle(.tertiary)
            case .error:
                VStack(alignment: .leading, spacing: 4) {
                    Label(it.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(BeamTheme.stop)
                    if let d = it.detail, !d.isEmpty { Text(d).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                    if canRetry {
                        Button { chat.retry() } label: { Label("Riprova", systemImage: "arrow.clockwise") }
                            .controlSize(.small).padding(.top, 2)
                    }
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

/* la risposta di Claude, con «Copia» al passaggio del mouse */
struct AnswerView: View {
    let text: String
    @State private var hover = false
    @State private var copied = false
    var body: some View {
        MarkdownText(text: text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottomTrailing) {
                if hover || copied {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Label(copied ? "Copiato" : "Copia", systemImage: copied ? "checkmark" : "doc.on.doc").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .offset(y: 26)
                }
            }
            .padding(.bottom, 4)
            .onHover { hover = $0 }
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
                Text("Claude lavora nel profilo «\(chat.target?.name ?? "—")», con i tuoi accessi, e fa quello che gli chiedi senza farsi confermare ogni passo: chiede solo per le cose importanti che non hai chiesto. Trascina qui file o cartelle per indicarglieli. Per indicargli un elemento, tienilo premuto con ⌥ e cliccalo in Chrome: poi scrivi «questo…».")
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
            TextField(chat.running ? "Scrivi pure: Claude lo legge al prossimo passo" :
                      chat.attachments.isEmpty ? "Chiedi a Claude… (trascina qui file, cartelle o foto)" : "Cosa deve farci Claude?",
                      text: $chat.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineLimit(1...10)
                .focused(focused)
                .onSubmit(send)
                .onChange(of: chat.draft) { _, _ in if !chat.isWarm && !chat.running { chat.prewarm() } }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            HStack(spacing: 8) {
                Button { chat.attachments += Attach.choose() } label: {
                    Image(systemName: "paperclip").font(.system(size: 14, weight: .medium))
                        .frame(width: 28, height: 26)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help("Dai a Claude foto, file o cartelle (anche trascinandoli qui o con ⌘V)")
                FolderMenu(chat: chat)
                ProfileMenu(selection: $chat.profile)
                    .disabled(chat.running)
                    .help("Il profilo Chrome in cui lavora questa chat")
                    .onChange(of: chat.profile) { old, new in
                        /* la finestra era nel profilo di prima: si chiude, la prossima si apre nel nuovo */
                        if old != new { chat.prewarm() }
                        guard old != new, !old.isEmpty, chat.window != nil else { return }
                        Task { await store.run("chat-end", ["op": "end", "session": chat.beamSession, "quiet": true]) }
                    }
                ModeMenu()
                ModelMenu(chat: chat)
                Spacer()
                if store.paused {
                    Label("Beam in pausa", systemImage: "pause.circle.fill").font(.caption).foregroundStyle(BeamTheme.stop)
                }
                ContextMeter(chat: chat)
                if chat.running && canSend {
                    Button(action: send) {
                        Image(systemName: "text.badge.plus").font(.system(size: 12, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(BeamTheme.accent.opacity(0.85)))
                            .foregroundStyle(Color.white)
                    }
                    .buttonStyle(.plain)
                    .help("Manda (Invio): Claude lo legge al prossimo passo, come nel Terminale")
                }
                if chat.running {
                    Button { chat.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.primary.opacity(0.85)))
                            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    }
                    .buttonStyle(.plain).help("Ferma questa risposta (Esc)")
                    .keyboardShortcut(.cancelAction)
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canSend ? BeamTheme.accent : Color.primary.opacity(0.10)))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Manda (Invio) · ⌥Invio va a capo")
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
            guard pasteMonitor == nil else { return }
            pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [chat] e in
                guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      e.charactersIgnoringModifiers == "v", focused.wrappedValue,
                      e.window?.identifier?.rawValue.hasPrefix("main") == true else { return e }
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
        guard canSend else { return }
        let t = chat.draft
        let imgs = chat.attachments
        chat.draft = ""
        chat.attachments = []
        chat.send(t, images: imgs)
    }
}

/* la cartella da cui parte Claude, come `cd` prima di aprirlo nel Terminale */
struct FolderMenu: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var chats = Chats.shared
    var locked: Bool { chat.claudeSession != nil || chat.running }
    var recent: [String] {
        var seen = Set<String>([ChatSession.workDir, ChatSession.scratchDir])
        return chats.list.map(\.cwd).filter { seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }.prefix(6).map { $0 }
    }
    var body: some View {
        Menu {
            Button { chat.cwd = ChatSession.workDir } label: { Label("Inizio (come il Terminale)", systemImage: "house") }
            if !recent.isEmpty {
                Divider()
                ForEach(recent, id: \.self) { p in
                    Button { chat.cwd = p } label: { Label((p as NSString).abbreviatingWithTildeInPath, systemImage: "folder") }
                }
            }
            Divider()
            Button("Scegli una cartella…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.message = "La cartella da cui parte Claude: legge il suo CLAUDE.md, come nel Terminale"
                if panel.runModal() == .OK, let u = panel.url { chat.cwd = u.path }
            }
        } label: {
            Label(chat.cwdName, systemImage: chat.cwd == ChatSession.workDir ? "house" : "folder")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .disabled(locked)
        .onChange(of: chat.cwd) { _, _ in chat.prewarm() }
        .help(locked ? "Claude lavora da \((chat.cwd as NSString).abbreviatingWithTildeInPath): la cartella si sceglie a inizio chat"
                     : "Da quale cartella parte Claude (\((chat.cwd as NSString).abbreviatingWithTildeInPath))")
    }
}

/* Claude lavora dalla cartella Inizio: senza l'Accesso completo al disco macOS
   chiede a Beam il permesso cartella per cartella (Foto, Musica, Documenti…) */
enum DiskAccess {
    static var full: Bool {
        let tcc = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db").path
        guard let h = FileHandle(forReadingAtPath: tcc) else { return false }
        try? h.close()
        return true
    }
    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

struct DiskAccessBanner: View {
    @AppStorage("beam.diskaccess.later") private var later = false
    @State private var full = DiskAccess.full
    var body: some View {
        if !full && !later {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "externaldrive.badge.checkmark").font(.title3).foregroundStyle(BeamTheme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Dai a Beam l'Accesso completo al disco").font(.callout.weight(.semibold))
                    /* niente fixedSize qui: in un HStack la misura a larghezza zero rende il testo alto chilometri */
                    Text("Claude lavora dalla tua cartella Inizio, come nel Terminale. Senza questo accesso macOS chiede il permesso cartella per cartella (Foto, Musica, Documenti…).")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                Button("Apri Impostazioni") { DiskAccess.openSettings() }.controlSize(.small).fixedSize()
                Button("Non ora") { later = true }.controlSize(.small).buttonStyle(.borderless).fixedSize()
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(BeamTheme.accent.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(BeamTheme.accent.opacity(0.25)))
            .frame(maxWidth: 780)
            .padding(.horizontal, 36)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in full = DiskAccess.full }
        }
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
                                let about = store.note(of: p)
                                if !about.isEmpty {
                                    Text(about).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
                                }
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

// MARK: - Schede delle chat, in cima a ogni chat

struct ChatTabs: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chats = Chats.shared
    let current: UUID

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(chats.list) { c in ChatTab(chat: c, selected: c.id == current).id(c.id) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
                .onAppear { proxy.scrollTo(current, anchor: .center) }
            }
            Button { Chats.shared.new(profile: chats.get(current)?.profile, project: chats.get(current)?.project) } label: {
                Image(systemName: "plus").frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).help("Nuova chat (⌘N)")
            .padding(.trailing, 10)
        }
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .bottom) { Rectangle().fill(BeamTheme.line).frame(height: 1) }
    }
}

struct ChatTab: View {
    @EnvironmentObject var store: Store
    @ObservedObject var chat: ChatSession
    let selected: Bool
    @State private var hover = false
    @State private var renaming = false
    @State private var renameText = ""

    var body: some View {
        HStack(spacing: 7) {
            ChatAvatar(chat: chat, size: 16)
            Text(chat.title).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                .fontWeight(chat.unread && !selected ? .semibold : .regular)
            Group {
                if hover && !chat.running {
                    Button { Chats.shared.close(chat) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                        .buttonStyle(.borderless).help("Chiudi la chat")
                } else if chat.unread && !selected {
                    Circle().fill(BeamTheme.accent).frame(width: 6, height: 6)
                } else {
                    Color.clear
                }
            }
            .frame(width: 12, height: 12)
        }
        .font(.callout)
        .foregroundStyle(selected ? .primary : .secondary)
        .padding(.leading, 9).padding(.trailing, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(selected ? Color.primary.opacity(0.10) : hover ? Color.primary.opacity(0.05) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { store.nav = .chat(chat.id) }
        .help(chat.title)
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

/* le azioni su una chat, uguali nelle schede e nelle card della Panoramica */
struct ChatMenu: View {
    @EnvironmentObject var store: Store
    @ObservedObject var projects = Projects.shared
    @ObservedObject var chat: ChatSession
    var rename: () -> Void
    var body: some View {
        if let w = chat.window { Button("Mostra la finestra di Chrome") { store.focusSession(w) } }
        if chat.running { Button("Ferma la risposta") { chat.stop() } }
        Button("Rinomina…", action: rename)
        Button("Apri nel Terminale") { TerminalBridge.open(chat) }.disabled(chat.running)
        Menu("Sposta nel progetto") {
            ForEach(projects.list) { pr in
                Button(pr.name) { chat.projectId = pr.id; Chats.shared.save() }.disabled(chat.projectId == pr.id)
            }
            if !projects.list.isEmpty { Divider() }
            Button("Nessun progetto") { chat.projectId = nil; Chats.shared.save() }.disabled(chat.projectId == nil)
        }
        Divider()
        Button("Chiudi la chat") { Chats.shared.close(chat) }
    }
}
