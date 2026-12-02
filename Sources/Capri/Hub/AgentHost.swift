import Foundation

// MARK: - Des agents qui survivent quand Capri se ferme
//
// Avant : `claude` était un enfant de Capri, branché par des « tuyaux » (pipes). Capri fermée,
// les tuyaux se cassaient et `claude` s'arrêtait.
//
// Maintenant, chaque agent a un petit « gardien » : un processus séparé (Capri elle-même lancée
// avec `--agent-host <dossier>`), détaché de Capri (setsid), qui lance `claude` et le relie à
// des FICHIERS au lieu de tuyaux :
//
//   dossier de l'agent (~/Library/Application Support/Capri/agents/<id>/)
//   ├── launch.json   ce qu'il faut lancer (programme, arguments, dossier, environnement)
//   ├── in            une « FIFO » (tube nommé) : Capri y écrit les messages pour claude
//   ├── out.jsonl     tout ce que claude écrit (stream-json), ligne par ligne
//   ├── err.log       ses messages d'erreur
//   ├── answered      les demandes d'autorisation auxquelles Capri a répondu
//   ├── claude.pid    le numéro du processus claude
//   └── exit          créé à la fin : le code de sortie
//
// Pourquoi cette approche (plutôt que, par exemple, garder Capri en vie en arrière-plan) :
// - le gardien ne fait presque rien, il ne peut pas planter à cause de l'interface ;
// - out.jsonl garde TOUT le flux : à la relance, Capri relit la fin et retrouve même une demande
//   d'autorisation arrivée pendant qu'elle était fermée ;
// - la FIFO est ouverte en lecture ET écriture par le gardien : claude ne voit jamais « fin de
//   l'entrée », même quand Capri n'est pas là pour écrire ;
// - pas de serveur, pas de port réseau : juste des fichiers dans ton dossier, lisibles à la main.

struct AgentLaunch: Codable {
    var executable: String
    var arguments: [String]
    var directory: String
    var environment: [String: String]
}

enum AgentHost {
    static var root: URL {
        let dir = CapriSettings.supportDirectory.appendingPathComponent("agents", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Au démarrage : efface les dossiers de gardiens dont claude est fini et que personne n'utilise.
    static func cleanStale(keeping used: Set<String>) {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs where !used.contains(dir.path) {
            let pid = (try? String(contentsOf: dir.appendingPathComponent("claude.pid"), encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let alive = pid.map { kill($0, 0) == 0 } ?? false
            if !alive { try? FileManager.default.removeItem(at: dir) }
        }
    }

    /// Le mode `Capri --agent-host <dossier>` : lance claude, attend sa fin, note le code de sortie.
    static func runHost(directory: String) -> Never {
        setsid()   // détaché de Capri : sa fermeture ne nous concerne plus
        signal(SIGHUP, SIG_IGN)
        let dir = URL(fileURLWithPath: directory)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("launch.json")),
              let launch = try? JSONDecoder().decode(AgentLaunch.self, from: data) else { exit(2) }
        // O_RDWR : on garde nous-mêmes un « écrivain » sur la FIFO, donc claude ne lit jamais de fin.
        let input = open(dir.appendingPathComponent("in").path, O_RDWR)
        let output = open(dir.appendingPathComponent("out.jsonl").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        let errors = open(dir.appendingPathComponent("err.log").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard input >= 0, output >= 0, errors >= 0 else { exit(3) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: launch.directory)
        process.environment = launch.environment
        process.standardInput = FileHandle(fileDescriptor: input)
        process.standardOutput = FileHandle(fileDescriptor: output)
        process.standardError = FileHandle(fileDescriptor: errors)
        do { try process.run() } catch {
            try? "\(error.localizedDescription)\n".write(to: dir.appendingPathComponent("err.log"), atomically: false, encoding: .utf8)
            try? "127".write(to: dir.appendingPathComponent("exit"), atomically: true, encoding: .utf8)
            exit(0)
        }
        try? "\(process.processIdentifier)".write(to: dir.appendingPathComponent("claude.pid"), atomically: true, encoding: .utf8)
        process.waitUntilExit()
        try? "\(process.terminationStatus)".write(to: dir.appendingPathComponent("exit"), atomically: true, encoding: .utf8)
        exit(0)
    }
}

/// Le lien entre un AgentRunner et son gardien : écrire vers claude, lire ce qu'il écrit, savoir
/// quand il s'arrête. Fonctionne pareil pour un agent qu'on vient de lancer et pour un agent
/// retrouvé après une relance de Capri (`reattach`).
@MainActor
final class AgentHostLink {
    let directory: URL
    var onData: (Data) -> Void = { _ in }
    var onExit: (Int32, String) -> Void = { _, _ in }

    private var input: FileHandle?
    private var output: FileHandle?
    private var source: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private var finished = false
    /// Les écritures passent par une file à part : un gros message (fichiers joints) peut attendre
    /// que claude lise, sans figer l'interface. Une seule file = l'ordre est garanti.
    private let writeQueue = DispatchQueue(label: "com.dan13615.capri.agent-write")

    private init(directory: URL) { self.directory = directory }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    // MARK: Lancer

    static func launch(_ launch: AgentLaunch) throws -> AgentHostLink {
        let dir = AgentHost.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard mkfifo(dir.appendingPathComponent("in").path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("out.jsonl").path, contents: nil)
        try JSONEncoder().encode(launch).write(to: dir.appendingPathComponent("launch.json"))
        let link = AgentHostLink(directory: dir)
        try link.openInput()
        let host = Process()
        host.executableURL = Bundle.main.executableURL
        host.arguments = ["--agent-host", dir.path]
        host.standardInput = FileHandle.nullDevice
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        link.startReading(fromEnd: false)
        return link
    }

    /// Un agent retrouvé après une relance de Capri : nil si son claude s'est arrêté entre-temps.
    static func reattach(_ path: String) -> AgentHostLink? {
        let link = AgentHostLink(directory: URL(fileURLWithPath: path))
        guard link.isAlive, (try? link.openInput()) != nil else { return nil }
        link.startReading(fromEnd: true)
        return link
    }

    private func openInput() throws {
        // O_RDWR sur une FIFO : s'ouvre tout de suite, même si personne ne lit encore.
        let fd = open(file("in").path, O_RDWR)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: État

    var claudePID: pid_t? {
        (try? String(contentsOf: file("claude.pid"), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// claude tourne encore (pas de fichier « exit », et son processus existe).
    var isAlive: Bool {
        guard !finished, !FileManager.default.fileExists(atPath: file("exit").path) else { return false }
        guard let pid = claudePID else { return FileManager.default.fileExists(atPath: file("launch.json").path) }
        return kill(pid, 0) == 0
    }

    // MARK: Lire

    private func startReading(fromEnd: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: file("out.jsonl")) else { return }
        if fromEnd { _ = try? handle.seekToEnd() }
        output = handle
        // Réveillé dès que le fichier grandit ; le minuteur sert de filet et surveille la fin.
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: handle.fileDescriptor, eventMask: [.extend, .write], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.drain() } }
        source.resume()
        self.source = source
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func drain() {
        guard let output, let data = try? output.readToEnd(), !data.isEmpty else { return }
        onData(data)
    }

    private func tick() {
        drain()
        guard !finished else { return }
        let exitFile = file("exit")
        if FileManager.default.fileExists(atPath: exitFile.path) {
            let status = Int32((try? String(contentsOf: exitFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? -1
            finish(status: status)
        } else if let pid = claudePID, kill(pid, 0) != 0 {
            finish(status: -1)   // disparu sans laisser de code (gardien tué…)
        }
    }

    private func finish(status: Int32) {
        drain()
        finished = true
        source?.cancel()
        source = nil
        timer?.invalidate()
        timer = nil
        let errors = (try? String(contentsOf: file("err.log"), encoding: .utf8)) ?? ""
        try? input?.close()
        input = nil
        onExit(status, String(errors.suffix(2000)))
        try? FileManager.default.removeItem(at: directory)   // plus besoin des fichiers
    }

    // MARK: Écrire

    func write(_ data: Data) {
        guard let input else { return }
        writeQueue.async { try? input.write(contentsOf: data) }
    }

    /// Une réponse d'autorisation : on la note, pour ne pas reposer la question après une relance.
    func noteAnswered(_ requestID: String) {
        if let handle = try? FileHandle(forWritingTo: file("answered")) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((requestID + "\n").utf8))
            try? handle.close()
        } else {
            try? (requestID + "\n").write(to: file("answered"), atomically: true, encoding: .utf8)
        }
    }

    /// Après une relance : les demandes d'autorisation restées sans réponse, et si le dernier tour
    /// est terminé (dernière ligne « result »).
    func unansweredRequests() -> (requests: [[String: Any]], turnFinished: Bool) {
        let answered = Set(((try? String(contentsOf: file("answered"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        let data = (try? Data(contentsOf: file("out.jsonl"))) ?? Data()
        var requests: [[String: Any]] = []
        var lastType = ""
        for line in data.split(separator: 0x0A) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let type = json["type"] as? String ?? ""
            if type != "stream_event" { lastType = type }
            if type == "control_request", let id = json["request_id"] as? String, !answered.contains(id) { requests.append(json) }
            if type == "result" { requests.removeAll() }   // un tour fini n'attend plus rien
        }
        return (requests, lastType == "result")
    }

    /// Se débrancher SANS arrêter claude (ce qui se passe quand Capri se ferme ; utile aux tests).
    func detach() {
        finished = true
        source?.cancel()
        source = nil
        timer?.invalidate()
        timer = nil
        try? input?.close()
        input = nil
    }

    /// Arrête claude (✕ sur l'agent, ou 2e Stop).
    func terminate() {
        if let pid = claudePID { kill(pid, SIGTERM) }
    }
}
