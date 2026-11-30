import AppKit
import Combine

// MARK: - Trouver le programme `claude` le plus récent

/// Plusieurs `claude` peuvent cohabiter : Homebrew, l'installateur (~/.local/bin) et celui fourni
/// avec l'extension VS Code. Pour les agents, on prend le plus récent (on compare `--version`).
/// `claudePath` dans les réglages reste prioritaire si tu l'as rempli.
enum ClaudeVersions {
    private static var cache: (URL, String)?

    /// (chemin, version) du `claude` choisi pour les agents.
    static func newest(settings: CapriSettings) -> (URL, String)? {
        if let path = settings.claudePath, FileManager.default.isExecutableFile(atPath: path) {
            return (URL(fileURLWithPath: path), version(of: URL(fileURLWithPath: path)) ?? "?")
        }
        if let cache { return cache }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = ["/opt/homebrew/bin/claude", home + "/.local/bin/claude", "/usr/local/bin/claude"]
        // Le binaire natif de la plus récente extension VS Code.
        let extensions = home + "/.vscode/extensions"
        let bundled = ((try? FileManager.default.contentsOfDirectory(atPath: extensions)) ?? [])
            .filter { $0.hasPrefix("anthropic.claude-code-") }
            .map { extensions + "/" + $0 + "/resources/native-binary/claude" }
        candidates += bundled
        let found = candidates.filter { FileManager.default.isExecutableFile(atPath: $0) }
            .compactMap { path -> (URL, String)? in
                let url = URL(fileURLWithPath: path)
                return version(of: url).map { (url, $0) }
            }
        cache = found.max { compare($0.1, $1.1) }
        return cache
    }

    /// « 2.1.332 (Claude Code) » → « 2.1.332 ».
    static func version(of url: URL) -> String? {
        let process = Process()
        process.executableURL = url
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate(); return nil }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(separator: " ").first.map(String.init)
    }

    /// Vrai si `a` est plus ancienne que `b` (comparaison nombre par nombre : 2.1.99 < 2.1.267).
    static func compare(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }
}

// MARK: - Options d'un agent

/// Ce qu'on choisit dans le lanceur (les derniers choix sont gardés dans les réglages).
struct AgentOptions: Codable, Equatable {
    /// Alias de modèle pour --model ("" = celui par défaut de claude).
    var model = ""
    /// --effort ("" = par défaut).
    var effort = ""
    /// "default" (Normal : demande avant modifs et commandes), "acceptEdits", "plan", "auto".
    var mode = ""
    /// Vrai : l'agent travaille dans un nouveau worktree (.claude/worktrees/) au lieu du dossier cliqué.
    var newWorktree = false

    /// Les modes que le CLI accepte (`claude --help`), nommés comme dans l'extension.
    /// "" = celui de tes sessions VS Code (voir `AgentModes.resolveDefault`).
    static let modes: [(value: String, label: String)] = [
        ("", "Comme dans VS Code"), ("default", "Demander avant les modifs"), ("acceptEdits", "Modifs auto"),
        ("plan", "Plan"), ("auto", "Auto"), ("bypassPermissions", "Tout autoriser (risqué)"),
    ]

    static func label(of mode: String) -> String { modes.first { $0.value == mode }?.label ?? mode }
}

// MARK: - Le journal d'un agent (ce qu'affiche la vue d'avancée)

struct AgentEntry: Identifiable, Equatable {
    enum Kind: Equatable { case prompt, text, tool, permission, question, plan, result, error, notice }
    enum ToolState: Equatable { case running, done, failed }

    let id: String
    var kind: Kind
    var text: String
    /// Outil : son nom (Bash, Edit…), sa cible (fichier, commande) et un détail dépliable (diff, sortie).
    var tool = ""
    var target = ""
    var detail = ""
    var added = 0
    var removed = 0
    var state: ToolState = .done
    /// Carte d'autorisation : les choix proposés, et la réponse une fois donnée.
    var choices: [String] = []
    var answer: String?
    /// Sous-agent : l'outil appelé par un sous-agent (indenté dans la vue).
    var parent: String?
    /// Les questions que Claude te pose (outil AskUserQuestion).
    var questions: [AgentQuestion] = []
}

/// Une question de Claude (AskUserQuestion) : un intitulé court, la question, ses options.
struct AgentQuestion: Equatable, Identifiable {
    struct Option: Equatable { let label: String; let description: String }
    let question: String
    let header: String
    let options: [Option]
    let multiSelect: Bool
    var id: String { question }

    static func parse(_ input: [String: Any]) -> [AgentQuestion] {
        (input["questions"] as? [[String: Any]] ?? []).map { q in
            AgentQuestion(question: q["question"] as? String ?? "?", header: q["header"] as? String ?? "",
                          options: (q["options"] as? [[String: Any]] ?? []).map {
                              Option(label: $0["label"] as? String ?? "?", description: $0["description"] as? String ?? "")
                          },
                          multiSelect: q["multiSelect"] as? Bool ?? false)
        }
    }
}

struct AgentTask: Identifiable, Equatable {
    let id: String
    var subject: String
    var status: String   // pending, in_progress, completed
}

/// La « lumière » d'un agent dans le bandeau.
enum AgentLight: Equatable {
    case working     // cyan qui pulse
    case waiting     // orange : attend ta permission
    case finished    // vert : fini (jusqu'à ce que tu l'ouvres)
    case idle        // gris : fini et vu, prêt pour une relance
    case error       // rouge : erreur ou arrêté
    case interrupted // violet : elle travaillait quand Capri s'est fermée (« Reprendre »)

    /// Pour agents.json.
    var stored: String {
        switch self {
        case .working: return "working"
        case .waiting: return "waiting"
        case .finished: return "finished"
        case .idle: return "idle"
        case .error: return "error"
        case .interrupted: return "interrompue"
        }
    }

    /// À la relance : ce qui travaillait ou attendait est « interrompue » ; fini et vu → gris.
    static func restored(_ stored: String) -> AgentLight {
        switch stored {
        case "working", "waiting", "interrompue": return .interrupted
        case "error", "stopped": return .error
        default: return .idle
        }
    }
}

// MARK: - Un agent

/// Un agent lancé par Capri : un programme `claude` dans le dossier choisi, piloté en JSON
/// par son entrée et sa sortie standard (stream-json), comme le fait l'extension VS Code.
///
/// Le programme reste ouvert entre deux tours : une relance s'écrit simplement sur son entrée.
/// S'il a disparu (Capri relancée…), on le relance avec --resume et le même identifiant.
@MainActor
final class AgentRunner: ObservableObject, Identifiable {
    let id = UUID()
    /// Le dossier cliqué dans le radar.
    let folder: String
    let repo: GitRepoInfo?
    let options: AgentOptions
    @Published var title: String
    @Published private(set) var light: AgentLight = .working
    /// Une session NON lancée par Capri (VS Code, terminal), affichée en lecture seule depuis son
    /// transcript : le nom de l'app qui l'héberge (« Visual Studio Code », « Terminal »…). `nil` = agent de Capri.
    var hostLabel: String?
    /// Pour une session externe : son identifiant (pour « Continuer ici »), et si elle est au repos.
    var externalSessionID: String?
    @Published var externalIdle = true
    var isExternal: Bool { hostLabel != nil }
    @Published private(set) var entries: [AgentEntry] = []
    @Published private(set) var tasks: [AgentTask] = []
    @Published private(set) var sessionID: String?
    /// Le dossier où il travaille vraiment (le worktree, si « Nouveau worktree »).
    @Published private(set) var workingDirectory: String
    @Published private(set) var isRunning = false
    @Published private(set) var lastSummary = ""
    private(set) var startedAt = Date()
    /// Dernière activité (pour l'expiration des sessions après 7 jours).
    private(set) var lastActivity = Date()
    /// Relecture d'un transcript (session restaurée) : questions et plans passés en lecture seule.
    private var replaying = false
    /// Session restaurée que VS Code (ou un autre programme) a rouverte : lecture seule ici,
    /// jamais deux programmes sur la même session.
    @Published var liveElsewhere = false
    private var turnStartedAt = Date()

    /// Appelé à la fin d'un tour (pour l'alerte « Agent fini »), et quand une permission attend.
    var onTurnEnded: (AgentRunner) -> Void = { _ in }
    var onNeedsPermission: (AgentRunner) -> Void = { _ in }
    /// Vrai quand sa vue d'avancée est ouverte : pas d'alerte, et la lumière verte passe au gris.
    var isViewed = false { didSet { if isViewed, light == .finished { light = .idle } } }

    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var stopRequested = false
    /// Les demandes d'autorisation en attente : carte → (identifiant de la demande du CLI, outil, suggestions).
    private var pendingRequests: [String: (requestID: String, input: [String: Any], suggestions: [[String: Any]])] = [:]
    /// Le mode d'autorisation en cours (modifiable pendant la session, comme Maj+Tab dans l'extension).
    @Published private(set) var mode: String
    /// La personnalité de Capri dans cette session (menu « Personnalité de Capri dans les sessions »).
    var usePersona = true
    private var toolNames: [String: String] = [:]          // tool_use_id → nom
    private var taskIDsByToolUse: [String: String] = [:]   // tool_use_id de TaskCreate → sujet
    private var stderrTail = ""

    init(folder: String, repo: GitRepoInfo?, options: AgentOptions, title: String) {
        self.folder = folder
        self.repo = repo
        self.options = options
        self.title = title
        self.workingDirectory = folder
        self.mode = options.mode
    }

    // MARK: Titre

    /// Un titre court tiré des premiers mots du prompt (le CLI n'en génère pas en mode -p).
    static func title(from prompt: String, maxWords: Int = 6) -> String {
        let words = prompt.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).prefix(maxWords)
        var title = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?…"))
        if title.count > 48 { title = String(title.prefix(47)) + "…" }
        if prompt.split(whereSeparator: { $0.isWhitespace }).count > maxWords { title += "…" }
        return title.isEmpty ? "Agent" : title.prefix(1).uppercased() + title.dropFirst()
    }

    // MARK: Arguments

    /// Les arguments de `claude`. Différences avec le cerveau de Capri : ici on garde TES réglages,
    /// les CLAUDE.md du projet et le prompt système normal de Claude Code (c'est un agent de code).
    static func arguments(options: AgentOptions, title: String, context: String, mcpConfig: String? = nil,
                          worktreeName: String?, resume: String?, fork: Bool = false) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--name", title, "--append-system-prompt", context,
                    // Pas de « Co-Authored-By: Claude » dans ses commits (ancien et nouveau nom du réglage).
                    "--settings", #"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#]
        if !options.model.isEmpty { args += ["--model", options.model] }
        if !options.effort.isEmpty { args += ["--effort", options.effort] }
        if !options.mode.isEmpty { args += ["--permission-mode", options.mode] }
        // Les demandes d'autorisation arrivent sur la sortie du CLI (« can_use_tool », avec ses
        // suggestions de règles) et la réponse repart par son entrée : exactement le canal de
        // l'extension VS Code. Capri n'ajoute aucune règle à elle.
        args += ["--permission-prompt-tool", "stdio"]
        if let mcpConfig { args += ["--mcp-config", mcpConfig] }
        if let worktreeName { args += ["--worktree", worktreeName] }
        if let resume { args += ["--resume", resume] }
        // « Continuer ici » une session de VS Code : on part d'une COPIE (fork), pour ne jamais écrire
        // dans la session que VS Code a encore ouverte.
        if fork { args += ["--fork-session"] }
        return args
    }

    /// Le contexte ajouté au prompt système : où il travaille.
    /// Sa personnalité (Persona/capri.md, relue à chaque lancement, comme pour sa bulle) et
    /// comment l'adapter à une session de code. Ajoutée AVANT le contexte du dépôt.
    nonisolated static func personaBlock() -> String? {
        guard let persona = Persona.fileURL.flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) else { return nil }
        return """
        \(persona)

        ## Dans cette session de code
        Tu parles à Daniil avec la voix et le caractère de Capri, mais tu travailles comme un agent
        Claude Code complet : même rigueur, mêmes outils, mêmes comptes rendus. Tes réponses ont la
        longueur que la tâche demande, et le Markdown est bienvenu. Pas de balise [humeur:…] ici :
        il n'y a pas d'avatar. Tout ce que tu écris DANS le dépôt (code, commentaires, messages de
        commit, textes de PR, documentation) reste neutre et suit les conventions du projet. Pour
        tout ce qui est sérieux (erreur, risque de perte de données, sécurité), tu laisses tomber le
        personnage et tu es claire et directe.
        """
    }

    static func context(folder: String, repo: GitRepoInfo?, changedFiles: [String], persona: Bool = false) -> String {
        var lines: [String] = []
        if persona, let block = personaBlock() { lines += [block, ""] }
        lines.append("Contexte fourni par Capri (le compagnon de bureau de Daniil), qui t'a lancé depuis son radar :")
        if let repo {
            lines.append("- Dépôt : \(repo.name), branche \(repo.branchLabel), dossier \(repo.path)")
            switch repo.kind {
            case .worktree: lines.append("- C'est un worktree lié du dépôt principal \(repo.parentPath ?? "?").")
            case .submodule: lines.append("- C'est un sous-module du dépôt \(repo.parentPath ?? "?").")
            case .main: break
            }
            if let sync = repo.syncLabel { lines.append("- Par rapport à la branche suivie : \(sync)") }
        } else {
            lines.append("- Dossier : \(folder) (pas de dépôt git)")
        }
        if changedFiles.isEmpty {
            lines.append("- Aucun fichier modifié au lancement.")
        } else {
            lines.append("- Fichiers modifiés au lancement (\(changedFiles.count)) : " + changedFiles.prefix(20).joined(separator: ", ")
                         + (changedFiles.count > 20 ? "…" : ""))
        }
        lines.append("Réponds en français. Reste dans ce dossier.")
        return lines.joined(separator: "\n")
    }

    // MARK: Lancement et relance

    func start(prompt: String, executable: URL, mcpConfig: String?, forkFrom: String? = nil) {
        append(AgentEntry(id: UUID().uuidString, kind: .prompt, text: prompt))
        let folder = self.folder, repo = self.repo, persona = usePersona
        DispatchQueue.global(qos: .userInitiated).async {
            let changed = (Git.run(["status", "--porcelain"], in: folder) ?? "")
                .split(separator: "\n").map { String($0.dropFirst(3)) }
            let context = Self.context(folder: folder, repo: repo, changedFiles: changed, persona: persona)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let worktree = self.options.newWorktree ? Self.worktreeName(for: self.title) : nil
                    self.launch(executable: executable, arguments: Self.arguments(options: self.options, title: self.title, context: context,
                                                                                  mcpConfig: mcpConfig, worktreeName: worktree,
                                                                                  resume: forkFrom, fork: forkFrom != nil))
                    self.write(prompt)
                }
            }
        }
    }

    /// Une relance (message de suivi). Si le programme est fermé, on le relance avec --resume.
    func send(_ prompt: String, executable: URL, mcpConfig: String?) {
        append(AgentEntry(id: UUID().uuidString, kind: .prompt, text: prompt))
        if process?.isRunning != true {
            guard let sessionID else { fail("Session introuvable : impossible de reprendre."); return }
            let context = Self.context(folder: folder, repo: repo, changedFiles: [], persona: usePersona)
            var current = options
            current.mode = mode
            launch(executable: executable, arguments: Self.arguments(options: current, title: title, context: context,
                                                                     mcpConfig: mcpConfig, worktreeName: nil, resume: sessionID),
                   directory: workingDirectory)
        }
        write(prompt)
    }

    /// « agent-mon-titre-1a2b » : un nom de worktree lisible et unique.
    static func worktreeName(for title: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let slug = title.folding(options: .diacriticInsensitive, locale: nil).lowercased()
            .unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
            .split(separator: "-").prefix(4).joined(separator: "-")
        return "capri-" + (slug.isEmpty ? "agent" : slug) + "-" + String(UUID().uuidString.prefix(4)).lowercased()
    }

    private func launch(executable: URL, arguments: [String], directory: String? = nil) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory ?? folder)
        process.environment = ClaudeLocator.environment(for: executable)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        // Lecture de la sortie au fil de l'eau (sur un fil d'arrière-plan), traitée sur le fil principal.
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(data) } }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.stderrTail = String(((self?.stderrTail ?? "") + text).suffix(2000)) } }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(status: status) } }
        }
        do {
            try process.run()
        } catch {
            fail("Impossible de lancer claude : \(error.localizedDescription)")
            return
        }
        self.process = process
        self.input = stdin.fileHandleForWriting
        isRunning = true
        stopRequested = false
    }

    private func write(_ prompt: String) {
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": prompt]]]]
        writeJSON(message)
        light = .working
        turnStartedAt = Date()
    }

    private func writeJSON(_ object: [String: Any]) {
        guard let input, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        do { try input.write(contentsOf: data) } catch { fail("Écriture impossible vers claude : \(error.localizedDescription)") }
    }

    /// Stop : on interrompt le tour en cours (comme Échap dans le terminal). Un 2e Stop ferme le programme.
    func stop() {
        guard let process, process.isRunning else { return }
        if stopRequested {
            process.terminate()
            return
        }
        stopRequested = true
        writeJSON(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
        for entryID in Array(pendingRequests.keys) { answer(entryID, with: "Non", message: "Arrêté par Daniil.") }
        append(AgentEntry(id: UUID().uuidString, kind: .notice, text: "■ Interrompu"))
    }

    /// Ferme le programme (fermeture du radar, de Capri, ou ✕ sur l'agent).
    func terminate() {
        try? input?.close()
        process?.terminate()
    }

    private func ended(status: Int32) {
        isRunning = false
        process = nil
        input = nil
        if light == .working || light == .waiting {
            if stopRequested {
                light = .error
            } else if status != 0 {
                fail("claude s'est arrêté (code \(status)). " + stderrTail.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
            } else {
                light = isViewed ? .idle : .finished
            }
        }
    }

    private func fail(_ message: String) {
        append(AgentEntry(id: UUID().uuidString, kind: .error, text: message))
        light = .error
    }

    // MARK: Sessions externes (transcript)

    /// La lumière d'une session externe vient de `claude agents --json`, pas du transcript.
    func setExternalLight(_ newLight: AgentLight) {
        if light != newLight { light = newLight }
    }

    /// Reprend l'historique d'une autre vue (« Continuer ici » : la suite garde le début sous les yeux).
    func seed(entries: [AgentEntry], tasks: [AgentTask]) {
        self.entries = entries
        self.tasks = tasks
    }

    /// Une ligne du transcript JSONL d'une session (format interne de Claude Code : on ne lit que
    /// ce qu'on sait afficher, le reste est ignoré).
    func applyTranscript(_ line: [String: Any]) {
        let parent: String? = (line["isSidechain"] as? Bool ?? false) ? "sous-agent" : nil
        switch line["type"] as? String {
        case "ai-title":
            if let newTitle = line["aiTitle"] as? String, !newTitle.isEmpty { title = newTitle }
        case "user":
            if line["isMeta"] as? Bool == true { return }
            let content = (line["message"] as? [String: Any])?["content"]
            var texts: [String] = []
            if let text = content as? String { texts = [text] }
            for block in content as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "text": texts.append(block["text"] as? String ?? "")
                case "tool_result":
                    finishTool(id: block["tool_use_id"] as? String ?? "", output: Self.text(of: block["content"]),
                               isError: block["is_error"] as? Bool ?? false)
                default: break
                }
            }
            // Les blocs « techniques » (<ide_opened_file>, <system-reminder>…) ne sont pas ton prompt.
            let prompt = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("<") }.joined(separator: "\n\n")
            if !prompt.isEmpty, parent == nil { append(AgentEntry(id: UUID().uuidString, kind: .prompt, text: prompt)) }
        case "assistant":
            var event = line
            event["parent_tool_use_id"] = parent
            event.removeValue(forKey: "session_id")
            apply(event)
        default:
            break
        }
    }

    // MARK: Lecture du flux

    private func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[(newline + 1)...])
            if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { apply(event) }
        }
    }

    /// Traduit un événement stream-json en lignes du journal. (Public pour les tests.)
    func apply(_ event: [String: Any]) {
        let type = event["type"] as? String ?? ""
        let subtype = event["subtype"] as? String ?? ""
        if let session = event["session_id"] as? String, sessionID == nil { sessionID = session }
        switch (type, subtype) {
        case ("system", "init"):
            if let cwd = event["cwd"] as? String { workingDirectory = cwd }
        case ("system", "session_title_changed"):
            if let newTitle = event["title"] as? String, !newTitle.isEmpty { title = newTitle }
        case ("system", "post_turn_summary"):
            lastSummary = event["status_detail"] as? String ?? lastSummary
        case ("control_request", _):
            let request = event["request"] as? [String: Any] ?? [:]
            if request["subtype"] as? String == "can_use_tool", let requestID = event["request_id"] as? String {
                showPermission(requestID: requestID, request: request)
            }
        case ("stream_event", _):
            applyStream(event["event"] as? [String: Any] ?? [:], parent: event["parent_tool_use_id"] as? String)
        case ("assistant", _):
            let parent = event["parent_tool_use_id"] as? String
            for block in (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "text":
                    // Le texte est déjà arrivé morceau par morceau (stream_event) : on remplace par la version complète.
                    let text = block["text"] as? String ?? ""
                    if let index = entries.lastIndex(where: { $0.kind == .text && $0.parent == parent && $0.state == .running }) {
                        entries[index].text = text
                        entries[index].state = .done
                    } else if !text.isEmpty {
                        append(AgentEntry(id: UUID().uuidString, kind: .text, text: text, parent: parent))
                    }
                case "tool_use":
                    addTool(id: block["id"] as? String ?? UUID().uuidString, name: block["name"] as? String ?? "?",
                            input: block["input"] as? [String: Any] ?? [:], parent: parent)
                default: break
                }
            }
        case ("user", _):
            let content = (event["message"] as? [String: Any])?["content"]
            for block in content as? [[String: Any]] ?? [] where block["type"] as? String == "tool_result" {
                finishTool(id: block["tool_use_id"] as? String ?? "", output: Self.text(of: block["content"]),
                           isError: block["is_error"] as? Bool ?? false)
            }
        case ("result", _):
            let text = event["result"] as? String ?? ""
            let seconds = (event["duration_ms"] as? Double ?? Date().timeIntervalSince(turnStartedAt) * 1000) / 1000
            let cost = event["total_cost_usd"] as? Double
            let isError = (event["is_error"] as? Bool ?? false) || subtype.hasPrefix("error")
            var line = stopRequested ? "■ Interrompu" : isError ? "✗ Terminé avec une erreur" : "✓ Terminé"
            line += String(format: " en %.0f s", seconds)
            if let cost { line += String(format: " · %.2f $", cost) }
            append(AgentEntry(id: UUID().uuidString, kind: isError && !stopRequested ? .error : .result, text: line,
                              detail: isError && !stopRequested ? text : ""))
            if stopRequested {
                light = .error
                stopRequested = false
            } else {
                light = isError ? .error : (isViewed ? .idle : .finished)
            }
            onTurnEnded(self)
        default:
            break
        }
    }

    /// Les morceaux de texte pendant qu'il écrit (--include-partial-messages).
    private func applyStream(_ event: [String: Any], parent: String?) {
        switch event["type"] as? String {
        case "content_block_start":
            if (event["content_block"] as? [String: Any])?["type"] as? String == "text" {
                append(AgentEntry(id: UUID().uuidString, kind: .text, text: "", state: .running, parent: parent))
            }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any] ?? [:]
            if delta["type"] as? String == "text_delta", let piece = delta["text"] as? String,
               let index = entries.lastIndex(where: { $0.kind == .text && $0.parent == parent && $0.state == .running }) {
                entries[index].text += piece
            }
        default:
            break
        }
    }

    private func addTool(id: String, name: String, input: [String: Any], parent: String?) {
        toolNames[id] = name
        // Les tâches (TodoWrite ancien, TaskCreate/TaskUpdate récents) : la liste à cocher.
        switch name {
        case "TodoWrite":
            tasks = (input["todos"] as? [[String: Any]] ?? []).enumerated().map { index, todo in
                AgentTask(id: "\(index)", subject: todo["content"] as? String ?? "?", status: todo["status"] as? String ?? "pending")
            }
            return
        case "TaskCreate":
            taskIDsByToolUse[id] = input["subject"] as? String ?? "?"
            return
        case "TaskUpdate":
            if let taskID = (input["taskId"] as? String) ?? (input["taskId"] as? Int).map(String.init),
               let index = tasks.firstIndex(where: { $0.id == taskID }) {
                if let status = input["status"] as? String { tasks[index].status = status }
                if let subject = input["subject"] as? String { tasks[index].subject = subject }
            }
            return
        case "AskUserQuestion":
            // Agent de Capri : la carte de questions arrive par la demande d'autorisation.
            // Session VS Code / terminal (lecture seule) : on montre les questions, et la réponse au retour.
            if isExternal || replaying {
                let questions = AgentQuestion.parse(input)
                append(AgentEntry(id: id, kind: .question, text: questions.count > 1 ? "Claude a posé \(questions.count) questions" : "Claude a posé une question",
                                  tool: name, parent: parent, questions: questions))
            }
            return
        case "ExitPlanMode" where isExternal || replaying:
            append(AgentEntry(id: id, kind: .plan, text: "Plan proposé", tool: name, detail: input["plan"] as? String ?? "", parent: parent))
            return
        case "ExitPlanMode":
            return   // agent de Capri : la carte de plan arrive par la demande d'autorisation
        case "ToolSearch", "TaskList", "TaskGet":
            return   // de la tuyauterie interne, sans intérêt pour toi
        default:
            break
        }
        var entry = AgentEntry(id: id, kind: .tool, text: "", tool: name, state: .running, parent: parent)
        let describe = Self.describe(tool: name, input: input, folder: workingDirectory)
        entry.target = describe.target
        entry.detail = describe.detail
        entry.added = describe.added
        entry.removed = describe.removed
        append(entry)
    }

    private func finishTool(id: String, output: String, isError: Bool) {
        if let subject = taskIDsByToolUse.removeValue(forKey: id) {
            // « Task #3 created successfully » : on récupère le numéro de la tâche.
            let number = output.components(separatedBy: "#").dropFirst().first?.prefix { $0.isNumber }
            tasks.append(AgentTask(id: number.map(String.init) ?? "\(tasks.count + 1)", subject: subject, status: "pending"))
            return
        }
        guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
        // Question ou plan d'une session externe : la réponse donnée dans VS Code.
        if entries[index].kind == .question || entries[index].kind == .plan {
            entries[index].answer = Self.answerSummary(output)
            return
        }
        entries[index].state = isError ? .failed : .done
        // Bash : on garde la sortie (dépliable). Pour les autres, juste l'erreur s'il y en a une.
        if entries[index].tool == "Bash" || isError {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                entries[index].detail += (entries[index].detail.isEmpty ? "" : "\n\n") + String(trimmed.prefix(4000))
            }
        }
    }

    static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// Une ligne compacte par outil : la cible (fichier, commande…) et le détail dépliable.
    static func describe(tool: String, input: [String: Any], folder: String) -> (target: String, detail: String, added: Int, removed: Int) {
        func relative(_ path: String) -> String {
            path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count + 1)) : (path as NSString).abbreviatingWithTildeInPath
        }
        let path = (input["file_path"] as? String) ?? (input["path"] as? String) ?? (input["notebook_path"] as? String)
        switch tool {
        case "Bash":
            return (input["description"] as? String ?? "", "$ " + (input["command"] as? String ?? ""), 0, 0)
        case "Read":
            return (relative(path ?? "?"), "", 0, 0)
        case "Edit", "MultiEdit":
            let edits = (input["edits"] as? [[String: Any]]) ?? [input]
            var diff: [String] = [], added = 0, removed = 0
            for edit in edits {
                let old = (edit["old_string"] as? String ?? "").components(separatedBy: "\n")
                let new = (edit["new_string"] as? String ?? "").components(separatedBy: "\n")
                removed += old.count
                added += new.count
                diff += old.map { "- " + $0 } + new.map { "+ " + $0 } + [""]
            }
            return (relative(path ?? "?"), diff.joined(separator: "\n"), added, removed)
        case "Write":
            let lines = (input["content"] as? String ?? "").components(separatedBy: "\n")
            return (relative(path ?? "?"), lines.prefix(60).map { "+ " + $0 }.joined(separator: "\n"), lines.count, 0)
        case "Grep", "Glob":
            let pattern = input["pattern"] as? String ?? ""
            return ("« \(pattern) »" + (path.map { " dans " + relative($0) } ?? ""), "", 0, 0)
        case "WebFetch":
            return (input["url"] as? String ?? "", "", 0, 0)
        case "WebSearch":
            return (input["query"] as? String ?? "", "", 0, 0)
        case "Task", "Agent":
            return (input["description"] as? String ?? "sous-agent", input["prompt"] as? String ?? "", 0, 0)
        case "ExitPlanMode":
            return ("plan prêt", input["plan"] as? String ?? "", 0, 0)
        default:
            let first = input.values.compactMap { $0 as? String }.first ?? ""
            return (String(first.prefix(80)), "", 0, 0)
        }
    }

    /// Une session retrouvée après une relance : ses réglages d'origine, son identifiant, son état,
    /// et son historique relu dans le transcript. Écrire dans son onglet la relance (--resume).
    static func restored(_ saved: SavedAgent, transcript: [[String: Any]]) -> AgentRunner {
        let options = AgentOptions(model: saved.model, effort: saved.effort, mode: saved.mode, newWorktree: saved.newWorktree)
        let agent = AgentRunner(folder: saved.folder, repo: Git.info(for: saved.folder), options: options, title: saved.title)
        agent.usePersona = saved.persona
        agent.sessionID = saved.sessionID
        agent.workingDirectory = saved.workingDirectory
        agent.startedAt = saved.createdAt
        agent.replaying = true
        for line in transcript { agent.applyTranscript(line) }
        agent.replaying = false
        let title = saved.title
        agent.title = title                       // le titre d'origine (pas celui d'une IA)
        agent.lastActivity = saved.lastActivity
        agent.light = AgentLight.restored(saved.state)
        if agent.light == .interrupted {
            agent.entries.append(AgentEntry(id: UUID().uuidString, kind: .notice,
                                            text: "⏸ Interrompue quand Capri s'est fermée. « Reprendre » la relance là où elle s'était arrêtée."))
        }
        return agent
    }

    /// L'état à enregistrer dans agents.json.
    func saved(tabOpen: Bool, selected: Bool) -> SavedAgent? {
        guard let sessionID else { return nil }
        return SavedAgent(sessionID: sessionID, folder: folder, workingDirectory: workingDirectory, title: title,
                          model: options.model, effort: options.effort, mode: mode, persona: usePersona,
                          newWorktree: options.newWorktree, createdAt: startedAt, lastActivity: lastActivity,
                          state: light.stored, tabOpen: tabOpen, selected: selected)
    }

    private func append(_ entry: AgentEntry) {
        if !replaying { lastActivity = Date() }
        entries.append(entry)
        // On garde le journal raisonnable (les très longues sessions).
        if entries.count > 600 { entries.removeFirst(entries.count - 600) }
    }

    // MARK: Autorisations (comme l'extension VS Code)

    /// Le CLI demande s'il peut utiliser un outil : SEULEMENT ce que tes règles (utilisateur, projet,
    /// local) et le mode ne permettent pas déjà. On affiche sa demande telle quelle, avec ses choix.
    private func showPermission(requestID: String, request: [String: Any]) {
        let tool = request["tool_name"] as? String ?? "?"
        let input = request["input"] as? [String: Any] ?? [:]
        // Claude propose son plan (mode Plan) : une carte avec le plan et les choix de l'extension.
        if tool == "ExitPlanMode" {
            let entryID = UUID().uuidString
            append(AgentEntry(id: entryID, kind: .plan, text: "Claude propose ce plan", tool: tool, detail: input["plan"] as? String ?? "",
                              choices: AgentGate.planChoices))
            pendingRequests[entryID] = (requestID, input, [])
            light = .waiting
            onNeedsPermission(self)
            return
        }
        // Claude te pose des questions : une carte avec les options, comme dans l'extension.
        // Les réponses repartent dans `updatedInput.answers` ({question: réponse}).
        if tool == "AskUserQuestion" {
            let entryID = UUID().uuidString
            let questions = AgentQuestion.parse(input)
            append(AgentEntry(id: entryID, kind: .question, text: questions.count > 1 ? "Claude te pose \(questions.count) questions" : "Claude te pose une question",
                              tool: tool, questions: questions))
            pendingRequests[entryID] = (requestID, input, [])
            light = .waiting
            onNeedsPermission(self)
            return
        }
        let suggestions = request["permission_suggestions"] as? [[String: Any]] ?? []
        let describe = Self.describe(tool: tool, input: input, folder: workingDirectory)
        var question = AgentGate.question(tool: tool, input: input, target: describe.target)
        if let blocked = request["blocked_path"] as? String { question += "\n(hors du dossier : \((blocked as NSString).abbreviatingWithTildeInPath))" }
        let entryID = UUID().uuidString
        append(AgentEntry(id: entryID, kind: .permission, text: question, tool: tool, target: describe.target,
                          detail: describe.detail, added: describe.added, removed: describe.removed,
                          choices: AgentGate.choices(suggestions: suggestions)))
        pendingRequests[entryID] = (requestID, input, suggestions)
        light = .waiting
        onNeedsPermission(self)
        // Pas de délai : comme Claude Code, il t'attend (lumière orange et alerte).
    }

    /// Un choix de carte : « Oui », « Oui, et ne plus demander… » (les suggestions du CLI, qu'il
    /// enregistre lui-même là où Claude Code les range), « Non », ou « Non » avec ce qu'il doit faire.
    func answer(_ entryID: String, with choice: String, message: String? = nil) {
        // Une question ou un plan ne se répond pas par « Oui » : ils ont leur propre carte.
        if let entry = entries.first(where: { $0.id == entryID }), entry.kind == .question || entry.kind == .plan {
            if choice == "Non" { answerQuestions(entryID, answers: nil) }
            return
        }
        guard let pending = pendingRequests.removeValue(forKey: entryID) else { return }
        if let index = entries.firstIndex(where: { $0.id == entryID }) {
            entries[index].answer = message.map { "\(choice) : \($0)" } ?? choice
        }
        var response: [String: Any]
        if choice == "Oui" {
            response = ["behavior": "allow", "updatedInput": pending.input]
        } else if choice.hasPrefix("Oui") {
            response = ["behavior": "allow", "updatedInput": pending.input, "updatedPermissions": pending.suggestions]
            // « toutes les modifs de la session » passe le mode en acceptEdits : on l'affiche.
            if let newMode = pending.suggestions.first(where: { $0["type"] as? String == "setMode" })?["mode"] as? String { mode = newMode }
        } else {
            let text = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            response = ["behavior": "deny", "message": text.isEmpty ? "Daniil a refusé cette action." : "Daniil a refusé, et te dit : \(text)"]
        }
        writeJSON(["type": "control_response",
                   "response": ["subtype": "success", "request_id": pending.requestID, "response": response]])
        if light == .waiting, pendingRequests.isEmpty { light = .working }
    }

    /// Cette carte attend-elle encore ta réponse ?
    func isPending(_ entryID: String) -> Bool { pendingRequests[entryID] != nil }

    var pendingPermission: AgentEntry? {
        entries.last { [.permission, .question, .plan].contains($0.kind) && $0.answer == nil && pendingRequests[$0.id] != nil }
    }

    /// Ta décision sur un plan : passer à l'action (en acceptant les modifs, ou en les validant une à
    /// une), ou continuer à planifier avec ta remarque. Comme l'extension : le mode change en même temps.
    func answerPlan(_ entryID: String, choice: String, feedback: String? = nil) {
        guard let pending = pendingRequests.removeValue(forKey: entryID) else { return }
        var response: [String: Any]
        switch choice {
        case AgentGate.planChoices[0]:
            response = ["behavior": "allow", "updatedInput": pending.input,
                        "updatedPermissions": [["type": "setMode", "mode": "acceptEdits", "destination": "session"]]]
            mode = "acceptEdits"
        case AgentGate.planChoices[1]:
            response = ["behavior": "allow", "updatedInput": pending.input,
                        "updatedPermissions": [["type": "setMode", "mode": "default", "destination": "session"]]]
            mode = "default"
        default:
            let text = feedback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            response = ["behavior": "deny", "message": text.isEmpty ? "Daniil veut continuer à planifier." : "Daniil veut continuer à planifier : \(text)"]
        }
        if let index = entries.firstIndex(where: { $0.id == entryID }) {
            entries[index].answer = feedback.map { "\(choice) : \($0)" } ?? choice
        }
        writeJSON(["type": "control_response",
                   "response": ["subtype": "success", "request_id": pending.requestID, "response": response]])
        if light == .waiting, pendingRequests.isEmpty { light = .working }
    }

    /// « Your questions have been answered: "Q"="R". … » → « R » (pour les sessions en lecture seule).
    static func answerSummary(_ output: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #""[^"]*"="([^"]*)""#) else { return output }
        let answers = regex.matches(in: output, range: NSRange(output.startIndex..., in: output)).compactMap {
            Range($0.range(at: 1), in: output).map { String(output[$0]) }
        }
        if !answers.isEmpty { return answers.joined(separator: " · ") }
        if output.contains("did not answer") { return "pas de réponse" }
        if output.contains("approved your plan") { return "plan approuvé" }
        return String(output.prefix(120))
    }

    /// Tes réponses aux questions de Claude : {question: réponse} (plusieurs choix séparés par des virgules).
    /// `nil` = « Passer » : Claude continue sans réponse, comme quand on ignore la question.
    func answerQuestions(_ entryID: String, answers: [String: String]?) {
        guard let pending = pendingRequests.removeValue(forKey: entryID) else { return }
        var input = pending.input
        var response: [String: Any]
        if let answers {
            input["answers"] = answers
            response = ["behavior": "allow", "updatedInput": input]
        } else {
            response = ["behavior": "deny", "message": "Daniil a choisi de ne pas répondre à ces questions."]
        }
        if let index = entries.firstIndex(where: { $0.id == entryID }) {
            entries[index].answer = answers.map { $0.sorted { $0.key < $1.key }.map { "\($0.value)" }.joined(separator: " · ") } ?? "ignoré"
        }
        writeJSON(["type": "control_response",
                   "response": ["subtype": "success", "request_id": pending.requestID, "response": response]])
        if light == .waiting, pendingRequests.isEmpty { light = .working }
    }

    /// Changer de mode pendant la session (comme Maj+Tab dans l'extension) : le CLI le prend tout de suite.
    func setMode(_ newMode: String) {
        guard !newMode.isEmpty, newMode != mode else { return }
        mode = newMode
        if process?.isRunning == true {
            writeJSON(["type": "control_request", "request_id": UUID().uuidString,
                       "request": ["subtype": "set_permission_mode", "mode": newMode]])
        }
        append(AgentEntry(id: UUID().uuidString, kind: .notice, text: "Mode : \(AgentOptions.label(of: newMode))"))
    }

    /// Maj+Tab : le mode suivant, dans l'ordre de l'extension.
    func cycleMode() {
        let order = ["default", "acceptEdits", "plan", "auto"]
        let next = order[((order.firstIndex(of: mode) ?? -1) + 1) % order.count]
        setMode(next)
    }

    static func decision(_ allow: Bool, input: [String: Any], message: String = "") -> String {
        let object: [String: Any] = allow ? ["behavior": "allow", "updatedInput": input] : ["behavior": "deny", "message": message]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Les choix d'autorisation (comme l'extension)

@MainActor
enum AgentGate {
    /// Les boutons d'une carte. Le 2e vient des suggestions du CLI (« ne plus demander pour cette
    /// commande dans ce projet », « toutes les modifs de la session »…), comme dans l'extension.
    static func choices(suggestions: [[String: Any]]) -> [String] {
        var choices = ["Oui"]
        if let label = suggestionLabel(suggestions) { choices.append(label) }
        choices += ["Non", "Non, et dire quoi faire…"]
        return choices
    }

    static func suggestionLabel(_ suggestions: [[String: Any]]) -> String? {
        for suggestion in suggestions {
            switch suggestion["type"] as? String {
            case "setMode" where suggestion["mode"] as? String == "acceptEdits":
                return "Oui, toutes les modifs de la session"
            case "addRules", "replaceRules":
                let rules = suggestion["rules"] as? [[String: Any]] ?? []
                guard let rule = rules.first else { continue }
                let tool = rule["toolName"] as? String ?? ""
                let content = rule["ruleContent"] as? String
                let place = (suggestion["destination"] as? String) == "session" ? "pour la session" : "dans ce projet"
                if let content, !content.isEmpty {
                    let short = content.count > 50 ? String(content.prefix(49)) + "…" : content
                    return "Oui, et ne plus demander « \(short) » \(place)"
                }
                return "Oui, et ne plus demander pour \(tool) \(place)"
            case "addDirectories":
                let dir = (suggestion["directories"] as? [String])?.first.map { ($0 as NSString).lastPathComponent } ?? "ce dossier"
                return "Oui, et autoriser \(dir)"
            default:
                continue
            }
        }
        return nil
    }

    /// Les choix de l'extension pour un plan.
    static let planChoices = ["Oui, et accepter les modifs", "Oui, en validant chaque modif", "Non, continuer à planifier"]

    static func question(tool: String, input: [String: Any], target: String) -> String {
        switch tool {
        case "Bash": return "Lancer cette commande ?" + (target.isEmpty ? "" : " (\(target))")
        case "Edit", "MultiEdit": return "Modifier \(target) ?"
        case "Write": return "Écrire \(target) ?"
        case "ExitPlanMode": return "Valider ce plan et passer à l'action ?"
        default: return "Utiliser \(tool) ?" + (target.isEmpty ? "" : " (\(target))")
        }
    }
}

// MARK: - Le mode par défaut

/// « Comme dans VS Code » : le mode de tes sessions de l'extension. Elle ne le range pas dans
/// settings.json ; on le lit donc dans le transcript de ta session VS Code la plus récente
/// (champ permissionMode), sinon permissions.defaultMode de ~/.claude/settings.json, sinon « default ».
enum AgentModes {
    static func resolveDefault() -> String {
        let fm = FileManager.default
        let projects = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let files = ((try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [])
            .flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }
            .filter { $0.pathExtension == "jsonl" }
            .sorted { modified($0) > modified($1) }
        for file in files.prefix(15) {
            if let mode = vscodeMode(in: file) { return mode }
        }
        if let data = try? Data(contentsOf: fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")),
           let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let mode = (settings["permissions"] as? [String: Any])?["defaultMode"] as? String {
            return mode
        }
        return "default"
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Le dernier permissionMode d'un transcript de l'extension VS Code (entrypoint claude-vscode).
    static func vscodeMode(in file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        guard text.contains("\"entrypoint\":\"claude-vscode\"") else { return nil }
        return lastMode(in: text)
    }

    static func lastMode(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""permissionMode":"([a-zA-Z]+)""#) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard let last = matches.last, let range = Range(last.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
