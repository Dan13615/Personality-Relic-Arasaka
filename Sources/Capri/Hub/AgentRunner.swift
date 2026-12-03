import AppKit
import Combine

// (La recherche du programme `claude` est dans Chat/ClaudeCLI.swift, partagée avec la bulle.)
// Ce fichier : l'ÉTAT d'un agent (ce que montre l'interface) et le pilotage du programme.
// Les options et la ligne de commande : AgentOptions.swift. Le décodage du flux : AgentStream.swift.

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
    /// Les sous-agents lancés par cette session (outil Task/Agent), voir Subagents.swift.
    @Published private(set) var subagents: [AgentSubagent] = []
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
    /// Un tour s'est terminé : sa durée et son coût (équivalent API), voir Usage.swift.
    var onUsage: (UsageRecord) -> Void = { _ in }
    /// Les totaux de cette session (tours, durée, coût), tenus à jour par AgentManager.
    @Published var sessionUsage = UsageTotals()
    /// Le coût cumulé annoncé par le programme `claude` en cours (remis à zéro à chaque lancement).
    private var cumulativeCost = 0.0
    var onNeedsPermission: (AgentRunner) -> Void = { _ in }
    /// Vrai quand sa vue d'avancée est ouverte : pas d'alerte, et la lumière verte passe au gris.
    var isViewed = false { didSet { if isViewed, light == .finished { light = .idle } } }

    /// Le lien vers son gardien (le processus qui garde `claude` en vie, voir AgentHost.swift).
    private var link: AgentHostLink?
    /// Le découpeur de la sortie en lignes JSON (voir AgentStream.swift).
    private var lines = StreamJSONLines()
    private var stopRequested = false
    /// Les demandes d'autorisation en attente : carte → (identifiant de la demande du CLI, outil, suggestions).
    private var pendingRequests: [String: (requestID: String, input: [String: Any], suggestions: [[String: Any]])] = [:]
    /// Le mode d'autorisation en cours (modifiable pendant la session, comme Maj+Tab dans l'extension).
    @Published private(set) var mode: String
    /// Où on en était dans le journal (gardé quand on change d'onglet), voir JournalScroll.
    var scrollMemory = JournalScroll.Memory()
    /// Les autres dépôts d'un projet (--add-dir), et le workspace du projet (voir Projects.swift).
    var extraDirectories: [String] = []
    var projectFile: String?
    /// La personnalité de Capri dans cette session (menu « Personnalité de Capri dans les sessions »).
    var usePersona = true
    private var toolNames: [String: String] = [:]          // tool_use_id → nom
    private var taskIDsByToolUse: [String: String] = [:]   // tool_use_id de TaskCreate → sujet
    private var stderrTail = ""
    /// Vrai quand Claude Code a nommé la session lui-même : ce nom passe avant celui de haiku.
    private var titleFromClaudeCode = false

    /// Le titre court proposé par SessionTitle (haiku). Ignoré si Claude Code a déjà donné un nom.
    func suggestTitle(_ suggested: String) {
        guard !titleFromClaudeCode, !suggested.isEmpty else { return }
        title = suggested
    }

    init(folder: String, repo: GitRepoInfo?, options: AgentOptions, title: String) {
        self.folder = folder
        self.repo = repo
        self.options = options
        self.title = title
        self.workingDirectory = folder
        self.mode = options.mode
    }

    // MARK: Lancement et relance

    /// `display` : ce qu'on montre dans le journal quand il diffère de ce qu'on envoie
    /// (fichiers joints : on montre « 📎 nom », on envoie leur contenu).
    func start(prompt: String, display: String? = nil, executable: URL, mcpConfig: String?, forkFrom: String? = nil) {
        append(AgentEntry(id: UUID().uuidString, kind: .prompt, text: display ?? prompt))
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
                                                                                  resume: forkFrom, fork: forkFrom != nil,
                                                                                  addDirs: self.extraDirectories))
                    self.write(prompt)
                }
            }
        }
    }

    /// Une relance (message de suivi). Si le programme est fermé, on le relance avec --resume.
    func send(_ prompt: String, display: String? = nil, executable: URL, mcpConfig: String?) {
        append(AgentEntry(id: UUID().uuidString, kind: .prompt, text: display ?? prompt))
        if !isRunning {
            guard let sessionID else { fail("Session introuvable : impossible de reprendre."); return }
            let context = Self.context(folder: folder, repo: repo, changedFiles: [], persona: usePersona)
            var current = options
            current.mode = mode
            launch(executable: executable, arguments: Self.arguments(options: current, title: title, context: context,
                                                                     mcpConfig: mcpConfig, worktreeName: nil, resume: sessionID,
                                                                     addDirs: extraDirectories),
                   directory: workingDirectory)
        }
        write(prompt)
    }

    /// Lance `claude` par son gardien (voir AgentHost.swift) : il survit à la fermeture de Capri.
    private func launch(executable: URL, arguments: [String], directory: String? = nil) {
        let launch = AgentLaunch(executable: executable.path, arguments: arguments, directory: directory ?? folder,
                                 environment: ClaudeCLI.environment(for: executable))
        do {
            attach(try AgentHostLink.launch(launch))
        } catch {
            fail("Impossible de lancer claude : \(error.localizedDescription)")
            return
        }
        cumulativeCost = 0
        stopRequested = false
    }

    /// Branche les rappels du gardien (données, fin) sur cet agent.
    private func attach(_ link: AgentHostLink) {
        link.onData = { [weak self] data in self?.receive(data) }
        link.onExit = { [weak self] status, errors in
            self?.stderrTail = errors
            self?.ended(status: status)
        }
        self.link = link
        isRunning = true
    }

    /// Après une relance de Capri : se rebrancher sur son claude s'il tourne encore.
    /// Les demandes d'autorisation arrivées pendant l'absence de Capri sont réaffichées.
    func reattach(hostDirectory: String) {
        guard let link = AgentHostLink.reattach(hostDirectory) else { return }
        attach(link)
        let state = link.unansweredRequests()
        // Les entrées « ⏸ Interrompue… » n'ont plus de sens : il travaille toujours.
        entries.removeAll { $0.kind == .notice && $0.text.hasPrefix("⏸") }
        light = state.turnFinished ? .idle : .working
        for request in state.requests { apply(request) }
        append(AgentEntry(id: UUID().uuidString, kind: .notice, text: "↻ Toujours en marche : Capri s'est reconnectée."))
    }

    /// Le dossier de son gardien (enregistré dans agents.json pour se reconnecter après une relance).
    var hostDirectory: String? { isRunning ? link?.directory.path : nil }

    private func write(_ prompt: String) {
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": prompt]]]]
        writeJSON(message)
        light = .working
        turnStartedAt = Date()
    }

    private func writeJSON(_ object: [String: Any]) {
        guard let link, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        link.write(data)
        // Une réponse d'autorisation est notée : après une relance, on ne la reposera pas.
        if object["type"] as? String == "control_response",
           let id = (object["response"] as? [String: Any])?["request_id"] as? String { link.noteAnswered(id) }
    }

    /// Stop : on interrompt le tour en cours (comme Échap dans le terminal). Un 2e Stop ferme le programme.
    func stop() {
        guard let link, isRunning else { return }
        if stopRequested {
            link.terminate()
            return
        }
        stopRequested = true
        writeJSON(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
        for entryID in Array(pendingRequests.keys) { answer(entryID, with: "Non", message: "Arrêté par Daniil.") }
        append(AgentEntry(id: UUID().uuidString, kind: .notice, text: "■ Interrompu"))
    }

    /// Ferme le programme (✕ sur l'agent). Quitter Capri, lui, ne l'arrête plus.
    func terminate() {
        link?.terminate()
    }

    private func ended(status: Int32) {
        isRunning = false
        link = nil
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

    /// Une ligne du transcript JSONL d'une session : décodée par AgentStreamDecoder, puis appliquée.
    func applyTranscript(_ line: [String: Any]) {
        for event in AgentStreamDecoder.decodeTranscript(line) { handle(event) }
    }

    // MARK: Lecture du flux

    /// Des octets arrivent de la sortie de `claude` : on les découpe en lignes JSON (StreamJSONLines),
    /// puis chaque ligne passe par `apply`.
    private func receive(_ data: Data) {
        for object in lines.feed(data) { apply(object) }
    }

    /// Une ligne stream-json : décodée (AgentStreamDecoder), puis appliquée à l'état affiché. (Public pour les tests.)
    func apply(_ json: [String: Any]) {
        let decoded = AgentStreamDecoder.decode(json)
        if let session = decoded.sessionID, sessionID == nil { sessionID = session }
        for event in decoded.events { handle(event) }
    }

    /// Le cœur : un événement → les changements visibles (journal, lumière, tâches, titre…).
    private func handle(_ event: AgentStreamEvent) {
        // L'arbre des sous-agents (on ne réécrit la liste que si elle change : chaque écriture
        // d'une propriété @Published redessine l'interface).
        var updated = subagents
        SubagentTracker.apply(event, to: &updated)
        if updated != subagents { subagents = updated }
        switch event {
        case .started(let cwd):
            workingDirectory = cwd
        case .titleChanged(let newTitle):
            title = newTitle
            titleFromClaudeCode = true
        case .turnSummary(let detail):
            lastSummary = detail
        case .permissionRequest(let requestID, let request):
            showPermission(requestID: requestID, request: request)
        case .textStarted(let parent):
            append(AgentEntry(id: UUID().uuidString, kind: .text, text: "", state: .running, parent: parent))
        case .textDelta(let piece, let parent):
            if let index = entries.lastIndex(where: { $0.kind == .text && $0.parent == parent && $0.state == .running }) {
                entries[index].text += piece
            }
        case .text(let text, let parent):
            // Le texte est déjà arrivé morceau par morceau (textDelta) : on remplace par la version complète.
            if let index = entries.lastIndex(where: { $0.kind == .text && $0.parent == parent && $0.state == .running }) {
                entries[index].text = text
                entries[index].state = .done
            } else if !text.isEmpty {
                append(AgentEntry(id: UUID().uuidString, kind: .text, text: text, parent: parent))
            }
        case .toolUse(let id, let name, let input, let parent):
            addTool(id: id, name: name, input: input, parent: parent)
        case .toolResult(let id, let output, let isError):
            finishTool(id: id, output: output, isError: isError)
        case .userPrompt(let prompt):
            append(AgentEntry(id: UUID().uuidString, kind: .prompt, text: prompt))
        case .turnEnded(let text, let durationMs, let cost, let isError):
            let seconds = (durationMs ?? Date().timeIntervalSince(turnStartedAt) * 1000) / 1000
            var line = stopRequested ? "■ Interrompu" : isError ? "✗ Terminé avec une erreur" : "✓ Terminé"
            line += String(format: " en %.0f s", seconds)
            let turnCost = UsageLog.turnCost(reported: cost, previousCumulative: cumulativeCost)
            if let cost { cumulativeCost = cost }
            if let turnCost { line += String(format: " · ≈ %.2f $ éq. API", turnCost) }
            if let sessionID, durationMs != nil {
                onUsage(UsageRecord(date: Date(), sessionID: sessionID, title: title, folder: folder, seconds: seconds, cost: turnCost))
            }
            append(AgentEntry(id: UUID().uuidString, kind: isError && !stopRequested ? .error : .result, text: line,
                              detail: isError && !stopRequested ? text : ""))
            if stopRequested {
                light = .error
                stopRequested = false
            } else {
                light = isError ? .error : (isViewed ? .idle : .finished)
            }
            onTurnEnded(self)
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
        agent.extraDirectories = saved.extraDirectories ?? []
        agent.projectFile = saved.projectFile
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
                          state: light.stored, tabOpen: tabOpen, selected: selected, hostDirectory: hostDirectory,
                          extraDirectories: extraDirectories.isEmpty ? nil : extraDirectories, projectFile: projectFile)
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
        if isRunning {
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
