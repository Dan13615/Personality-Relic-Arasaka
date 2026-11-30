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

    var executable: URL? { ClaudeVersions.newest(settings: settings())?.0 }

    /// Lance un agent dans un dossier.
    @discardableResult
    func launch(folder: String, repo: GitRepoInfo?, options: AgentOptions, prompt: String) -> AgentRunner? {
        let agent = AgentRunner(folder: folder, repo: repo, options: options, title: AgentRunner.title(from: prompt))
        guard let executable else {
            agents.insert(agent, at: 0)
            agent.apply(["type": "result", "is_error": true, "result": "claude introuvable", "duration_ms": 0.0])
            return agent
        }
        agent.onTurnEnded = { [weak self] in self?.onTurnEnded($0) }
        agent.onNeedsPermission = { [weak self] in self?.onNeedsPermission($0) }
        // Chaque changement d'un agent fait se redessiner le bandeau et le panneau.
        subscriptions[agent.id] = agent.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        agents.insert(agent, at: 0)
        agent.start(prompt: prompt, executable: executable, mcpConfig: mcpConfig(for: agent))
        return agent
    }

    func send(_ prompt: String, to agent: AgentRunner) {
        guard let executable else { return }
        agent.send(prompt, executable: executable, mcpConfig: mcpConfig(for: agent))
    }

    /// ✕ : ferme le programme et retire l'agent de la liste (la session reste reprenable dans claude).
    func remove(_ agent: AgentRunner) {
        agent.terminate()
        subscriptions[agent.id] = nil
        agents.removeAll { $0.id == agent.id }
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
    func owns(sessionID: String) -> Bool { agents.contains { $0.sessionID == sessionID } }

    /// La config MCP qui branche l'outil `approve` de cet agent sur Capri (relais `Capri --mcp-server --agent <id>`).
    private func mcpConfig(for agent: AgentRunner) -> String? {
        guard agent.options.mode != "bypassPermissions" else { return nil }
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let config: [String: Any] = ["mcpServers": ["capri_agent": [
            "type": "stdio", "command": executable, "args": ["--mcp-server", "--agent", agent.id.uuidString],
        ]]]
        let data = (try? JSONSerialization.data(withJSONObject: config)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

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
        guard !polling, let executable else { return }
        polling = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = executable
            process.arguments = ["agents", "--json"]
            process.environment = ClaudeLocator.environment(for: executable)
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
        schedule(every: result.isEmpty ? 15 : 3)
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
