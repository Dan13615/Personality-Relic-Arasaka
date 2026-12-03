import AppKit
import Combine

/// Une session Claude Code qui n'a PAS été lancée par Capri (chat VS Code, terminal, arrière-plan),
/// vue par `claude agents --json` et par les hooks.
struct ExternalSession: Identifiable, Equatable {
    let sessionID: String
    var pid: Int32
    var cwd: String
    var kind: String
    var name: String
    var status: String          // busy, idle, waiting…
    var startedAt = Date.distantPast
    /// Vrai quand un hook Stop est arrivé et que tu ne l'as pas encore regardée.
    var finishedUnseen = false
    var id: String { sessionID }

    var light: AgentLight? {
        if status == "waiting" { return .waiting }
        if status == "busy" { return .working }
        if finishedUnseen { return .finished }
        return nil
    }
}

/// Tous les agents : ceux lancés par Capri (AgentRunner) et les sessions externes.
@MainActor
final class AgentManager: ObservableObject {
    @Published private(set) var agents: [AgentRunner] = []
    @Published private(set) var externals: [ExternalSession] = []
    private var settings: () -> CapriSettings
    private var subscriptions: [UUID: AnyCancellable] = [:]
    private var pollTimer: Timer?
    private var polling = false

    var onTurnEnded: (AgentRunner) -> Void = { _ in }
    var onNeedsPermission: (AgentRunner) -> Void = { _ in }

    init(settings: @escaping () -> CapriSettings) {
        self.settings = settings
    }

    /// Le `claude` des agents, s'il est déjà connu (lecture immédiate, jamais bloquante).
    /// nil tant que la recherche de démarrage n'est pas finie : voir `withClaude`.
    var executable: URL? { ClaudeCLI.shared.cached(settings: settings())?.url }

    /// Exécute `body` avec le chemin de `claude`. Tout de suite s'il est connu ; sinon on attend
    /// la fin de la recherche (en arrière-plan) puis on revient sur le fil principal.
    /// `missing` est appelé si aucun `claude` n'existe sur ce Mac.
    func withClaude(_ body: @escaping (URL) -> Void, missing: @escaping () -> Void = {}) {
        if let executable { body(executable); return }
        let current = settings()
        Task { @MainActor in
            if let url = await ClaudeCLI.shared.findURL(settings: current) { body(url) } else { missing() }
        }
    }

    /// Lance un agent dans un dossier.
    @discardableResult
    /// `attachments` : des fichiers joints (glisser-déposer ou 📎), voir Attachments.swift.
    func launch(folder: String, repo: GitRepoInfo?, options: AgentOptions, prompt: String, attachments: [URL] = [],
                extraDirectories: [String] = [], projectFile: String? = nil) -> AgentRunner? {
        var options = options
        // « Comme dans VS Code » : le mode de tes sessions de l'extension (auto, default…).
        if options.mode.isEmpty { options.mode = AgentModes.resolveDefault() }
        let agent = AgentRunner(folder: folder, repo: repo, options: options, title: AgentRunner.title(from: prompt))
        agent.usePersona = settings().agentPersona
        agent.extraDirectories = extraDirectories
        agent.projectFile = projectFile
        agents.insert(agent, at: 0)
        withClaude({ [weak self] executable in
            guard let self else { return }
            agent.onTurnEnded = { [weak self] in self?.onTurnEnded($0) }
            agent.onNeedsPermission = { [weak self] in self?.onNeedsPermission($0) }
            self.track(agent)
            agent.start(prompt: PromptAttachments.compose(prompt, attachments),
                        display: attachments.isEmpty ? nil : PromptAttachments.display(prompt, attachments),
                        executable: executable, mcpConfig: nil)
            log.notice("Agent lancé dans \(folder, privacy: .public)")
            // En parallèle : un vrai titre court (haiku), qui remplace les premiers mots du prompt.
            Task { @MainActor [weak self] in
                guard let title = await SessionTitle.suggest(for: prompt, executable: executable) else { return }
                agent.suggestTitle(title)
                self?.schedulePersist()
            }
        }, missing: {
            agent.apply(["type": "result", "is_error": true, "result": "claude introuvable", "duration_ms": 0.0])
        })
        return agent
    }

    func send(_ prompt: String, to agent: AgentRunner, attachments: [URL] = []) {
        // Jamais deux programmes sur la même session : si VS Code (ou un autre) l'a rouverte, on n'y écrit pas.
        if !agent.isRunning, let id = agent.sessionID, liveSessionIDs.contains(id) {
            agent.liveElsewhere = true
            return
        }
        withClaude { [weak self] executable in
            agent.send(PromptAttachments.compose(prompt, attachments),
                       display: attachments.isEmpty ? nil : PromptAttachments.display(prompt, attachments),
                       executable: executable, mcpConfig: nil)
            self?.schedulePersist()
        }
    }

    // MARK: Garder les sessions après une relance (agents.json)

    /// Où enregistrer (les tests utilisent un dossier à eux).
    var storeURL = AgentStore.defaultURL
    /// Les onglets du panneau de droite : identifiants des sessions ouvertes, et celle qui est affichée.
    var tabState: () -> (open: [String], selected: String?) = { ([], nil) }
    private var persistWork: DispatchWorkItem?
    /// Toutes les sessions que `claude agents --json` voit vivantes (dans VS Code, un terminal…).
    private(set) var liveSessionIDs: Set<String> = []

    /// Chaque changement d'un agent redessine le bandeau et le panneau, et sera enregistré.
    /// Durée et coût de chaque tour (usage.jsonl), pour les totaux par session et par jour.
    lazy var usage: UsageLog = {
        let log = UsageLog()
        usageSubscription = log.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return log
    }()
    private var usageSubscription: AnyCancellable?

    private func track(_ agent: AgentRunner) {
        agent.sessionUsage = usage.totals(session: agent.sessionID)
        agent.onUsage = { [weak self, weak agent] record in
            guard let self else { return }
            self.usage.append(record)
            agent?.sessionUsage = self.usage.totals(session: record.sessionID)
        }
        agent.onTurnEnded = { [weak self] in self?.onTurnEnded($0); self?.schedulePersist() }
        agent.onNeedsPermission = { [weak self] in self?.onNeedsPermission($0) }
        subscriptions[agent.id] = agent.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.schedulePersist()
        }
    }

    /// On enregistre au plus deux fois par seconde (un agent qui écrit change très souvent).
    func schedulePersist() {
        persistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.persistNow() } }
        persistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func persistNow() {
        let tabs = tabState()
        let list = agents.compactMap { agent -> SavedAgent? in
            guard let id = agent.sessionID else { return nil }
            return agent.saved(tabOpen: tabs.open.contains(id), selected: tabs.selected == id)
        }
        AgentStore.save(list, to: storeURL)
    }

    /// Au lancement : les sessions enregistrées reviennent (sans programme : écrire dans leur onglet
    /// les relance avec --resume). Renvoie celles dont l'onglet était ouvert, et celle qui était affichée.
    @discardableResult
    func restore() -> (tabs: [AgentRunner], selected: AgentRunner?) {
        var tabs: [AgentRunner] = []
        var selected: AgentRunner?
        for saved in AgentStore.load(from: storeURL) where !agents.contains(where: { $0.sessionID == saved.sessionID }) {
            let transcript = Self.transcriptURL(sessionID: saved.sessionID).map { Self.readTranscript($0) } ?? []
            let agent = AgentRunner.restored(saved, transcript: transcript)
            track(agent)
            // Son claude tourne peut-être encore (Capri fermée pendant qu'il travaillait) : on se rebranche.
            if let host = saved.hostDirectory { agent.reattach(hostDirectory: host) }
            agents.append(agent)
            if saved.tabOpen { tabs.append(agent) }
            if saved.selected { selected = agent }
        }
        agents.sort { $0.lastActivity > $1.lastActivity }
        // Les gardiens d'agents finis pendant que Capri était fermée : leurs fichiers ne servent plus.
        AgentHost.cleanStale(keeping: Set(agents.compactMap(\.hostDirectory)))
        if !agents.isEmpty { log.notice("Sessions retrouvées : \(self.agents.count)") }
        return (tabs, selected)
    }

    /// Les lignes d'un transcript (la fin : 3 Mo au plus, sans la ligne coupée).
    nonisolated static func readTranscript(_ url: URL) -> [[String: Any]] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > 3_000_000 ? size - 3_000_000 : 0
        try? handle.seek(toOffset: start)
        var data = (try? handle.readToEnd()) ?? Data()
        if start > 0, let newline = data.firstIndex(of: 0x0A) { data = Data(data[(newline + 1)...]) }
        return data.split(separator: 0x0A).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }

    /// ✕ : ferme le programme et retire l'agent de la liste (la session reste reprenable dans claude).
    func remove(_ agent: AgentRunner) {
        agent.terminate()
        subscriptions[agent.id] = nil
        agents.removeAll { $0.id == agent.id }
        persistNow()
    }

    // MARK: Voir une session externe (VS Code, terminal) dans le panneau de droite

    /// Les vues en lecture seule des sessions externes, par identifiant de session.
    private var viewers: [String: AgentRunner] = [:]
    private var tails: [String: (handle: FileHandle, buffer: Data)] = [:]
    private var tailTimer: Timer?

    /// Le transcript d'une session : ~/.claude/projects/<dossier encodé>/<session>.jsonl.
    /// On le cherche par son nom (l'encodage du dossier est interne à Claude Code).
    nonisolated static func transcriptURL(sessionID: String) -> URL? {
        let projects = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return folders.map { $0.appendingPathComponent(sessionID + ".jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Une vue en direct (lecture seule) d'une session externe, nourrie par son transcript.
    func viewer(for session: ExternalSession) -> AgentRunner? {
        if let existing = viewers[session.sessionID] { return existing }
        guard let url = Self.transcriptURL(sessionID: session.sessionID),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let repo = Git.info(for: session.cwd)
        let viewer = AgentRunner(folder: session.cwd, repo: repo, options: AgentOptions(), title: session.name)
        viewer.hostLabel = ProcessTree.hostApplication(of: session.pid)?.localizedName ?? (session.kind == "interactive" ? "Terminal" : session.kind)
        viewer.externalSessionID = session.sessionID
        subscriptions[viewer.id] = viewer.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // Les très longues sessions : on ne relit que la fin (3 Mo), en sautant la ligne coupée.
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > 3_000_000 ? size - 3_000_000 : 0
        try? handle.seek(toOffset: start)
        var buffer = (try? handle.readToEnd()) ?? Data()
        if start > 0, let newline = buffer.firstIndex(of: 0x0A) { buffer = Data(buffer[(newline + 1)...]) }
        viewers[session.sessionID] = viewer
        tails[session.sessionID] = (handle, Data())
        feed(buffer, to: session.sessionID)
        update(viewer, from: session)
        startTailing()
        log.notice("Vue de la session externe \(session.name, privacy: .public) (\(viewer.hostLabel ?? "?", privacy: .public))")
        return viewer
    }

    func closeViewer(_ viewer: AgentRunner) {
        guard let id = viewer.externalSessionID else { return }
        try? tails[id]?.handle.close()
        tails[id] = nil
        viewers[id] = nil
        subscriptions[viewer.id] = nil
        if viewers.isEmpty { tailTimer?.invalidate(); tailTimer = nil }
    }

    /// Toutes les secondes, on lit ce qui a été ajouté au transcript.
    private func startTailing() {
        guard tailTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (id, tail) in self.tails {
                    if let data = try? tail.handle.readToEnd(), !data.isEmpty { self.feed(data, to: id) }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tailTimer = timer
    }

    private func feed(_ data: Data, to id: String) {
        guard var tail = tails[id], let viewer = viewers[id] else { return }
        tail.buffer.append(data)
        while let newline = tail.buffer.firstIndex(of: 0x0A) {
            let line = tail.buffer[tail.buffer.startIndex..<newline]
            tail.buffer = Data(tail.buffer[(newline + 1)...])
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { viewer.applyTranscript(object) }
        }
        tails[id] = tail
    }

    private func update(_ viewer: AgentRunner, from session: ExternalSession) {
        viewer.setExternalLight(session.light ?? .idle)
        viewer.externalIdle = session.status != "busy" && session.status != "waiting"
    }

    /// « Continuer ici » : un agent de Capri qui reprend une COPIE de la session (--fork-session),
    /// avec l'historique de la vue au-dessus. La session de VS Code n'est jamais modifiée.
    @discardableResult
    func continueHere(_ viewer: AgentRunner, prompt: String, attachments: [URL] = []) -> AgentRunner? {
        guard let sessionID = viewer.externalSessionID else { return nil }
        var options = AgentOptions()
        options.mode = AgentModes.resolveDefault()
        let agent = AgentRunner(folder: viewer.folder, repo: viewer.repo, options: options, title: viewer.title)
        agent.usePersona = settings().agentPersona
        agent.seed(entries: viewer.entries + [AgentEntry(id: UUID().uuidString, kind: .notice,
                                                         text: "↳ Suite dans Capri (copie de la session \(viewer.hostLabel ?? ""))")],
                   tasks: viewer.tasks)
        track(agent)
        agents.insert(agent, at: 0)
        withClaude({ executable in
            agent.start(prompt: PromptAttachments.compose(prompt, attachments),
                        display: attachments.isEmpty ? nil : PromptAttachments.display(prompt, attachments),
                        executable: executable, mcpConfig: nil, forkFrom: sessionID)
        }, missing: {
            agent.apply(["type": "result", "is_error": true, "result": "claude introuvable", "duration_ms": 0.0])
        })
        return agent
    }

    /// Pour les tests : comme si `claude agents --json` voyait ces sessions vivantes.
    func markLiveForTest(_ ids: Set<String>) {
        liveSessionIDs = ids
        for agent in agents where !agent.isRunning { agent.liveElsewhere = agent.sessionID.map { ids.contains($0) } ?? false }
    }

    /// Pour les rendus PNG du self-test : un agent déjà rempli, sans programme derrière.
    func adoptForPreview(_ agent: AgentRunner) {
        subscriptions[agent.id] = agent.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        agents.insert(agent, at: 0)
    }

    func agent(id: String) -> AgentRunner? { agents.first { $0.id.uuidString == id } }

    /// Les agents encore actifs (pour la confirmation en quittant Capri).
    var running: [AgentRunner] { agents.filter { $0.isRunning && ($0.light == .working || $0.light == .waiting) } }

    /// Les sessions qui appartiennent à Capri : leurs hooks sont ignorés (Capri a sa propre alerte).
    /// Les sessions qu'un programme de Capri fait tourner en ce moment (leurs hooks sont ignorés,
    /// Capri a sa propre alerte). Une session restaurée sans programme n'en fait pas partie.
    func owns(sessionID: String) -> Bool { agents.contains { $0.sessionID == sessionID && $0.isRunning } }

    // MARK: Sessions externes

    /// Interroge `claude agents --json` toutes les 3 s tant qu'il y a des sessions, sinon toutes les 15 s.
    func startPolling() {
        guard pollTimer == nil else { return }
        poll()
        schedule(every: 3)
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func schedule(every seconds: TimeInterval) {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func poll() {
        // Pas encore de `claude` connu (recherche en cours) : on réessaiera au prochain tour.
        guard !polling, let executable else { return }
        polling = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = executable
            process.arguments = ["agents", "--json"]
            process.environment = ClaudeCLI.environment(for: executable)
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            var list: [[String: Any]] = []
            if (try? process.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                list = (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.polling = false
                    self.update(externals: list)
                }
            }
        }
    }

    private func update(externals list: [[String: Any]]) {
        liveSessionIDs = Set(list.compactMap { $0["sessionId"] as? String })
        // Une session restaurée rouverte ailleurs (VS Code…) : lecture seule dans Capri.
        for agent in agents where !agent.isRunning {
            let live = agent.sessionID.map { liveSessionIDs.contains($0) } ?? false
            if agent.liveElsewhere != live { agent.liveElsewhere = live }
        }
        var result: [ExternalSession] = []
        for item in list {
            guard let session = item["sessionId"] as? String, !owns(sessionID: session) else { continue }
            let pid = (item["pid"] as? NSNumber)?.int32Value ?? 0
            let previous = externals.first { $0.sessionID == session }
            var external = ExternalSession(sessionID: session, pid: pid, cwd: item["cwd"] as? String ?? "",
                                           kind: item["kind"] as? String ?? "", name: item["name"] as? String ?? "session",
                                           status: item["status"] as? String ?? "idle")
            external.finishedUnseen = previous?.finishedUnseen ?? false
            if let ms = item["startedAt"] as? Double { external.startedAt = Date(timeIntervalSince1970: ms / 1000) }
            if external.status == "busy" || external.status == "waiting" { external.finishedUnseen = false }
            result.append(external)
        }
        if result != externals { externals = result }
        refreshExternalSubagents(result)
        for session in result { if let viewer = viewers[session.sessionID] { update(viewer, from: session) } }
        schedule(every: result.isEmpty ? 15 : 3)
    }

    // MARK: Sous-agents des sessions externes (pour l'arbre du radar)

    /// Les sous-agents de chaque session externe, lus dans son transcript.
    @Published private(set) var externalSubagents: [String: [AgentSubagent]] = [:]
    /// Taille du transcript lors de la dernière lecture : on ne relit que s'il a grandi.
    private var subagentScanSizes: [String: UInt64] = [:]

    /// Relit (en arrière-plan) les transcripts qui ont changé depuis la dernière fois.
    private func refreshExternalSubagents(_ sessions: [ExternalSession]) {
        let known = subagentScanSizes
        let ids = sessions.map(\.sessionID)
        Task.detached(priority: .utility) {
            var scanned: [String: (size: UInt64, list: [AgentSubagent])] = [:]
            for id in ids {
                guard let url = Self.transcriptURL(sessionID: id),
                      let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
                      known[id] != size else { continue }
                scanned[id] = (size, SubagentTracker.scan(transcript: Self.readTranscript(url)))
            }
            let results = scanned   // une copie figée : on la passe au fil principal sans partage
            await MainActor.run { [weak self] in
                guard let self else { return }
                let alive = Set(ids)
                var lists = self.externalSubagents.filter { alive.contains($0.key) }
                self.subagentScanSizes = self.subagentScanSizes.filter { alive.contains($0.key) }
                for (id, result) in results {
                    lists[id] = result.list
                    self.subagentScanSizes[id] = result.size
                }
                if lists != self.externalSubagents { self.externalSubagents = lists }
            }
        }
    }

    /// Un hook est arrivé pour une session externe : on rafraîchit tout de suite, et un Stop allume le vert.
    func hookEvent(name: String, sessionID: String) {
        if name == "Stop", let index = externals.firstIndex(where: { $0.sessionID == sessionID }) {
            externals[index].status = "idle"
            externals[index].finishedUnseen = true
        }
        poll()
    }

    func markSeen(_ external: ExternalSession) {
        if let index = externals.firstIndex(where: { $0.id == external.id }) { externals[index].finishedUnseen = false }
    }

    // MARK: Pour le bandeau

    /// Les agents et sessions qui travaillent dans ce dossier (lumières sur les lignes du radar).
    func lights(for path: String) -> [AgentLight] {
        let mine = agents.filter { $0.folder == path || $0.workingDirectory == path || $0.workingDirectory.hasPrefix(path + "/.claude/worktrees/") }
            .map(\.light).filter { $0 != .idle }
        let others = externals.filter { $0.cwd == path }.compactMap(\.light)
        return mine + others
    }
}
