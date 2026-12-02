import AppKit

// MARK: - Le ménage des worktrees d'agents
//
// « Nouveau worktree » crée un dossier dans <dépôt>/.claude/worktrees/<nom> avec sa propre branche.
// Quand l'agent a fini (ou que sa branche est fusionnée), ce dossier ne sert plus. Le ménage :
// - ne regarde QUE les worktrees d'agents (chemin contenant /.claude/worktrees/) ;
// - ne propose que ceux où aucun agent ne tourne ;
// - refuse par défaut ceux qui ont des changements non commités ou des commits non poussés
//   (comme `claude rm`) ; une case explicite permet de les forcer ;
// - supprime le dossier (`git worktree remove`) et, seulement si la branche est fusionnée,
//   la branche aussi (`git branch -d`, qui refuse une branche non fusionnée). Une branche non
//   fusionnée est GARDÉE : ses commits restent récupérables.

struct AgentWorktree: Identifiable, Equatable {
    let path: String
    let repo: String
    let branch: String?
    /// Fichiers modifiés ou nouveaux pas encore commités (perdus si on force).
    var uncommitted = 0
    /// Commits de la branche absents de tout dépôt distant (gardés dans la branche si on force).
    var unpushed = 0
    /// La branche est entièrement contenue dans la branche principale.
    var merged = false
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }

    /// Sans risque : rien de non commité ni de non poussé (ou tout est déjà fusionné).
    var isSafe: Bool { uncommitted == 0 && (unpushed == 0 || merged) }

    var riskLabel: String {
        var parts: [String] = []
        if uncommitted > 0 { parts.append("\(uncommitted) fichier\(uncommitted > 1 ? "s" : "") non commité\(uncommitted > 1 ? "s" : "") (perdus)") }
        if unpushed > 0 && !merged { parts.append("\(unpushed) commit\(unpushed > 1 ? "s" : "") non poussé\(unpushed > 1 ? "s" : "") (gardés dans la branche)") }
        return parts.joined(separator: ", ")
    }
}

enum WorktreeJanitor {
    static func isAgentWorktree(_ path: String) -> Bool { path.contains("/.claude/worktrees/") }

    /// Les worktrees d'agents de ces dépôts, avec leur état. Sur une file de fond (lance git).
    nonisolated static func scan(repos: [String], busy: Set<String>) -> [AgentWorktree] {
        var result: [AgentWorktree] = []
        for repo in Set(repos) {
            let list = Git.run(["worktree", "list", "--porcelain"], in: repo) ?? ""
            let main = defaultBranch(in: repo)
            for (path, branch) in parse(list) where isAgentWorktree(path) && !busy.contains(path) {
                guard FileManager.default.fileExists(atPath: path) else { continue }
                var worktree = AgentWorktree(path: path, repo: repo, branch: branch)
                worktree.uncommitted = (Git.run(["status", "--porcelain"], in: path) ?? "").split(separator: "\n").count
                if let branch {
                    worktree.unpushed = Int((Git.run(["rev-list", "--count", branch, "--not", "--remotes"], in: repo) ?? "0")
                        .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                    if let main, main != branch {
                        worktree.merged = Git.run(["merge-base", "--is-ancestor", branch, main], in: repo) != nil
                    }
                }
                result.append(worktree)
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    /// `git worktree list --porcelain` → (chemin, branche).
    static func parse(_ text: String) -> [(path: String, branch: String?)] {
        var result: [(String, String?)] = []
        for block in text.components(separatedBy: "\n\n") {
            var path: String?, branch: String?
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst("worktree ".count)) }
                if line.hasPrefix("branch ") { branch = String(line.dropFirst("branch refs/heads/".count)) }
            }
            if let path { result.append((path, branch)) }
        }
        return result
    }

    /// main, master, ou la branche par défaut du distant.
    nonisolated static func defaultBranch(in repo: String) -> String? {
        if let head = Git.run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: repo)?
            .trimmingCharacters(in: .whitespacesAndNewlines), let name = head.split(separator: "/").last {
            return String(name)
        }
        for name in ["main", "master"] where Git.run(["rev-parse", "--verify", "--quiet", name], in: repo) != nil { return name }
        return nil
    }

    /// Supprime un worktree (et sa branche si elle est fusionnée). Rend un message d'erreur, ou nil.
    nonisolated static func remove(_ worktree: AgentWorktree, force: Bool) -> String? {
        var arguments = ["worktree", "remove"]
        if force { arguments.append("--force") }
        arguments.append(worktree.path)
        let removed = AgentChangesModel.git(arguments, in: worktree.repo)
        guard removed.ok else { return removed.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        if worktree.merged, let branch = worktree.branch {
            _ = AgentChangesModel.git(["branch", "-d", branch], in: worktree.repo)
        }
        return nil
    }

    // MARK: Le dialogue

    /// Montre ce qui peut partir, demande confirmation, puis supprime. `done` reçoit le bilan.
    @MainActor
    static func run(repos: [String], busy: Set<String>, done: @escaping (String) -> Void) {
        Task.detached(priority: .userInitiated) {
            let found = scan(repos: repos, busy: busy)
            await MainActor.run { confirm(found, done: done) }
        }
    }

    @MainActor
    private static func confirm(_ found: [AgentWorktree], done: @escaping (String) -> Void) {
        let alert = NSAlert()
        guard !found.isEmpty else {
            alert.messageText = "Aucun worktree d'agent à ranger"
            alert.informativeText = "Rien dans .claude/worktrees/ des dépôts ouverts (hors agents en cours)."
            NSApp.activate()
            alert.runModal()
            return
        }
        let safe = found.filter(\.isSafe), risky = found.filter { !$0.isSafe }
        alert.messageText = "Ranger les worktrees d'agents terminés ?"
        var lines: [String] = []
        if !safe.isEmpty {
            lines.append("Sans risque (\(safe.count)) :")
            lines += safe.map { "  • \($0.name)" + ($0.merged ? " — fusionné, branche supprimée aussi" : "") }
        }
        if !risky.isEmpty {
            lines.append("")
            lines.append("Gardés, sauf si tu coches la case (\(risky.count)) :")
            lines += risky.map { "  • \($0.name) — \($0.riskLabel)" }
        }
        alert.informativeText = lines.joined(separator: "\n")
        var forceBox: NSButton?
        if !risky.isEmpty {
            let box = NSButton(checkboxWithTitle: "Forcer aussi ceux-là (les fichiers non commités seront perdus)", target: nil, action: nil)
            box.state = .off
            alert.accessoryView = box
            forceBox = box
        }
        alert.addButton(withTitle: "Ranger")
        alert.addButton(withTitle: "Annuler")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let force = forceBox?.state == .on
        let targets = safe + (force ? risky : [])
        Task.detached(priority: .userInitiated) {
            var errors: [String] = []
            for worktree in targets {
                if let error = remove(worktree, force: !worktree.isSafe) { errors.append("\(worktree.name) : \(error)") }
            }
            let summary = "🧹 \(targets.count - errors.count) worktree(s) rangé(s)" + (errors.isEmpty ? "" : " · échecs : " + errors.joined(separator: " ; "))
            await MainActor.run { done(summary) }
        }
    }
}
