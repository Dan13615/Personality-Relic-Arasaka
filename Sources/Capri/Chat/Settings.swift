import Foundation

/// Les réglages de Capri, dans ~/Library/Application Support/Capri/settings.json.
/// Tu peux modifier ce fichier à la main (puis relancer Capri) : par exemple changer de modèle.
struct CapriSettings: Codable {
    /// "claude" ou "ollama"
    var brain: String = "claude"
    /// Alias de modèle pour Claude Code : "sonnet" (par défaut, le plus rapide à répondre) ou "haiku", "opus"…
    var claudeModel: String = "sonnet"
    /// Effort pour Claude (low, medium, high…). Vide = celui par défaut du programme `claude`.
    var claudeEffort: String = ""
    /// Chemin du programme `claude`, si on ne le trouve pas tout seul.
    var claudePath: String?
    /// Modèle Ollama choisi dans le menu (un nom de `ollama list`). Vide = pas encore choisi :
    /// aucun nom de modèle n'est écrit en dur dans l'app.
    var ollamaModel: String = ""
    /// Taille du contexte Ollama, en jetons (sinon 4096 par défaut : sa personnalité serait tronquée).
    var ollamaContext: Int = 8192
    /// Délai max sans aucune sortie du cerveau, en secondes.
    var timeoutSeconds: Double = 60

    // MARK: Pouvoirs (étape 3)
    /// Dossiers que Capri peut fouiller et lire (jamais modifier).
    var allowedFolders: [String] = ["~/Desktop", "~/Documents", "~/Downloads", "~/Project"]
    /// Décisions pour les Raccourcis : nom → "always" ou "never".
    var shortcutDecisions: [String: String] = [:]
    /// Moteur de recherche du navigateur de Capri ({q} = la recherche).
    var searchURL: String = "https://duckduckgo.com/?q={q}"
    /// Identifiant de l'agenda où créer les rappels (`nil` = choix automatique : Google, sinon l'agenda par défaut).
    var reminderCalendarID: String?
    /// Prévenir combien de minutes avant un événement qui n'a pas d'alerte.
    var notifyMinutesBefore: Int = 10
    /// Prévenir aussi pour les événements « toute la journée ».
    var notifyAllDayEvents: Bool = false
    /// Son joué avec une notification (nom d'un son système, ex. "Glass", "Tink" ; "" = aucun).
    var notificationSound: String = "Glass"
    /// Identifiant du Google Doc « Carnet de Capri » (créé à la première note).
    var notesDocumentID: String?
    /// Sa voix (synthèse vocale) : activée par le bouton 🔈 de la bulle. Coupée par défaut.
    var voiceEnabled: Bool = false
    /// Identifiant de la voix choisie dans le menu « Voix » (vide = la meilleure voix française installée).
    var voiceID: String = ""
    /// Outils de connecteurs autorisés « toujours » (révocables dans le menu « Autorisations… »).
    var connectorAlways: [String] = []
    /// Pouvoirs de développeuse dans ~/Project (lire, modifier, git, commandes) — avec confirmations.
    var devPowers: Bool = true
    /// Autorisations « toujours » de dev : "bash:git commit", "edit:EIP"… (révocables dans « Autorisations… »).
    var devAlways: [String] = []

    // MARK: Tour de contrôle
    /// Le radar : un bandeau en haut de chaque écran avec les fenêtres VS Code, leurs dépôts et branches.
    var radar: Bool = true
    /// « Suivre mes sessions Claude » : hooks Stop/Notification dans ~/.claude/settings.json → alertes.
    var claudeHooks: Bool = true
    /// Les derniers choix du lanceur d'agents (modèle, effort, mode, worktree).
    var agentOptions = AgentOptions()
    /// L'écran du bandeau : "" = celui où je travaille, sinon le nom d'un écran.
    var radarScreen: String = ""
    /// Les agents du radar parlent avec la personnalité de Capri (Persona/capri.md).
    var agentPersona: Bool = true
    /// Le briefing du matin : automatique (à l'heure choisie, au premier moment où tu es là) ou non.
    var briefingEnabled: Bool = false
    /// L'heure du briefing, en minutes depuis minuit (8 h 30 = 510).
    var briefingMinutes: Int = 510
    /// Inclure les mails importants (lus en lecture seule via tes connecteurs Claude).
    var briefingMail: Bool = true
    /// L'avatar réagit au HUB (agent fini, erreur, question), seulement quand il est visible.
    var hubReactions: Bool = true
    /// Le rythme de la journée : elle dort la nuit et reste discrète pendant tes réunions.
    var dayRhythm: Bool = true
    /// La nuit, en minutes depuis minuit (23 h → 7 h par défaut).
    var nightStart: Int = 23 * 60
    var nightEnd: Int = 7 * 60
    /// Le dossier de tes projets (le panneau Projets y cherche les dépôts git et les workspaces).
    var projectsRoot: String = "~/Project"
    /// Où Capri crée les nouveaux workspaces (.code-workspace) des projets.
    var workspacesDirectory: String = "~/Project/Workspaces"
    /// Les dépôts (chemins) pour lesquels tu veux TOUTES les alertes CI (sinon : seulement ce qui te concerne).
    var ciAllAlertsRepos: [String] = []
    /// Le raccourci « texte sélectionné → Explique / Traduis / Corrige » ("" = aucun), voir SelectionAssist.swift.
    var selectionShortcut: String = "ctrl-opt-e"
    /// Le panneau des discussions agrandi (presque tout l'écran) plutôt qu'au quart droit.
    var sidePanelExpanded: Bool = false

    // Lecture tolérante : un réglage absent du fichier garde sa valeur par défaut.
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CapriSettings()
        brain = try c.decodeIfPresent(String.self, forKey: .brain) ?? d.brain
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel) ?? d.claudeModel
        claudeEffort = try c.decodeIfPresent(String.self, forKey: .claudeEffort) ?? d.claudeEffort
        claudePath = try c.decodeIfPresent(String.self, forKey: .claudePath)
        ollamaModel = try c.decodeIfPresent(String.self, forKey: .ollamaModel) ?? d.ollamaModel
        ollamaContext = try c.decodeIfPresent(Int.self, forKey: .ollamaContext) ?? d.ollamaContext
        timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? d.timeoutSeconds
        allowedFolders = try c.decodeIfPresent([String].self, forKey: .allowedFolders) ?? d.allowedFolders
        shortcutDecisions = try c.decodeIfPresent([String: String].self, forKey: .shortcutDecisions) ?? d.shortcutDecisions
        searchURL = try c.decodeIfPresent(String.self, forKey: .searchURL) ?? d.searchURL
        reminderCalendarID = try c.decodeIfPresent(String.self, forKey: .reminderCalendarID)
        notifyMinutesBefore = try c.decodeIfPresent(Int.self, forKey: .notifyMinutesBefore) ?? d.notifyMinutesBefore
        notifyAllDayEvents = try c.decodeIfPresent(Bool.self, forKey: .notifyAllDayEvents) ?? d.notifyAllDayEvents
        notificationSound = try c.decodeIfPresent(String.self, forKey: .notificationSound) ?? d.notificationSound
        notesDocumentID = try c.decodeIfPresent(String.self, forKey: .notesDocumentID)
        voiceEnabled = try c.decodeIfPresent(Bool.self, forKey: .voiceEnabled) ?? d.voiceEnabled
        voiceID = try c.decodeIfPresent(String.self, forKey: .voiceID) ?? d.voiceID
        connectorAlways = try c.decodeIfPresent([String].self, forKey: .connectorAlways) ?? d.connectorAlways
        devPowers = try c.decodeIfPresent(Bool.self, forKey: .devPowers) ?? d.devPowers
        devAlways = try c.decodeIfPresent([String].self, forKey: .devAlways) ?? d.devAlways
        radar = try c.decodeIfPresent(Bool.self, forKey: .radar) ?? d.radar
        claudeHooks = try c.decodeIfPresent(Bool.self, forKey: .claudeHooks) ?? d.claudeHooks
        agentOptions = (try? c.decodeIfPresent(AgentOptions.self, forKey: .agentOptions)) ?? d.agentOptions
        // Ancien défaut « Normal » (default) → « Comme Claude Code » (le mode de tes réglages).
        if agentOptions.mode == "default" { agentOptions.mode = "" }
        radarScreen = try c.decodeIfPresent(String.self, forKey: .radarScreen) ?? d.radarScreen
        agentPersona = try c.decodeIfPresent(Bool.self, forKey: .agentPersona) ?? d.agentPersona
        sidePanelExpanded = try c.decodeIfPresent(Bool.self, forKey: .sidePanelExpanded) ?? d.sidePanelExpanded
        briefingEnabled = try c.decodeIfPresent(Bool.self, forKey: .briefingEnabled) ?? d.briefingEnabled
        briefingMinutes = try c.decodeIfPresent(Int.self, forKey: .briefingMinutes) ?? d.briefingMinutes
        briefingMail = try c.decodeIfPresent(Bool.self, forKey: .briefingMail) ?? d.briefingMail
        hubReactions = try c.decodeIfPresent(Bool.self, forKey: .hubReactions) ?? d.hubReactions
        dayRhythm = try c.decodeIfPresent(Bool.self, forKey: .dayRhythm) ?? d.dayRhythm
        nightStart = try c.decodeIfPresent(Int.self, forKey: .nightStart) ?? d.nightStart
        nightEnd = try c.decodeIfPresent(Int.self, forKey: .nightEnd) ?? d.nightEnd
        projectsRoot = try c.decodeIfPresent(String.self, forKey: .projectsRoot) ?? d.projectsRoot
        workspacesDirectory = try c.decodeIfPresent(String.self, forKey: .workspacesDirectory) ?? d.workspacesDirectory
        ciAllAlertsRepos = try c.decodeIfPresent([String].self, forKey: .ciAllAlertsRepos) ?? d.ciAllAlertsRepos
        selectionShortcut = try c.decodeIfPresent(String.self, forKey: .selectionShortcut) ?? d.selectionShortcut
    }

    // MARK: Fichiers

    /// ~/Library/Application Support/Capri
    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Capri", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var fileURL: URL { supportDirectory.appendingPathComponent("settings.json") }

    /// Lit les réglages, et crée le fichier avec les valeurs par défaut s'il n'existe pas encore.
    static func load() -> CapriSettings {
        if let data = try? Data(contentsOf: fileURL),
           let settings = try? JSONDecoder().decode(CapriSettings.self, from: data) {
            settings.save()   // ajoute au fichier les nouveaux réglages, avec leur valeur par défaut
            return settings
        }
        let settings = CapriSettings()
        settings.save()
        return settings
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(self) {
            try? data.write(to: Self.fileURL)
        }
    }
}
