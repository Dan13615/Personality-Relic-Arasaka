import Foundation

/// Une session de Capri telle qu'on la garde sur le disque, pour la retrouver après une relance.
/// La conversation elle-même n'est PAS copiée ici : elle vit dans le transcript de Claude Code
/// (~/.claude/projects/…/<session>.jsonl), qu'on relit au lancement.
struct SavedAgent: Codable, Equatable {
    var sessionID: String
    var folder: String
    var workingDirectory: String
    var title: String
    var model: String
    var effort: String
    var mode: String
    var persona: Bool
    var newWorktree: Bool
    var createdAt: Date
    var lastActivity: Date
    /// finished, error, stopped, idle ; « interrompue » = elle travaillait (ou attendait) quand Capri s'est fermée.
    var state: String
    var tabOpen: Bool
    var selected: Bool
    /// Le dossier du gardien si son `claude` tournait encore quand Capri s'est fermée (voir AgentHost.swift).
    var hostDirectory: String? = nil
    /// Discussion d'un projet : ses autres dépôts (--add-dir) et le fichier .code-workspace.
    var extraDirectories: [String]? = nil
    var projectFile: String? = nil
}

/// ~/Library/Application Support/Capri/agents.json : écrit d'un coup (fichier temporaire puis
/// remplacement), et lu avec indulgence (fichier absent ou abîmé = aucune session, sans planter).
enum AgentStore {
    static var defaultURL: URL { CapriSettings.supportDirectory.appendingPathComponent("agents.json") }
    /// Au-delà de 7 jours sans activité, une session sort du hub (son transcript reste, VS Code peut la reprendre).
    static let expiry: TimeInterval = 7 * 24 * 3600

    static func load(from url: URL = defaultURL, now: Date = Date()) -> [SavedAgent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let list = try? decoder.decode([SavedAgent].self, from: data) else {
            // Abîmé : on le met de côté (pour comprendre plus tard) et on repart de zéro.
            try? FileManager.default.removeItem(at: url.appendingPathExtension("abime"))
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("abime"))
            return []
        }
        return list.filter { now.timeIntervalSince($0.lastActivity) <= expiry }
    }

    static func save(_ list: [SavedAgent], to url: URL = defaultURL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(list) else { return }
        try? data.write(to: url, options: .atomic)   // .atomic : jamais de fichier à moitié écrit
    }
}
