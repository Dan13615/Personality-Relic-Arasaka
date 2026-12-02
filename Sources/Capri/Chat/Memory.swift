import Foundation

// MARK: - La mémoire de Capri
//
// Un simple fichier texte de faits sur toi, hors du dépôt git (il est personnel) :
// ~/Library/Application Support/Capri/memoire.md — une ligne « - fait » par fait.
// - Capri le relit à chaque message (il est ajouté à son prompt système, comme sa personnalité) ;
// - quand tu dis « retiens que… », Claude appelle l'outil `remember` qui ajoute une ligne ;
// - tu peux le lire et le corriger dans Réglages → Capri → Mémoire (ou à la main).

enum Memory {
    static var fileURL: URL { CapriSettings.supportDirectory.appendingPathComponent("memoire.md") }

    static func load(from url: URL = fileURL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func save(_ text: String, to url: URL = fileURL) {
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Ajoute un fait (une ligne « - … »), sauf s'il y est déjà mot pour mot.
    @discardableResult
    static func remember(_ fact: String, in url: URL = fileURL) -> Bool {
        let clean = fact.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-• "))
        guard !clean.isEmpty else { return false }
        var text = load(from: url)
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-• ")) }
        guard !lines.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else { return false }
        if text.isEmpty { text = "# Ce que Capri sait de Daniil\n\n" }
        if !text.hasSuffix("\n") { text += "\n" }
        text += "- \(clean)\n"
        save(text, to: url)
        return true
    }

    /// Le bloc ajouté au prompt système (vide s'il n'y a rien à retenir).
    static func promptBlock(from url: URL = fileURL) -> String {
        let facts = load(from: url).split(separator: "\n").filter { $0.hasPrefix("-") }
        guard !facts.isEmpty else { return "" }
        return "\n\n## Ce que tu sais de Daniil (ta mémoire)\n" + facts.joined(separator: "\n")
            + "\nQuand Daniil te dit « retiens que… » (ou te demande de te souvenir de quelque chose), appelle l'outil remember."
    }
}

enum MemoryTools {
    @MainActor
    static func all() -> [Tool] {
        [
            Tool(name: "remember",
                 description: "Ajoute un fait durable sur Daniil à la mémoire de Capri (préférence, habitude, info utile). À utiliser quand Daniil dit « retiens que… », « souviens-toi que… ». Une phrase courte à la 3e personne.",
                 schema: parameters(("fact", "string", "Le fait à retenir, ex. « Daniil préfère les réunions le matin »", true)),
                 risk: .action,
                 startLine: { _ in "🧠 Je retiens…" },
                 run: { args in
                     guard let fact = args.string("fact") else { return .failure("fait manquant", line: "🧠 Rien à retenir") }
                     let added = Memory.remember(fact)
                     return ToolResult(text: added ? "Retenu." : "Déjà dans la mémoire.",
                                       line: added ? "🧠 Retenu : \(fact)" : "🧠 Je le savais déjà")
                 }),
        ]
    }
}
