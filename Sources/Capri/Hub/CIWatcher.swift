import AppKit

// MARK: - L'état des PR et de la CI, par branche (via `gh`)
//
// Si le programme GitHub `gh` est installé ET connecté (`gh auth status`), Capri lui demande,
// toutes les 2 minutes et pour chaque dépôt du radar :
// - les PR ouvertes (`gh pr list`) avec l'état de leurs vérifications ;
// - les derniers lancements de la CI (`gh run list`) pour les branches sans PR.
// Sinon, rien n'est affiché (pas d'erreur : c'est une option).
// Quand une branche passe à « CI cassée », Capri envoie une alerte (une fois par passage).

struct BranchCI: Equatable {
    enum State: Equatable { case success, failure, running, none }
    var state: State = .none
    var prNumber: Int?
    var url: String?

    var symbol: String {
        switch state {
        case .success: return "✓"
        case .failure: return "✗"
        case .running: return "◐"
        case .none: return "·"
        }
    }
}

@MainActor
final class CIWatcher: ObservableObject {
    /// « dossier git commun|branche » → état. Le dossier git commun est le même pour tous les
    /// worktrees d'un dépôt (voir GitRepoInfo.commonDir).
    @Published private(set) var byBranch: [String: BranchCI] = [:]
    @Published private(set) var available = false
    /// Une branche vient de casser : (dépôt, branche, lien).
    var onBroken: (String, String, String?) -> Void = { _, _, _ in }
    /// Les dépôts à suivre (fourni par le radar).
    var repos: () -> [GitRepoInfo] = { [] }

    private var timer: Timer?
    private var scanning = false
    private var firstScanDone = false

    static func key(_ repo: GitRepoInfo) -> String? { repo.branch.map { repo.commonDir + "|" + $0 } }

    func status(for repo: GitRepoInfo) -> BranchCI? {
        guard let key = Self.key(repo), let status = byBranch[key], status.state != .none || status.prNumber != nil else { return nil }
        return status
    }

    func start() {
        guard timer == nil else { return }
        scan()
        let timer = Timer(timeInterval: 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.scan() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func scan() {
        guard !scanning else { return }
        scanning = true
        // Un dépôt par dossier git commun (les worktrees partagent le même GitHub).
        var seen = Set<String>()
        let repos = repos().filter { seen.insert($0.commonDir).inserted }
        Task.detached(priority: .utility) {
            guard let gh = Self.ghPath(), Self.run(gh, ["auth", "status"], in: NSHomeDirectory()) != nil else {
                await MainActor.run { [weak self] in self?.available = false; self?.scanning = false }
                return
            }
            var result: [String: BranchCI] = [:]
            for repo in repos {
                for (branch, status) in Self.fetch(gh: gh, in: repo.path) { result[repo.commonDir + "|" + branch] = status }
            }
            let fetched = result
            await MainActor.run { [weak self] in self?.apply(fetched, repos: repos) }
        }
    }

    private func apply(_ result: [String: BranchCI], repos: [GitRepoInfo]) {
        if firstScanDone {
            for (key, status) in result where status.state == .failure && byBranch[key]?.state != .failure {
                let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                let repoName = repos.first { $0.commonDir == parts.first }?.name ?? "dépôt"
                onBroken(repoName, parts.last ?? "", status.url)
            }
        }
        firstScanDone = true
        available = true
        scanning = false
        if result != byBranch { byBranch = result }
    }

    // MARK: gh (sur une file de fond)

    nonisolated static func ghPath() -> String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// branche → état, pour un dépôt.
    nonisolated static func fetch(gh: String, in folder: String) -> [String: BranchCI] {
        var result: [String: BranchCI] = [:]
        // 1. Les derniers lancements de CI (le plus récent par branche).
        if let text = run(gh, ["run", "list", "--limit", "30", "--json", "headBranch,status,conclusion,url"], in: folder),
           let runs = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
            for item in runs {
                guard let branch = item["headBranch"] as? String, result[branch] == nil else { continue }
                result[branch] = BranchCI(state: runState(status: item["status"] as? String, conclusion: item["conclusion"] as? String),
                                          url: item["url"] as? String)
            }
        }
        // 2. Les PR ouvertes : leur numéro, et l'état de leurs vérifications (prioritaire).
        if let text = run(gh, ["pr", "list", "--state", "open", "--limit", "50", "--json", "number,url,headRefName,statusCheckRollup"], in: folder),
           let prs = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
            for pr in prs {
                guard let branch = pr["headRefName"] as? String else { continue }
                let checks = rollup(pr["statusCheckRollup"] as? [[String: Any]] ?? [])
                result[branch] = BranchCI(state: checks == .none ? (result[branch]?.state ?? .none) : checks,
                                          prNumber: pr["number"] as? Int, url: pr["url"] as? String)
            }
        }
        return result
    }

    /// Un lancement de `gh run list` → état.
    nonisolated static func runState(status: String?, conclusion: String?) -> BranchCI.State {
        if status != "completed" { return .running }
        switch conclusion {
        case "success", "skipped", "neutral": return .success
        case "failure", "timed_out", "cancelled", "startup_failure", "action_required": return .failure
        default: return .none
        }
    }

    /// Les vérifications d'une PR → un seul état (une seule en échec = échec).
    nonisolated static func rollup(_ checks: [[String: Any]]) -> BranchCI.State {
        guard !checks.isEmpty else { return .none }
        var running = false
        for check in checks {
            let value = ((check["conclusion"] as? String) ?? (check["state"] as? String) ?? "").uppercased()
            let status = (check["status"] as? String ?? "COMPLETED").uppercased()
            if ["FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE", "ACTION_REQUIRED"].contains(value) { return .failure }
            if status != "COMPLETED" || value == "PENDING" || value.isEmpty { running = true }
        }
        return running ? .running : .success
    }

    nonisolated static func run(_ executable: String, _ arguments: [String], in folder: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: folder)
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["NO_COLOR"] = "1"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}
