import AppKit

// MARK: - L'état des PR et de la CI, par branche (via `gh`)
//
// Si le programme GitHub `gh` est installé ET connecté (`gh auth status`), Capri lui demande,
// toutes les 2 minutes et pour chaque dépôt du radar :
// - les PR ouvertes (`gh pr list`) avec l'état de leurs vérifications ;
// - les derniers lancements de la CI (`gh run list`) pour les branches sans PR.
// Sinon, rien n'est affiché (pas d'erreur : c'est une option).
// Quand une branche passe à « CI cassée », Capri envoie une alerte (une fois par passage), mais
// SEULEMENT si elle te concerne :
// - ta PR : tu en es l'auteur, elle t'est assignée, ou on t'a demandé une revue ;
// - une PR qui ferme un ticket (issue) qui t'est assigné ;
// - ta branche : son dernier commit est de toi (ton e-mail git), ou tu l'as en local (radar) ;
// - un dépôt que tu as coché dans Réglages → Capri → « Toutes les alertes CI ».
// Ton identité vient de gh (`gh api user`) et de git (`user.email`) : rien n'est écrit en dur.
// Les badges ✓ ✗ ◐, eux, restent affichés pour toutes les branches : on ne filtre que les alertes.

struct BranchCI: Equatable {
    enum State: Equatable { case success, failure, running, none }
    var state: State = .none
    var prNumber: Int?
    var url: String?
    /// Te concerne : ta PR (auteur, assignée, revue demandée, liée à un ticket qui t'est assigné)
    /// ou ta branche (dernier commit de toi). Voir `CIWatcher.shouldAlert`.
    var mine = false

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
    /// Les dépôts (chemins) cochés « toutes les alertes CI » dans les Réglages.
    var allAlertsRepos: () -> Set<String> = { [] }
    /// Ton identifiant GitHub (demandé une fois), et tes tickets par dépôt (relus toutes les 10 min).
    private var login: String?
    private var issuesCache: [String: (date: Date, numbers: Set<Int>)] = [:]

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
        let knownLogin = login
        let staleIssues = issuesCache
        Task.detached(priority: .utility) {
            guard let gh = Self.ghPath(), Self.run(gh, ["auth", "status"], in: NSHomeDirectory()) != nil else {
                await MainActor.run { [weak self] in self?.available = false; self?.scanning = false }
                return
            }
            let login = knownLogin ?? Self.run(gh, ["api", "user", "--jq", ".login"], in: NSHomeDirectory())?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var result: [String: BranchCI] = [:]
            var issues: [String: (date: Date, numbers: Set<Int>)] = [:]
            for repo in repos {
                // Tes tickets : relus au plus toutes les 10 minutes (pas un appel de plus à chaque tour).
                var mine = staleIssues[repo.commonDir]
                if mine == nil || Date().timeIntervalSince(mine?.date ?? .distantPast) > 600 {
                    mine = (Date(), Self.assignedIssues(gh: gh, in: repo.path))
                }
                issues[repo.commonDir] = mine
                for (branch, status) in Self.fetch(gh: gh, in: repo.path, login: login, myIssues: mine?.numbers ?? []) {
                    result[repo.commonDir + "|" + branch] = status
                }
            }
            let fetchedIssues = issues
            await MainActor.run { [weak self] in
                self?.login = login.isEmpty ? nil : login
                self?.issuesCache = fetchedIssues
            }
            let fetched = result
            await MainActor.run { [weak self] in self?.apply(fetched, repos: repos) }
        }
    }

    private func apply(_ result: [String: BranchCI], repos: [GitRepoInfo]) {
        if firstScanDone {
            // Les branches que tu as en local (dépôts et worktrees du radar) te concernent aussi.
            let local = Set(repos.compactMap(Self.key))
            let chosen = allAlertsRepos()
            let chosenDirs = Set(repos.filter { chosen.contains($0.path) }.map(\.commonDir))
            for (key, status) in result where status.state == .failure && byBranch[key]?.state != .failure
                && Self.shouldAlert(status, isLocal: local.contains(key),
                                    repoChosen: chosenDirs.contains(String(key.split(separator: "|").first ?? ""))) {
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

    /// Une CI cassée mérite une alerte seulement si elle te concerne.
    nonisolated static func shouldAlert(_ status: BranchCI, isLocal: Bool, repoChosen: Bool) -> Bool {
        status.mine || isLocal || repoChosen
    }

    /// Les numéros des tickets ouverts qui te sont assignés dans ce dépôt.
    nonisolated static func assignedIssues(gh: String, in folder: String) -> Set<Int> {
        guard let text = run(gh, ["issue", "list", "--assignee", "@me", "--state", "open", "--limit", "100", "--json", "number"], in: folder),
              let issues = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { return [] }
        return Set(issues.compactMap { $0["number"] as? Int })
    }

    /// Les branches distantes dont le DERNIER commit est de toi (ton e-mail git) : lu en local, sans réseau.
    nonisolated static func myBranches(in folder: String) -> Set<String> {
        guard let email = Git.run(["config", "user.email"], in: folder)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !email.isEmpty,
              let refs = Git.run(["for-each-ref", "refs/remotes", "--format=%(refname:lstrip=3) %(authoremail)"], in: folder) else { return [] }
        return branchesByAuthor(refs, email: email)
    }

    /// « feature/x <moi@ex.fr> » → les branches dont l'e-mail est le tien. (Séparé pour les tests.)
    nonisolated static func branchesByAuthor(_ text: String, email: String) -> Set<String> {
        var result = Set<String>()
        for line in text.split(separator: "\n") {
            guard let space = line.lastIndex(of: " ") else { continue }
            let branch = String(line[..<space])
            let author = line[line.index(after: space)...].trimmingCharacters(in: CharacterSet(charactersIn: "<>")).lowercased()
            if author == email.lowercased(), branch != "HEAD" { result.insert(branch) }
        }
        return result
    }

    /// Ta PR : tu en es l'auteur, elle t'est assignée, on t'a demandé une revue, ou elle ferme un
    /// ticket qui t'est assigné.
    nonisolated static func isMine(pr: [String: Any], login: String, myIssues: Set<Int>) -> Bool {
        guard !login.isEmpty else { return false }
        func logins(_ key: String) -> [String] { (pr[key] as? [[String: Any]] ?? []).compactMap { $0["login"] as? String } }
        if (pr["author"] as? [String: Any])?["login"] as? String == login { return true }
        if logins("assignees").contains(login) || logins("reviewRequests").contains(login) { return true }
        let closes = (pr["closingIssuesReferences"] as? [[String: Any]] ?? []).compactMap { $0["number"] as? Int }
        return closes.contains { myIssues.contains($0) }
    }

    /// branche → état, pour un dépôt.
    nonisolated static func fetch(gh: String, in folder: String, login: String = "", myIssues: Set<Int> = []) -> [String: BranchCI] {
        var result: [String: BranchCI] = [:]
        let mine = myBranches(in: folder)
        // 1. Les derniers lancements de CI (le plus récent par branche).
        if let text = run(gh, ["run", "list", "--limit", "30", "--json", "headBranch,status,conclusion,url"], in: folder),
           let runs = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
            for item in runs {
                guard let branch = item["headBranch"] as? String, result[branch] == nil else { continue }
                result[branch] = BranchCI(state: runState(status: item["status"] as? String, conclusion: item["conclusion"] as? String),
                                          url: item["url"] as? String, mine: mine.contains(branch))
            }
        }
        // 2. Les PR ouvertes : leur numéro, et l'état de leurs vérifications (prioritaire).
        if let text = run(gh, ["pr", "list", "--state", "open", "--limit", "50", "--json", "number,url,headRefName,statusCheckRollup,author,assignees,reviewRequests,closingIssuesReferences"], in: folder),
           let prs = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
            for pr in prs {
                guard let branch = pr["headRefName"] as? String else { continue }
                let checks = rollup(pr["statusCheckRollup"] as? [[String: Any]] ?? [])
                result[branch] = BranchCI(state: checks == .none ? (result[branch]?.state ?? .none) : checks,
                                          prNumber: pr["number"] as? Int, url: pr["url"] as? String,
                                          mine: mine.contains(branch) || isMine(pr: pr, login: login, myIssues: myIssues))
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
