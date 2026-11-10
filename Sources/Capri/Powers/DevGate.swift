import Foundation

/// Le portier des pouvoirs de développeuse (lire, modifier des fichiers, lancer des commandes).
///
/// Règles (validées par Daniil) :
/// - périmètre : ~/Project seulement ; jamais de fichiers secrets ; jamais sudo ;
/// - automatique : lire et chercher dans ~/Project ; git status, diff, log, show, branch (lecture) ;
/// - tout ce qui écrit ou exécute → carte de confirmation dans la bulle, avec la commande complète
///   ou le fichier et un court diff ;
/// - « Toujours » reste étroit : par début de commande (`git commit`, `npm test`) ou par projet pour
///   les modifications de fichiers, jamais pour tout Bash ;
/// - toujours demander, sans « Toujours » : git push, tout ce qui détruit ou force (rm, reset --hard,
///   clean, branch -D, push --force, réécriture d'historique), les installations, et ce qui vise
///   un chemin hors de ~/Project.
enum DevGate {
    static var projectRoot: URL { FileGuard.resolve("~/Project") }

    // MARK: - Fichiers

    /// Le chemin est-il dans ~/Project, et pas un secret ?
    static func checkPath(_ path: String) -> Result<URL, FileGuard.GuardError> {
        let url = FileGuard.resolve(path)
        if FileGuard.isSecret(url) { return .failure(FileGuard.GuardError("« \(url.lastPathComponent) » est un fichier sensible : accès toujours refusé.")) }
        let root = projectRoot.path
        guard url.path == root || url.path.hasPrefix(root + "/") else {
            return .failure(FileGuard.GuardError("« \(path) » est hors de ~/Project : Capri ne travaille que dans tes projets."))
        }
        return .success(url)
    }

    /// Le projet d'un chemin : le premier dossier sous ~/Project (« EIP », « Capri »…).
    static func project(of url: URL) -> String {
        let parts = url.path.dropFirst(projectRoot.path.count).split(separator: "/")
        return parts.first.map(String.init) ?? "Project"
    }

    static func shortPath(_ url: URL) -> String {
        url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    /// Un court diff lisible pour la carte de confirmation.
    static func diff(tool: String, input: [String: Any], url: URL) -> String {
        func lines(_ text: String, prefix: String, max: Int) -> String {
            let all = text.components(separatedBy: "\n")
            let shown = all.prefix(max).map { prefix + $0 }
            return (shown + (all.count > max ? ["\(prefix)… (\(all.count - max) lignes de plus)"] : [])).joined(separator: "\n")
        }
        switch tool {
        case "Edit":
            let old = input["old_string"] as? String ?? ""
            let new = input["new_string"] as? String ?? ""
            let all = (input["replace_all"] as? Bool ?? false) ? " (toutes les occurrences)" : ""
            return "Modification\(all) :\n" + lines(old, prefix: "- ", max: 15) + "\n" + lines(new, prefix: "+ ", max: 15)
        case "MultiEdit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            return "\(edits.count) modification(s) :\n" + edits.prefix(4).map {
                lines($0["old_string"] as? String ?? "", prefix: "- ", max: 6) + "\n" + lines($0["new_string"] as? String ?? "", prefix: "+ ", max: 6)
            }.joined(separator: "\n⋯\n")
        default:   // Write
            let content = input["content"] as? String ?? ""
            let exists = FileManager.default.fileExists(atPath: url.path)
            return (exists ? "Remplace TOUT le fichier par :\n" : "Nouveau fichier :\n") + lines(content, prefix: "+ ", max: 20)
        }
    }

    // MARK: - Commandes

    /// Découpe une commande en morceaux (&&, ||, ;, |, retours à la ligne), chacun « normalisé ».
    static func segments(_ command: String) -> [String] {
        command.replacingOccurrences(of: "&&", with: "\n").replacingOccurrences(of: "||", with: "\n")
            .components(separatedBy: CharacterSet(charactersIn: ";|\n"))
            .map { normalize($0.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }

    /// Remplace les messages écrits avec « $(cat <<'EOF' … EOF) » (la façon habituelle d'écrire un
    /// message de commit sur plusieurs lignes) par un simple texte : ce n'est pas une sous-commande.
    static func sanitize(_ command: String) -> String {
        command.replacingOccurrences(of: #"\$\(cat <<-?'?([A-Z]+)'?\n[\s\S]*?\n\1\n?\s*\)"#,
                                     with: "MESSAGE", options: .regularExpression)
    }

    /// Retire les options globales de git avant la sous-commande :
    /// « git -C ~/Project/x -c a=b --no-pager commit -m x » → « git commit -m x ».
    /// (Sinon « Toujours » s'appliquerait à « git » tout entier.)
    static func normalize(_ segment: String) -> String {
        var words = segment.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.first == "git" else { return segment }
        let i = 1
        while i < words.count, words[i].hasPrefix("-") {
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(words[i]) {
                words.removeSubrange(i...min(i + 1, words.count - 1))   // l'option et sa valeur
            } else {
                words.remove(at: i)                                       // --no-pager, --git-dir=…, -P…
            }
        }
        return words.joined(separator: " ")
    }

    /// Un « cd » vers un dossier de ~/Project : sans effet sur la sécurité, on l'ignore pour le « Toujours ».
    static func isHarmlessCd(_ segment: String) -> Bool {
        segment == "cd" || (segment.hasPrefix("cd ") && pathOutsideProject(in: segment) == nil)
    }

    /// Les morceaux qui comptent (sans les « cd » dans tes projets).
    static func meaningfulSegments(_ command: String) -> [String] {
        segments(command).filter { !isHarmlessCd($0) }
    }

    /// Une commande « composée » (sous-commandes, variables…) : jamais de « Toujours » automatique.
    static func isComplex(_ command: String) -> Bool {
        command.contains("$(") || command.contains("`") || meaningfulSegments(command).count > 1 || command.contains(">")
    }

    enum BashKind: Equatable {
        case forbidden(String)       // refusé d'office (sudo…)
        case alwaysAsk(String)       // demande à chaque fois, pas de « Toujours » (raison)
        case ask(prefix: String?)    // demande ; « Toujours » possible pour ce début de commande
    }

    /// Motifs qui demandent TOUJOURS une confirmation (et leur explication).
    static let alwaysAskPatterns: [(pattern: String, reason: String)] = [
        (#"\bgit\s+push\b"#, "envoi (git push)"),
        (#"(^|[\s;&|])(rm|rmdir|shred|unlink)\s"#, "suppression"),
        (#"\bgit\s+reset\s+.*--hard"#, "git reset --hard (efface des modifications)"),
        (#"\bgit\s+clean\b"#, "git clean (supprime des fichiers)"),
        (#"\bgit\s+branch\s+.*(-d\b|--delete)"#, "suppression de branche"),   // (comparé en minuscules : couvre -d et -D)
        (#"\bgit\s+(rebase|filter-branch|filter-repo)\b|commit\s+.*--amend"#, "réécriture de l'historique"),
        (#"\bgit\s+checkout\s+(--\s|\.)|\bgit\s+restore\b"#, "annule des modifications non enregistrées"),
        (#"--force\b|\s-f\b"#, "action forcée"),
        (#"\b(brew|port)\s+(install|uninstall|upgrade|reinstall)\b"#, "installation (Homebrew)"),
        (#"\bnpm\s+(i|install|add)\s+.*(-g|--global)\b|\b(pnpm|yarn)\s+(global|add\s+-g)\b"#, "installation globale (npm)"),
        (#"\b(pip3?|pipx|gem|cargo|go)\s+install\b"#, "installation"),
        (#"\bcurl\b.*\|\s*(ba|z)?sh\b|\bwget\b.*\|\s*(ba|z)?sh\b"#, "exécute un script téléchargé"),
        (#"\bchmod\s+-R\b|\bchown\b"#, "changement de droits"),
        (#"\b(kill|killall|pkill)\b"#, "arrête des programmes"),
        (#"\bdd\s|\bmkfs\b|\bdiskutil\b"#, "opération disque"),
    ]

    static func classify(_ raw: String) -> BashKind {
        let command = sanitize(raw)
        // On cherche sur le texte brut ET sur la version normalisée (« git -C x push » → « git push »).
        let lower = (command + " ;; " + segments(command).joined(separator: " ; ")).lowercased()
        if lower.range(of: #"(^|[\s;&|(])(sudo|doas|su)\s"#, options: .regularExpression) != nil {
            return .forbidden("sudo est interdit")
        }
        for (pattern, reason) in alwaysAskPatterns where lower.range(of: pattern, options: .regularExpression) != nil {
            return .alwaysAsk(reason)
        }
        if let outside = pathOutsideProject(in: command) {
            return .alwaysAsk("vise \(outside), hors de ~/Project")
        }
        // Un « git » sans sous-commande reconnaissable ne mérite jamais de « Toujours ».
        let candidate = isComplex(command) ? nil : meaningfulSegments(command).first.flatMap(prefix(of:))
        return .ask(prefix: candidate == "git" ? nil : candidate)
    }

    /// Le début de commande retenu pour « Toujours » : `git commit`, `npm test`, `swift build`, `make`.
    static func prefix(of command: String) -> String? {
        let words = normalize(command).split(separator: " ").map(String.init)
        guard let first = words.first, !first.contains("=") else { return nil }   // « FOO=bar cmd » : pas de Toujours
        // Un 2e mot qui est une sous-commande (lettres, - ou :), pas une option ni un chemin.
        func isSubcommand(_ word: String) -> Bool {
            !word.hasPrefix("-") && word.allSatisfy { $0.isLetter || $0 == "-" || $0 == ":" }
        }
        guard words.count > 1, isSubcommand(words[1]) else { return first }
        // « npm run build » : on garde le nom du script (pas « npm run » qui autoriserait tous les scripts).
        if ["npm", "yarn", "pnpm", "bun"].contains(first), words[1] == "run", words.count > 2 {
            return words[0...2].joined(separator: " ")
        }
        return first + " " + words[1]
    }

    /// Un chemin absolu ou « ~/… » hors de ~/Project dans la commande (hors /dev/null et outils système).
    static func pathOutsideProject(in command: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let tokens = command.split(whereSeparator: { " \t=\"'".contains($0) }).map(String.init)
        for token in tokens where token.hasPrefix("/") || token.hasPrefix("~") || token.hasPrefix("..") {
            let path = token.hasPrefix("~") ? home + token.dropFirst() : token
            if ["/dev/null", "/dev/stdout", "/dev/stderr"].contains(path) { continue }
            if path.hasPrefix("/usr/") || path.hasPrefix("/bin/") || path.hasPrefix("/opt/homebrew/bin") { continue }
            if path.hasPrefix(projectRoot.path) { continue }
            return token
        }
        return nil
    }

    /// Une commande en LECTURE SEULE (pas de carte) : chaque morceau est `cd`, `pwd`, `ls`
    /// ou un git qui ne fait que regarder (status, diff, log, show, branch sans option), dans ~/Project.
    static func isReadOnly(_ raw: String) -> Bool {
        let command = sanitize(raw)
        guard !command.contains("$("), !command.contains("`"), !command.contains(">"),
              pathOutsideProject(in: command) == nil else { return false }
        let gitRead: Set<String> = ["status", "diff", "log", "show", "rev-parse", "blame", "shortlog", "describe"]
        return segments(command).allSatisfy { segment in
            let words = segment.split(separator: " ").map(String.init)
            guard let first = words.first else { return true }
            switch first {
            case "cd", "pwd", "ls": return true
            case "git":
                guard words.count > 1 else { return false }
                if gitRead.contains(words[1]) { return true }
                // « git branch » seul, ou avec -a / -v / --list : ça ne fait que lister.
                if words[1] == "branch" { return words.dropFirst(2).allSatisfy { ["-a", "-v", "-vv", "-r", "--list", "--all"].contains($0) } }
                return false
            default: return false
            }
        }
    }

    /// Une commande déjà autorisée « toujours » : chaque morceau commence par un début retenu.
    static func isAlwaysAllowed(_ raw: String, allowed: [String]) -> Bool {
        let command = sanitize(raw)
        let prefixes = allowed.filter { $0.hasPrefix("bash:") }.map { String($0.dropFirst(5)) }
        guard !prefixes.isEmpty, !command.contains("$("), !command.contains("`") else { return false }
        return meaningfulSegments(command).allSatisfy { segment in
            prefixes.contains { segment == $0 || segment.hasPrefix($0 + " ") }
        }
    }
}

// MARK: - Décision (appelée par le portier `approve`)

extension DevGate {
    static let readTools: Set<String> = ["Read", "Glob", "Grep", "LS", "NotebookRead"]
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    static func handles(_ tool: String) -> Bool {
        readTools.contains(tool) || editTools.contains(tool) || tool == "Bash"
    }

    /// La petite ligne affichée dans la bulle pendant l'action.
    static func startLine(tool: String, input: [String: Any]) -> String {
        let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String
        switch tool {
        case "Bash": return "⌨️ \((input["command"] as? String ?? "").prefix(80))"
        case _ where editTools.contains(tool): return "✏️ \(path.map { shortPath(FileGuard.resolve($0)) } ?? "fichier")…"
        case "Grep", "Glob": return "🔍 \(input["pattern"] as? String ?? "")…"
        default: return "📖 \(path.map { shortPath(FileGuard.resolve($0)) } ?? "")…"
        }
    }

    /// Décide pour un outil de dev. `ask` pose la question dans la bulle (avec délai).
    @MainActor
    static func decide(tool: String, input: [String: Any], always: [String],
                       ask: (String, [String]) async -> String?, remember: (String) -> Void) async -> (allow: Bool, line: String, message: String) {
        // 1. Lecture : automatique dans ~/Project, refusée ailleurs (et pour les secrets).
        if readTools.contains(tool) {
            let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String ?? projectRoot.path
            switch checkPath(path) {
            case .success(let url): return (true, "📖 \(shortPath(url))", "")
            case .failure(let error): return (false, "⛔️ \(error.message)", error.message + " Pour le Bureau, les Documents ou les Téléchargements, utilise read_file / search_files.")
            }
        }

        // 2. Modification de fichier : dans ~/Project seulement, avec le diff.
        if editTools.contains(tool) {
            let path = (input["file_path"] ?? input["notebook_path"]) as? String ?? ""
            let url: URL
            switch checkPath(path) {
            case .success(let u): url = u
            case .failure(let error): return (false, "⛔️ \(error.message)", error.message)
            }
            let project = project(of: url)
            let key = "edit:\(project)"
            if always.contains(key) { return (true, "✏️ \(shortPath(url)) (autorisé pour \(project))", "") }
            let question = "Capri veut modifier \(shortPath(url))\n" + diff(tool: tool, input: input, url: url)
            let toujours = "Toujours pour le projet \(project)"
            switch await ask(question, ["Autoriser une fois", toujours, "Refuser"]) {
            case "Autoriser une fois": return (true, "✏️ \(shortPath(url))", "")
            case toujours?:
                remember(key)
                return (true, "✏️ \(shortPath(url)) (toujours pour \(project))", "")
            case "Refuser": return (false, "⛔️ Modification refusée : \(shortPath(url))", "Daniil a refusé cette modification. N'insiste pas.")
            default: return (false, "⏱️ Sans réponse : \(shortPath(url)) non modifié", "Pas de réponse de Daniil : modification refusée.")
            }
        }

        // 3. Commande shell.
        let command = input["command"] as? String ?? ""
        let shown = "⌨️ \(command.prefix(80))"
        if isReadOnly(command) { return (true, shown, "") }   // lecture seule : pas de carte
        switch classify(command) {
        case .forbidden(let reason):
            return (false, "⛔️ \(reason)", "Refusé : \(reason).")
        case .alwaysAsk(let reason):
            let question = "⚠️ \(reason.prefix(1).uppercased() + reason.dropFirst()) — Capri veut lancer :\n$ \(command)"
            switch await ask(question, ["Autoriser une fois", "Refuser"]) {
            case "Autoriser une fois": return (true, shown, "")
            case "Refuser": return (false, "⛔️ Commande refusée", "Daniil a refusé cette commande. N'insiste pas.")
            default: return (false, "⏱️ Sans réponse : commande refusée", "Pas de réponse de Daniil : commande refusée.")
            }
        case .ask(let prefix):
            if isAlwaysAllowed(command, allowed: always) { return (true, shown + " (autorisé d'office)", "") }
            var choices = ["Autoriser une fois", "Refuser"]
            let toujours = prefix.map { "Toujours pour « \($0) »" }
            if let toujours { choices.insert(toujours, at: 1) }
            switch await ask("Capri veut lancer :\n$ \(command)", choices) {
            case "Autoriser une fois": return (true, shown, "")
            case let answer? where answer == toujours:
                remember("bash:\(prefix!)")
                return (true, shown + " (toujours)", "")
            case "Refuser": return (false, "⛔️ Commande refusée", "Daniil a refusé cette commande. N'insiste pas.")
            default: return (false, "⏱️ Sans réponse : commande refusée", "Pas de réponse de Daniil : commande refusée.")
            }
        }
    }
}
