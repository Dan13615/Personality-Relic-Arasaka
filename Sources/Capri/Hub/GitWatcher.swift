import Foundation
import CoreServices   // FSEvents : être prévenu quand des fichiers changent sur le disque

// MARK: - Ce qu'on sait d'un dépôt

/// L'état git d'un dossier : sa branche, son avance/retard, ses fichiers modifiés.
struct GitRepoInfo: Equatable, Identifiable {
    enum Kind: Equatable {
        case main        // le dépôt « principal » (celui qui possède le dossier .git)
        case worktree    // un worktree lié : autre dossier, même historique (git worktree add)
        case submodule   // un sous-module : un dépôt rangé à l'intérieur d'un autre
    }

    /// Le dossier racine du dépôt (`git rev-parse --show-toplevel`).
    let path: String
    /// Le dossier git commun à tous ses worktrees (`--git-common-dir`). Deux worktrees du même
    /// dépôt ont le même : c'est lui qui permet de les regrouper.
    let commonDir: String
    /// Le dossier git propre à ce worktree (`--absolute-git-dir`).
    let gitDir: String
    let kind: Kind
    /// Pour un worktree : le dépôt principal. Pour un sous-module : le dépôt qui le contient.
    let parentPath: String?
    /// La branche, ou `nil` si HEAD est « détaché » (positionné sur un commit, pas sur une branche).
    let branch: String?
    let shortSHA: String
    /// Commits en avance / en retard sur la branche suivie (`nil` = pas de branche suivie).
    let ahead: Int?
    let behind: Int?
    /// Fichiers modifiés, ajoutés, supprimés ou non suivis.
    let changed: Int

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var branchLabel: String { branch ?? "détaché @\(shortSHA)" }
    var changedLabel: String { changed == 0 ? "propre" : changed == 1 ? "1 modifié" : "\(changed) modifiés" }
    var syncLabel: String? {
        var parts: [String] = []
        if let ahead, ahead > 0 { parts.append("↑\(ahead)") }
        if let behind, behind > 0 { parts.append("↓\(behind)") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// Un dépôt principal avec ses worktrees et ses sous-modules, comme on les affiche dans le radar.
struct GitRepoGroup: Equatable, Identifiable {
    let main: GitRepoInfo
    let worktrees: [GitRepoInfo]
    let submodules: [GitRepoInfo]
    var id: String { main.path }
    /// Tous les dossiers du groupe (pour retrouver à quel groupe appartient une fenêtre).
    var all: [GitRepoInfo] { [main] + worktrees + submodules }
}

/// Le résultat d'un tour de lecture git.
struct GitSnapshot: Equatable {
    var groups: [GitRepoGroup] = []
    /// Dossier ouvert dans VS Code → racine du dépôt qui le contient.
    var repoForFolder: [String: String] = [:]

    func repo(at path: String) -> GitRepoInfo? {
        for group in groups { if let hit = group.all.first(where: { $0.path == path }) { return hit } }
        return nil
    }
    func group(containing path: String) -> GitRepoGroup? {
        groups.first { $0.all.contains { $0.path == path } }
    }
}

// MARK: - Appeler git (en lecture seule)

enum Git {
    /// Lance `git` et renvoie sa sortie, ou `nil` en cas d'erreur.
    ///
    /// `GIT_OPTIONAL_LOCKS=0` : sans ça, `git status` réécrit parfois le fichier index pour y
    /// ranger des informations en cache. Le radar ne doit RIEN écrire dans tes dépôts.
    /// Un délai maximal évite qu'un dépôt bloqué (disque réseau…) fige le radar.
    static func run(_ arguments: [String], in directory: String, timeout: TimeInterval = 5) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"     // jamais de question (mot de passe…)
        environment["LC_ALL"] = "C"                   // messages en anglais, faciles à lire
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        // On lit TOUTE la sortie avant d'attendre la fin : sinon un gros résultat remplirait le
        // « tuyau » et git attendrait qu'on le vide… pendant qu'on attend qu'il finisse.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Lit l'état d'un dossier. `nil` s'il n'est pas dans un dépôt git.
    static func info(for folder: String) -> GitRepoInfo? {
        guard let paths = run(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--absolute-git-dir"], in: folder)?
            .split(separator: "\n").map(String.init), paths.count >= 3 else { return nil }
        let top = paths[0], common = standardize(paths[1]), gitDir = standardize(paths[2])
        let status = parseStatus(run(["status", "--porcelain=v2", "--branch"], in: top) ?? "")

        let kind: GitRepoInfo.Kind
        let parent: String?
        if let range = common.range(of: "/.git/modules/") {
            // Les sous-modules rangent leur historique dans <parent>/.git/modules/<nom>.
            kind = .submodule
            parent = String(common[..<range.lowerBound])
        } else if gitDir != common {
            kind = .worktree
            parent = common.hasSuffix("/.git") ? (common as NSString).deletingLastPathComponent : common
        } else {
            kind = .main
            parent = nil
        }
        return GitRepoInfo(path: top, commonDir: common, gitDir: gitDir, kind: kind, parentPath: parent,
                           branch: status.branch, shortSHA: status.shortSHA, ahead: status.ahead,
                           behind: status.behind, changed: status.changed)
    }

    struct Status: Equatable {
        var branch: String?
        var shortSHA = ""
        var ahead: Int?
        var behind: Int?
        var changed = 0
    }

    /// Lit la sortie de `git status --porcelain=v2 --branch`.
    /// Les lignes « # branch.… » décrivent la branche ; chaque autre ligne est un fichier.
    static func parseStatus(_ text: String) -> Status {
        var status = Status()
        for line in text.split(separator: "\n") {
            if line.hasPrefix("# branch.oid ") {
                status.shortSHA = String(line.dropFirst("# branch.oid ".count).prefix(7))
            } else if line.hasPrefix("# branch.head ") {
                let head = String(line.dropFirst("# branch.head ".count))
                status.branch = head == "(detached)" ? nil : head
            } else if line.hasPrefix("# branch.ab ") {
                // « # branch.ab +2 -1 » : 2 commits en avance, 1 en retard.
                let parts = line.split(separator: " ")
                if parts.count >= 4 {
                    status.ahead = Int(parts[2].dropFirst())
                    status.behind = Int(parts[3].dropFirst())
                }
            } else if !line.hasPrefix("#") {
                status.changed += 1
            }
        }
        return status
    }

    /// Les dossiers des worktrees d'un dépôt (`git worktree list --porcelain`).
    static func worktreePaths(of repo: String) -> [String] {
        parseWorktrees(run(["worktree", "list", "--porcelain"], in: repo) ?? "")
    }

    static func parseWorktrees(_ text: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            line.hasPrefix("worktree ") ? String(line.dropFirst("worktree ".count)) : nil
        }
    }

    /// Les sous-modules déclarés dans .gitmodules (lecture du fichier, rien n'est modifié).
    static func submodulePaths(of repo: String) -> [String] {
        guard FileManager.default.fileExists(atPath: repo + "/.gitmodules"),
              let text = run(["config", "--file", ".gitmodules", "--get-regexp", "\\.path$"], in: repo) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            return parts.count == 2 ? repo + "/" + parts[1] : nil
        }
    }

    static func standardize(_ path: String) -> String {
        // /private/tmp et /tmp sont le même dossier : on évite qu'un lien symbolique sépare un groupe.
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Lit l'état de tous les dossiers donnés et les range en groupes
    /// (dépôt principal → ses worktrees → ses sous-modules).
    static func snapshot(folders: [String]) -> GitSnapshot {
        var cache: [String: GitRepoInfo?] = [:]
        func cachedInfo(_ path: String) -> GitRepoInfo? {
            if let hit = cache[path] { return hit }
            let value = info(for: path)
            cache[path] = value
            if let value { cache[value.path] = value }
            return value
        }
        /// Le dépôt « tout en haut » : un worktree remonte à son principal, un sous-module à son parent.
        func root(of repo: GitRepoInfo, depth: Int = 0) -> GitRepoInfo {
            guard depth < 4, let parent = repo.parentPath, let up = cachedInfo(parent) else { return repo }
            return up.kind == .main ? up : root(of: up, depth: depth + 1)
        }

        var snapshot = GitSnapshot()
        var rootOrder: [String] = []
        // Les sous-modules vus dans les fenêtres, même si .gitmodules ne les déclare pas (ou plus).
        var seenSubmodules: [String: [String]] = [:]
        for folder in folders {
            guard let repo = cachedInfo(folder) else { continue }
            let top = root(of: repo)
            snapshot.repoForFolder[folder] = repo.path
            if !rootOrder.contains(top.path) { rootOrder.append(top.path) }
            if repo.kind == .submodule, !seenSubmodules[top.path, default: []].contains(repo.path) {
                seenSubmodules[top.path, default: []].append(repo.path)
            }
        }
        for rootPath in rootOrder {
            guard let main = cachedInfo(rootPath) else { continue }
            let worktrees = worktreePaths(of: rootPath)
                .filter { standardize($0) != main.path }
                .compactMap { cachedInfo($0) }
            var submodulePaths = submodulePaths(of: rootPath)
            for path in seenSubmodules[rootPath] ?? [] where !submodulePaths.contains(path) { submodulePaths.append(path) }
            let submodules = submodulePaths.compactMap { cachedInfo($0) }.filter { $0.kind == .submodule }
            snapshot.groups.append(GitRepoGroup(main: main, worktrees: worktrees, submodules: submodules))
        }
        return snapshot
    }
}

// MARK: - Surveillance

/// Garde à jour l'état git des dossiers ouverts dans VS Code, sans jamais bloquer l'interface.
///
/// - Tout le travail git se fait sur une file d'attente en arrière-plan (`queue`) ;
/// - FSEvents (le service de macOS qui signale les changements de fichiers) nous prévient quand
///   quelque chose bouge dans les dossiers .git : changement de branche (HEAD), commit (refs),
///   `git add` (index), worktree ajouté (worktrees/). On attend 0,5 s que ça se calme, puis on relit ;
/// - un tour de secours toutes les 30 s rattrape le reste (un fichier modifié dans l'éditeur ne
///   touche pas le dossier .git, donc FSEvents ne le voit pas).
final class GitWatcher {
    /// Appelé sur le fil principal à chaque nouvel état.
    var onUpdate: (GitSnapshot) -> Void = { _ in }

    private let queue = DispatchQueue(label: "com.dan13615.capri.git", qos: .utility)
    private var folders: [String] = []
    private var stream: FSEventStreamRef?
    private var watchedDirs: [String] = []
    private var debounce: DispatchWorkItem?
    private var fallbackTimer: DispatchSourceTimer?
    private var last = GitSnapshot()

    func start() {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 30, repeating: 30)
            timer.setEventHandler { [weak self] in self?.refreshNow() }
            timer.resume()
            fallbackTimer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            fallbackTimer?.cancel()
            fallbackTimer = nil
            stopStream()
            debounce?.cancel()
        }
    }

    /// Les dossiers à suivre ont changé (une fenêtre VS Code s'est ouverte, fermée…).
    func setFolders(_ newFolders: [String]) {
        queue.async { [self] in
            guard newFolders != folders else { return }
            folders = newFolders
            refreshNow()
        }
    }

    func refresh() { queue.async { [self] in refreshNow() } }

    // Toujours appelé depuis `queue`.
    private func refreshNow() {
        let snapshot = Git.snapshot(folders: folders)
        updateStream(for: snapshot)
        guard snapshot != last else { return }
        last = snapshot
        DispatchQueue.main.async { [weak self] in self?.onUpdate(snapshot) }
    }

    private func scheduleRefresh() {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshNow() }
        debounce = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: FSEvents

    /// On surveille le dossier git commun de chaque dépôt : il contient aussi les dossiers des
    /// worktrees (worktrees/…) et des sous-modules (modules/…).
    private func updateStream(for snapshot: GitSnapshot) {
        let dirs = Array(Set(snapshot.groups.map(\.main.commonDir))).sorted()
        guard dirs != watchedDirs else { return }
        stopStream()
        watchedDirs = dirs
        guard !dirs.isEmpty else { return }

        // FSEvents est une API en C : on lui passe `self` sous forme de pointeur brut, et la
        // fonction de rappel (qui ne peut rien capturer) le retransforme en objet Swift.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<GitWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            if list.prefix(count).contains(where: GitWatcher.isInteresting) { watcher.scheduleRefresh() }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, callback, &context, dirs as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        watchedDirs = []
    }

    /// Les objets (objects/) et les journaux (logs/) changent souvent et ne changent rien à ce
    /// qu'on affiche ; les fichiers *.lock sont temporaires (git écrit puis renomme).
    static func isInteresting(_ path: String) -> Bool {
        if path.contains("/objects/") || path.contains("/logs/") || path.hasSuffix(".lock") { return false }
        let name = (path as NSString).lastPathComponent
        return name == "HEAD" || name == "index" || name == "packed-refs" || name == "ORIG_HEAD"
            || path.contains("/refs/") || path.contains("/worktrees/") || name == "worktrees"
    }
}
