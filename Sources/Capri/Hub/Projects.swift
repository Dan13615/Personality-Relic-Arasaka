import Foundation

// MARK: - Les projets : un ou plusieurs dépôts réunis dans un workspace VS Code
//
// Un « projet » de Capri EST un fichier `.code-workspace` de VS Code, rangé dans ton dossier de
// projets (~/Project par défaut, réglable dans Réglages → Capri). Pas de base de données à part :
// - VS Code ouvre le même fichier (bouton « Ouvrir dans VS Code ») ;
// - un workspace que tu as créé toi-même dans VS Code apparaît tout seul dans Capri ;
// - créer ou modifier un projet dans Capri écrit ce fichier.
//
// Format d'un workspace (du JSON « souple » : commentaires et virgules finales permis) :
//   { "folders": [ { "path": "dev-launcher/ped" }, … ], "settings": { … } }
// Les chemins relatifs partent du dossier du fichier.

struct CapriProject: Identifiable, Equatable {
    /// Le fichier .code-workspace.
    let file: URL
    /// Les dossiers du workspace, en chemins absolus.
    var folders: [String]
    var id: String { file.path }
    var name: String { file.deletingPathExtension().lastPathComponent }

    /// Où lancer une discussion : le dépôt principal du projet (le premier par défaut, modifiable
    /// dans le panneau). Les autres dépôts sont ajoutés avec --add-dir, comme l'extension VS Code
    /// dans un workspace à plusieurs dossiers.
    func workingDirectory(main: String?) -> String? {
        if let main, folders.contains(main) { return main }
        return folders.first
    }

    /// Les dépôts que la discussion doit voir en plus de son dossier de travail.
    func extraDirectories(main: String?) -> [String] {
        guard let cwd = workingDirectory(main: main) else { return [] }
        return folders.filter { $0 != cwd && !$0.hasPrefix(cwd + "/") }
    }

    static func commonAncestor(_ paths: [String]) -> String? {
        guard var common = paths.first.map({ ($0 as NSString).standardizingPath }) else { return nil }
        for path in paths.dropFirst().map({ ($0 as NSString).standardizingPath }) {
            while !(path == common || path.hasPrefix(common + "/")) {
                common = (common as NSString).deletingLastPathComponent
                if common == "/" || common.isEmpty { return nil }
            }
        }
        return common
    }
}

enum ProjectStore {
    // MARK: Lire

    /// Les workspaces : ceux du dossier des projets (et un niveau plus bas, ex.
    /// ~/Project/dev-launcher/dev.code-workspace) et ceux du dossier des workspaces de Capri.
    static func load(root: String, workspaces: String) -> [CapriProject] {
        let fm = FileManager.default
        var files: [URL] = []
        func scan(_ dir: URL, depth: Int) {
            for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [] {
                if item.pathExtension == "code-workspace" { files.append(item); continue }
                if depth > 0, !ignored.contains(item.lastPathComponent),
                   (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { scan(item, depth: depth - 1) }
            }
        }
        scan(URL(fileURLWithPath: (root as NSString).expandingTildeInPath), depth: 1)
        scan(URL(fileURLWithPath: (workspaces as NSString).expandingTildeInPath), depth: 0)
        var seen = Set<String>()
        return files.filter { seen.insert($0.standardizedFileURL.path).inserted }.compactMap(read)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Dossiers jamais fouillés (lourds, générés).
    static let ignored: Set<String> = ["node_modules", "build", ".build", "dist", "DerivedData", "Pods", "vendor", "target", ".venv", "venv"]

    static func read(_ file: URL) -> CapriProject? {
        guard let text = try? String(contentsOf: file, encoding: .utf8), let json = parseLoose(text) else { return nil }
        let base = file.deletingLastPathComponent().path
        let folders = (json["folders"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }.map { path -> String in
            let expanded = (path as NSString).expandingTildeInPath
            return expanded.hasPrefix("/") ? (expanded as NSString).standardizingPath
                : ((base as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
        }
        return CapriProject(file: file, folders: folders)
    }

    /// Le JSON « souple » de VS Code → du JSON strict : on retire les commentaires (// et /* */)
    /// et les virgules juste avant } ou ], sans toucher à ce qui est entre guillemets.
    static func parseLoose(_ text: String) -> [String: Any]? {
        var out = ""
        var chars = Array(text)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            if c == "," {
                // Virgule finale : le prochain caractère non blanc est } ou ].
                var j = i + 1
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if j < chars.count, chars[j] == "}" || chars[j] == "]" { i += 1; continue }
            }
            out.append(c)
            i += 1
        }
        chars = []
        return (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
    }

    // MARK: Écrire

    /// Crée un projet : <dossier des workspaces>/<nom>.code-workspace (dossier créé au besoin).
    /// Refuse d'écraser un fichier existant.
    static func create(name: String, folders: [String], in directory: String) throws -> CapriProject {
        let clean = try cleanName(name)
        let dir = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(clean + ".code-workspace")
        guard !FileManager.default.fileExists(atPath: file.path) else { throw ProjectError.exists(file.lastPathComponent) }
        try write(["folders": entries(folders, base: dir.path)], to: file)
        return CapriProject(file: file, folders: folders)
    }

    /// Change les dossiers d'un projet. TOUS les autres champs du workspace (settings, extensions,
    /// launch…) sont gardés tels quels ; seuls ses commentaires disparaissent (JSON standard).
    static func update(_ project: CapriProject, folders: [String]) throws -> CapriProject {
        let text = (try? String(contentsOf: project.file, encoding: .utf8)) ?? "{}"
        var json = parseLoose(text) ?? [:]
        json["folders"] = entries(folders, base: project.file.deletingLastPathComponent().path)
        try write(json, to: project.file)
        return CapriProject(file: project.file, folders: folders)
    }

    /// Renomme le fichier (même dossier). Les chemins relatifs restent bons.
    static func rename(_ project: CapriProject, to name: String) throws -> CapriProject {
        let clean = try cleanName(name)
        let file = project.file.deletingLastPathComponent().appendingPathComponent(clean + ".code-workspace")
        guard file != project.file else { return project }
        guard !FileManager.default.fileExists(atPath: file.path) else { throw ProjectError.exists(file.lastPathComponent) }
        try FileManager.default.moveItem(at: project.file, to: file)
        return CapriProject(file: file, folders: project.folders)
    }

    /// Supprimer = le fichier .code-workspace part à la Corbeille. Les dépôts ne sont JAMAIS touchés.
    static func trash(_ project: CapriProject) throws {
        try FileManager.default.trashItem(at: project.file, resultingItemURL: nil)
    }

    private static func cleanName(_ name: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        guard !clean.isEmpty else { throw ProjectError.emptyName }
        return clean
    }

    /// Chemins relatifs au fichier, comme VS Code (« ../dev-launcher/ped »).
    static func entries(_ folders: [String], base: String) -> [[String: String]] {
        folders.map { ["path": relativePath(from: base, to: $0)] }
    }

    static func relativePath(from base: String, to path: String) -> String {
        let from = (base as NSString).standardizingPath.split(separator: "/").map(String.init)
        let to = (path as NSString).standardizingPath.split(separator: "/").map(String.init)
        var shared = 0
        while shared < min(from.count, to.count), from[shared] == to[shared] { shared += 1 }
        // Rien en commun à part la racine du disque : on garde le chemin absolu.
        if shared <= 1 { return path }
        let up = Array(repeating: "..", count: from.count - shared)
        let result = (up + to[shared...]).joined(separator: "/")
        return result.isEmpty ? "." : result
    }

    private static func write(_ json: [String: Any], to file: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: file, options: .atomic)
    }

    // MARK: Les dépôts du dossier des projets

    /// Les dépôts git du dossier des projets, jusqu'à 3 niveaux. On ne descend jamais DANS un
    /// dépôt en fouillant les dossiers : ses sous-modules et worktrees sont demandés à git.
    /// Ignorés : dossiers cachés, node_modules, build… et les worktrees d'agents (.claude/worktrees).
    static func repositories(root: String) -> [String] {
        let fm = FileManager.default
        var repos: [String] = []
        func visit(_ path: String, depth: Int) {
            if fm.fileExists(atPath: path + "/.git") {
                repos.append(path)
                repos += Git.submodulePaths(of: path)
                repos += Git.worktreePaths(of: path).filter { $0 != path && !WorktreeJanitor.isAgentWorktree($0) }
                // Dépôts rangés directement DANS ce dépôt sans être des sous-modules (ignorés par lui,
                // ex. dev-launcher/ped) : on regarde seulement ses enfants directs, sans fouiller plus bas.
                for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] where !name.hasPrefix(".") && !ignored.contains(name) {
                    if fm.fileExists(atPath: path + "/" + name + "/.git") { repos.append(path + "/" + name) }
                }
                return
            }
            guard depth > 0 else { return }
            for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] where !name.hasPrefix(".") && !ignored.contains(name) {
                let child = path + "/" + name
                var dir: ObjCBool = false
                if fm.fileExists(atPath: child, isDirectory: &dir), dir.boolValue { visit(child, depth: depth - 1) }
            }
        }
        visit((root as NSString).expandingTildeInPath, depth: 3)
        var seen = Set<String>()
        return repos.map { ($0 as NSString).standardizingPath }.filter { seen.insert($0).inserted }
            .filter { $0 != (root as NSString).expandingTildeInPath }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    // MARK: Ce que Capri garde à part (jamais dans le workspace)

    /// ~/Library/Application Support/Capri/projects.json : pour chaque workspace, son dépôt
    /// principal (où démarrent les discussions).
    struct Meta: Codable, Equatable {
        var mainRepo: String?
    }

    static var metaURL: URL { CapriSettings.supportDirectory.appendingPathComponent("projects.json") }

    static func loadMeta(from url: URL = metaURL) -> [String: Meta] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Meta].self, from: data)) ?? [:]
    }

    static func saveMeta(_ meta: [String: Meta], to url: URL = metaURL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? encoder.encode(meta).write(to: url, options: .atomic)
    }

    enum ProjectError: LocalizedError {
        case emptyName, exists(String)
        var errorDescription: String? {
            switch self {
            case .emptyName: return "Donne un nom au projet."
            case .exists(let file): return "« \(file) » existe déjà dans le dossier des projets."
            }
        }
    }
}
