import Foundation

/// Un vrai titre court pour une session, au lieu des premiers mots du prompt.
///
/// Comment : on pose la question à un modèle rapide et peu coûteux (haiku) avec `claude -p`,
/// sans outils, sans tes réglages ni tes serveurs MCP, et sans enregistrer cette mini-session
/// (--no-session-persistence : elle n'apparaît pas dans ton historique Claude Code).
/// Ça prend quelques secondes : en attendant, le titre tiré du prompt reste affiché.
///
/// Si Claude Code donne lui-même un nom à la session (événement « session_title_changed »),
/// c'est ce nom qui gagne (voir `AgentRunner.suggestTitle`).
enum SessionTitle {
    static let instructions = """
    Tu donnes un titre court (3 à 6 mots, en français, sans guillemets ni point final) \
    qui résume la demande. Réponds uniquement par le titre.
    """

    /// Les arguments de `claude` pour demander un titre (séparés pour les autotests).
    static func arguments(prompt: String) -> [String] {
        ["-p", "--model", "haiku", "--no-session-persistence", "--setting-sources", "", "--tools", "",
         "--strict-mcp-config", "--system-prompt", instructions, String(prompt.prefix(2000))]
    }

    /// Demande un titre. nil si `claude` ne répond pas dans les 30 s, ou répond n'importe quoi.
    /// Le programme tourne sur une file de fond (`Task.detached`) : l'interface n'attend pas.
    static func suggest(for prompt: String, executable: URL) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments(prompt: prompt)
            process.environment = ClaudeCLI.environment(for: executable)
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let deadline = Date().addingTimeInterval(30)
            while process.isRunning && Date() < deadline { usleep(50_000) }
            if process.isRunning { process.terminate(); return nil }
            guard process.terminationStatus == 0 else { return nil }
            return clean(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
    }

    /// Nettoie la réponse : première ligne, sans guillemets, markdown ni ponctuation finale ; 60 caractères max.
    static func clean(_ raw: String) -> String? {
        guard let first = raw.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else { return nil }
        var title = first.trimmingCharacters(in: CharacterSet(charactersIn: "\"'«»“”*#`.:;!… "))
        if title.lowercased().hasPrefix("titre") {   // « Titre : … »
            title = title.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces)
        }
        guard !title.isEmpty, title.split(separator: " ").count <= 10 else { return nil }
        if title.count > 60 { title = String(title.prefix(59)) + "…" }
        return title.prefix(1).uppercased() + title.dropFirst()
    }
}
