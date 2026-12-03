import Foundation

// Les OPTIONS d'un agent et la ligne de commande de `claude` qu'on en tire :
// modèle, effort, mode d'autorisation, worktree, titre, contexte ajouté au prompt système.
// (L'état affiché est dans AgentRunner.swift ; la lecture du flux dans AgentStream.swift.)

// MARK: - Options d'un agent

/// Ce qu'on choisit dans le lanceur (les derniers choix sont gardés dans les réglages).
struct AgentOptions: Codable, Equatable {
    /// Alias de modèle pour --model ("" = celui par défaut de claude).
    var model = ""
    /// --effort ("" = par défaut).
    var effort = ""
    /// "default" (Normal : demande avant modifs et commandes), "acceptEdits", "plan", "auto".
    var mode = ""
    /// Vrai : l'agent travaille dans un nouveau worktree (.claude/worktrees/) au lieu du dossier cliqué.
    var newWorktree = false

    /// Les modes que le CLI accepte (`claude --help`), nommés comme dans l'extension.
    /// "" = celui de tes sessions VS Code (voir `AgentModes.resolveDefault`).
    static let modes: [(value: String, label: String)] = [
        ("", "Comme dans VS Code"), ("default", "Demander avant les modifs"), ("acceptEdits", "Modifs auto"),
        ("plan", "Plan"), ("auto", "Auto"), ("bypassPermissions", "Tout autoriser (risqué)"),
    ]

    static func label(of mode: String) -> String { modes.first { $0.value == mode }?.label ?? mode }
}

// MARK: - La ligne de commande

extension AgentRunner {
    // MARK: Titre

    /// Un titre court tiré des premiers mots du prompt (le CLI n'en génère pas en mode -p).
    static func title(from prompt: String, maxWords: Int = 6) -> String {
        let words = prompt.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).prefix(maxWords)
        var title = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?…"))
        if title.count > 48 { title = String(title.prefix(47)) + "…" }
        if prompt.split(whereSeparator: { $0.isWhitespace }).count > maxWords { title += "…" }
        return title.isEmpty ? "Agent" : title.prefix(1).uppercased() + title.dropFirst()
    }

    // MARK: Arguments

    /// Les arguments de `claude`. Différences avec le cerveau de Capri : ici on garde TES réglages,
    /// les CLAUDE.md du projet et le prompt système normal de Claude Code (c'est un agent de code).
    static func arguments(options: AgentOptions, title: String, context: String, mcpConfig: String? = nil,
                          worktreeName: String?, resume: String?, fork: Bool = false, addDirs: [String] = []) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--name", title, "--append-system-prompt", context,
                    // Pas de « Co-Authored-By: Claude » dans ses commits (ancien et nouveau nom du réglage).
                    "--settings", #"{"attribution":{"commit":"","pr":""},"includeCoAuthoredBy":false}"#]
        if !options.model.isEmpty { args += ["--model", options.model] }
        if !options.effort.isEmpty { args += ["--effort", options.effort] }
        if !options.mode.isEmpty { args += ["--permission-mode", options.mode] }
        // Les demandes d'autorisation arrivent sur la sortie du CLI (« can_use_tool », avec ses
        // suggestions de règles) et la réponse repart par son entrée : exactement le canal de
        // l'extension VS Code. Capri n'ajoute aucune règle à elle.
        args += ["--permission-prompt-tool", "stdio"]
        if let mcpConfig { args += ["--mcp-config", mcpConfig] }
        // Projet à plusieurs dépôts : les autres dépôts du workspace, comme l'extension VS Code
        // dans un workspace multi-dossiers (voir Projects.swift).
        for dir in addDirs { args += ["--add-dir", dir] }
        if let worktreeName { args += ["--worktree", worktreeName] }
        if let resume { args += ["--resume", resume] }
        // « Continuer ici » une session de VS Code : on part d'une COPIE (fork), pour ne jamais écrire
        // dans la session que VS Code a encore ouverte.
        if fork { args += ["--fork-session"] }
        return args
    }

    /// Le contexte ajouté au prompt système : où il travaille.
    /// Sa personnalité (Persona/capri.md, relue à chaque lancement, comme pour sa bulle) et
    /// comment l'adapter à une session de code. Ajoutée AVANT le contexte du dépôt.
    nonisolated static func personaBlock() -> String? {
        guard let persona = Persona.fileURL.flatMap({ try? String(contentsOf: $0, encoding: .utf8) }) else { return nil }
        return """
        \(persona)

        ## Dans cette session de code
        Tu parles à Daniil avec la voix et le caractère de Capri, mais tu travailles comme un agent
        Claude Code complet : même rigueur, mêmes outils, mêmes comptes rendus. Tes réponses ont la
        longueur que la tâche demande, et le Markdown est bienvenu. Pas de balise [humeur:…] ici :
        il n'y a pas d'avatar. Tout ce que tu écris DANS le dépôt (code, commentaires, messages de
        commit, textes de PR, documentation) reste neutre et suit les conventions du projet. Pour
        tout ce qui est sérieux (erreur, risque de perte de données, sécurité), tu laisses tomber le
        personnage et tu es claire et directe.
        """
    }

    nonisolated static func context(folder: String, repo: GitRepoInfo?, changedFiles: [String], persona: Bool = false) -> String {
        var lines: [String] = []
        if persona, let block = personaBlock() { lines += [block, ""] }
        lines.append("Contexte fourni par Capri (le compagnon de bureau de Daniil), qui t'a lancé depuis son radar :")
        if let repo {
            lines.append("- Dépôt : \(repo.name), branche \(repo.branchLabel), dossier \(repo.path)")
            switch repo.kind {
            case .worktree: lines.append("- C'est un worktree lié du dépôt principal \(repo.parentPath ?? "?").")
            case .submodule: lines.append("- C'est un sous-module du dépôt \(repo.parentPath ?? "?").")
            case .main: break
            }
            if let sync = repo.syncLabel { lines.append("- Par rapport à la branche suivie : \(sync)") }
        } else {
            lines.append("- Dossier : \(folder) (pas de dépôt git)")
        }
        if changedFiles.isEmpty {
            lines.append("- Aucun fichier modifié au lancement.")
        } else {
            lines.append("- Fichiers modifiés au lancement (\(changedFiles.count)) : " + changedFiles.prefix(20).joined(separator: ", ")
                         + (changedFiles.count > 20 ? "…" : ""))
        }
        lines.append("Réponds en français. Reste dans ce dossier.")
        return lines.joined(separator: "\n")
    }

    /// « agent-mon-titre-1a2b » : un nom de worktree lisible et unique.
    static func worktreeName(for title: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let slug = title.folding(options: .diacriticInsensitive, locale: nil).lowercased()
            .unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
            .split(separator: "-").prefix(4).joined(separator: "-")
        return "capri-" + (slug.isEmpty ? "agent" : slug) + "-" + String(UUID().uuidString.prefix(4)).lowercased()
    }
}

// MARK: - Le mode par défaut

/// « Comme dans VS Code » : le mode de tes sessions de l'extension. Elle ne le range pas dans
/// settings.json ; on le lit donc dans le transcript de ta session VS Code la plus récente
/// (champ permissionMode), sinon permissions.defaultMode de ~/.claude/settings.json, sinon « default ».
enum AgentModes {
    static func resolveDefault() -> String {
        let fm = FileManager.default
        let projects = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let files = ((try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [])
            .flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }
            .filter { $0.pathExtension == "jsonl" }
            .sorted { modified($0) > modified($1) }
        for file in files.prefix(15) {
            if let mode = vscodeMode(in: file) { return mode }
        }
        if let data = try? Data(contentsOf: fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")),
           let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let mode = (settings["permissions"] as? [String: Any])?["defaultMode"] as? String {
            return mode
        }
        return "default"
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Le dernier permissionMode d'un transcript de l'extension VS Code (entrypoint claude-vscode).
    static func vscodeMode(in file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        guard text.contains("\"entrypoint\":\"claude-vscode\"") else { return nil }
        return lastMode(in: text)
    }

    static func lastMode(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""permissionMode":"([a-zA-Z]+)""#) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard let last = matches.last, let range = Range(last.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
