import AppKit
import SwiftUI
import ServiceManagement   // SMAppService : « Lancer Capri au démarrage »

// MARK: - La fenêtre de réglages
//
// Une vraie fenêtre macOS (NSWindow) dont le contenu est en SwiftUI.
// Elle s'ouvre toute seule au premier lancement, puis via le menu (« Réglages… », ⌘,).
//
// Comment elle reste à jour : PetController n'est pas « observable » par SwiftUI. Le modèle
// ci-dessous (SettingsModel) lit donc ses valeurs, et `refresh()` (appelé après chaque action,
// et toutes les 2 s tant que la fenêtre est ouverte) prévient SwiftUI de tout redessiner.

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let controller: PetController
    private var window: NSWindow?
    private var model: SettingsModel?

    /// Clé UserDefaults : la fenêtre a déjà été montrée une fois (premier lancement).
    private static let shownKey = "settingsShownOnce"

    init(controller: PetController) {
        self.controller = controller
    }

    /// Au démarrage : la première fois seulement, on ouvre les réglages.
    func showIfFirstLaunch() {
        guard !UserDefaults.standard.bool(forKey: Self.shownKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.shownKey)
        show()
    }

    func show(tab: SettingsTab = .claude) {
        if window == nil {
            let model = SettingsModel(controller: controller)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Réglages de Capri"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: SettingsView(model: model))
            window.center()
            self.window = window
            self.model = model
        }
        model?.tab = tab
        model?.start()
        // Capri n'a pas d'icône dans le Dock (LSUIElement) : il faut l'activer pour passer devant.
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model?.stop()
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case claude, connectors, services, skin, capri, permissions
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Claude"
        case .connectors: return "MCP"
        case .services: return "Services"
        case .skin: return "Skin"
        case .capri: return "Capri"
        case .permissions: return "Autorisations"
        }
    }
    var icon: String {
        switch self {
        case .claude: return "sparkles"
        case .connectors: return "point.3.connected.trianglepath.dotted"
        case .services: return "calendar"
        case .skin: return "person.crop.square"
        case .capri: return "slider.horizontal.3"
        case .permissions: return "lock.shield"
        }
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    let controller: PetController
    @Published var tab: SettingsTab = .claude
    /// Augmenté à chaque rafraîchissement : SwiftUI relit alors tout ce qui vient du contrôleur.
    @Published private(set) var revision = 0
    @Published private(set) var claude: ClaudeCLI.Found?
    @Published private(set) var claudeSearching = true
    /// Le résultat de `claude mcp list` (lancé seulement quand tu cliques : il teste chaque serveur).
    @Published private(set) var mcpList: String?
    @Published private(set) var mcpLoading = false
    private var timer: Timer?

    init(controller: PetController) {
        self.controller = controller
    }

    var settings: CapriSettings { controller.settings }

    func start() {
        refresh()
        controller.refreshOllama()
        if controller.claudeModels.isEmpty { controller.refreshClaudeModels() }
        Task { @MainActor in
            claude = await ClaudeCLI.shared.find(settings: settings)
            claudeSearching = false
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() { revision += 1 }

    /// Fait une action sur Capri, puis redessine.
    func act(_ action: (PetController) -> Void) {
        action(controller)
        refresh()
    }

    func loadMCPList() {
        guard !mcpLoading else { return }
        mcpLoading = true
        let current = settings
        Task { @MainActor in
            guard let executable = await ClaudeCLI.shared.findURL(settings: current) else {
                mcpList = "Programme claude introuvable."
                mcpLoading = false
                return
            }
            let output = await Task.detached(priority: .utility) { () -> String in
                let process = Process()
                process.executableURL = executable
                process.arguments = ["mcp", "list"]
                process.environment = ClaudeCLI.environment(for: executable)
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                process.standardInput = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return "Impossible de lancer claude." }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
            mcpList = output.isEmpty ? "Aucun serveur MCP configuré." : output
            mcpLoading = false
        }
    }

    // MARK: Lancer au démarrage

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    var launchAtLoginNote: String? {
        switch SMAppService.mainApp.status {
        case .requiresApproval: return "À approuver dans Réglages Système → Général → Ouverture."
        case .notFound: return "macOS ne trouve pas l'app (lance Capri depuis build/Capri.app ou /Applications)."
        default: return nil
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("Lancer au démarrage : \(error.localizedDescription, privacy: .public)")
        }
        refresh()
    }
}

// MARK: - Les vues

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    // Pas de TabView : sur macOS récent, elle range les onglets dans un petit bouton. On dessine
    // donc nous-mêmes une barre d'onglets en ligne, en haut de la fenêtre (icône + nom).
    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            ScrollView { page(model.tab).padding(20).frame(maxWidth: .infinity, alignment: .leading) }
        }
        .frame(minWidth: 600, minHeight: 500)
        // `revision` lu ici : chaque rafraîchissement redessine toute la fenêtre.
        .id(model.revision >= 0 ? "settings" : "")
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { tab in
                let selected = tab == model.tab
                Button { model.tab = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.icon).font(.system(size: 17))
                        Text(tab.title).font(.system(size: 11, weight: selected ? .semibold : .regular))
                    }
                    .frame(width: 92, height: 50)
                    .foregroundStyle(selected ? Theme.magenta : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Theme.magenta.opacity(0.12) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func page(_ tab: SettingsTab) -> some View {
        switch tab {
        case .claude: ClaudeSettingsPage(model: model)
        case .connectors: ConnectorsSettingsPage(model: model)
        case .services: ServicesSettingsPage(model: model)
        case .skin: SkinSettingsPage(model: model)
        case .capri: CapriSettingsPage(model: model)
        case .permissions: PermissionsSettingsPage(model: model)
        }
    }
}

/// Un titre de section, dans le style de Capri.
private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(Theme.magenta)
            .padding(.top, 6)
    }
}

/// Une ligne « libellé : valeur ».
private struct InfoRow: View {
    let label: String
    let value: String
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 140, alignment: .leading)
            Text(value).textSelection(.enabled)
        }
    }
}

// MARK: Claude

private struct ClaudeSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let settings = model.settings
        let controller = model.controller
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Connexion à Claude")
            if model.claudeSearching {
                HStack { ProgressView().controlSize(.small); Text("Recherche du programme claude…") }
            } else if let claude = model.claude {
                InfoRow(label: "État", value: "✓ claude trouvé")
                InfoRow(label: "Version du CLI", value: claude.version)
                InfoRow(label: "Chemin", value: (claude.url.path as NSString).abbreviatingWithTildeInPath)
                if settings.claudePath != nil { Text("Chemin imposé par « claudePath » (settings.json).").font(.caption).foregroundStyle(.secondary) }
            } else {
                InfoRow(label: "État", value: "✗ claude introuvable")
                Text("Installe Claude Code (claude.com/claude-code), ou indique son chemin dans « claudePath » de settings.json.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("La connexion à ton compte est celle de Claude Code (commande « claude » puis /login dans un Terminal).")
                .font(.caption).foregroundStyle(.secondary)

            SectionTitle("Cerveau de la bulle")
            Picker("Cerveau", selection: Binding(get: { settings.brain }, set: { name in model.act { $0.setBrain(name) } })) {
                Text("Claude").tag("claude")
                Text("Ollama (local)").tag("ollama").disabled((controller.ollamaModels ?? []).isEmpty)
            }
            .pickerStyle(.segmented).frame(maxWidth: 320)

            SectionTitle("Modèle et effort")
            if controller.claudeModels.isEmpty {
                HStack { ProgressView().controlSize(.small); Text("Liste des modèles en cours de chargement…") }
            } else {
                Picker("Modèle", selection: Binding(get: { settings.claudeModel }, set: { value in model.act { $0.setClaudeModel(value) } })) {
                    ForEach(controller.claudeModels, id: \.value) { info in Text(info.displayName).tag(info.value) }
                }
                .frame(maxWidth: 360)
                let efforts = controller.claudeModels.first { $0.value == settings.claudeModel }?.efforts ?? []
                Picker("Effort", selection: Binding(get: { settings.claudeEffort }, set: { value in model.act { $0.setClaudeEffort(value) } })) {
                    Text("Par défaut").tag("")
                    ForEach(efforts, id: \.self) { Text($0).tag($0) }
                }
                .frame(maxWidth: 360)
                .disabled(efforts.isEmpty)
            }

            SectionTitle("Personnalité")
            Button("Modifier sa personnalité (Persona/capri.md)…") { model.act { $0.editPersona() } }
        }
    }
}

// MARK: MCP / connecteurs

private struct ConnectorsSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let settings = model.settings
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Outils de Capri")
            Text("Capri donne à Claude \(model.controller.registry.definitions.count) outils à elle (apps, fichiers, navigateur, agenda, Google…), par son propre serveur MCP local.")
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Pouvoirs de développeuse dans ~/Project (lire, modifier, git, commandes ; avec confirmation)",
                   isOn: Binding(get: { settings.devPowers }, set: { on in model.act { $0.setDevPowers(on) } }))

            SectionTitle("Serveurs MCP et connecteurs de Claude Code")
            Text("Les connecteurs de ton compte claude.ai (Gmail, Drive, Slack…) et tes serveurs MCP passent par Claude Code.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(model.mcpList == nil ? "Afficher la liste" : "Actualiser") { model.loadMCPList() }
                    .disabled(model.mcpLoading)
                if model.mcpLoading { ProgressView().controlSize(.small); Text("claude mcp list… (teste chaque serveur)").font(.caption) }
            }
            if let list = model.mcpList {
                Text(list).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
            }

            SectionTitle("Autorisations permanentes (« Toujours »)")
            let always = settings.connectorAlways + settings.devAlways
            if always.isEmpty {
                Text("Aucune.").foregroundStyle(.secondary)
            }
            ForEach(always, id: \.self) { name in
                HStack {
                    Text(Self.label(name))
                    Spacer()
                    Button("Retirer") { model.act { $0.revokeConnector(name) } }
                }
            }
        }
    }

    static func label(_ name: String) -> String {
        if name.hasPrefix("bash:") { return "Commande « \(name.dropFirst(5)) »" }
        if name.hasPrefix("edit:") { return "Modifier les fichiers de \(name.dropFirst(5))" }
        let (service, action) = ConnectorGate.parse(name)
        return "\(service) · \(action.replacingOccurrences(of: "_", with: " "))"
    }
}

// MARK: Services (Google, agenda, Ollama, voix)

private struct ServicesSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let controller = model.controller
        let settings = model.settings
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Google (Carnet et Tasks)")
            google

            SectionTitle("Agenda")
            if controller.calendar.hasAccess {
                let calendars = controller.calendar.writableCalendars.sorted { ($0.source.title, $0.title) < ($1.source.title, $1.title) }
                Picker("Agenda des rappels", selection: Binding(
                    get: { controller.calendar.reminderCalendar?.calendarIdentifier ?? "" },
                    set: { id in model.act { c in if let cal = c.calendar.store.calendar(withIdentifier: id) { c.calendar.chooseCalendar(cal) } } })) {
                    ForEach(calendars, id: \.calendarIdentifier) { Text("\($0.title) (\($0.source.title))").tag($0.calendarIdentifier) }
                }
                .frame(maxWidth: 420)
                Stepper("Prévenir \(settings.notifyMinutesBefore) min avant un rendez-vous sans alerte",
                        value: Binding(get: { settings.notifyMinutesBefore }, set: { v in model.act { $0.setNotifyMinutes(v) } }), in: 0...120, step: 5)
                Toggle("Prévenir aussi pour les événements « toute la journée »",
                       isOn: Binding(get: { settings.notifyAllDayEvents }, set: { on in model.act { $0.setNotifyAllDay(on) } }))
            } else {
                Text("Capri n'a pas accès à ton agenda.").foregroundStyle(.secondary)
                Button("Autoriser l'accès à l'agenda…") { model.act { $0.requestCalendarAccess() } }
            }

            SectionTitle("Ollama (cerveau local)")
            if let models = controller.ollamaModels {
                if models.isEmpty {
                    Text("Ollama tourne, mais aucun modèle : installe-en un avec « ollama pull ».").foregroundStyle(.secondary)
                } else {
                    Picker("Modèle Ollama", selection: Binding(get: { settings.ollamaModel }, set: { m in model.act { $0.setOllamaModel(m) } })) {
                        Text("—").tag("")
                        ForEach(models, id: \.self) { Text(OllamaBrain.isCloud($0) ? "\($0) (cloud)" : $0).tag($0) }
                    }
                    .frame(maxWidth: 420)
                }
            } else {
                Text("Ollama n'est pas lancé (ou pas installé).").foregroundStyle(.secondary)
            }

            SectionTitle("Briefing du matin")
            Toggle("Chaque jour, à l'heure choisie (dès que tu es devant ton Mac)",
                   isOn: Binding(get: { settings.briefingEnabled }, set: { on in model.act { $0.setBriefing(enabled: on) } }))
            Stepper("Heure : \(Briefing.label(minutes: settings.briefingMinutes))",
                    value: Binding(get: { settings.briefingMinutes }, set: { m in model.act { $0.setBriefing(minutes: m) } }), in: 300...780, step: 15)
                .frame(maxWidth: 260)
            Toggle("Inclure mes mails importants (lus via mes connecteurs, en lecture seule)",
                   isOn: Binding(get: { settings.briefingMail }, set: { on in model.act { $0.setBriefing(mail: on) } }))
            Button("Lancer le briefing maintenant") { model.act { $0.runBriefing() } }

            SectionTitle("Voix")
            Toggle("Elle lit ses réponses à voix haute", isOn: Binding(get: { settings.voiceEnabled }, set: { on in model.act { $0.setVoiceEnabled(on) } }))
            let voices = SpeechOut.frenchVoices()
            Picker("Voix", selection: Binding(get: { settings.voiceID }, set: { id in model.act { $0.setVoice(id) } })) {
                Text("Automatique" + (voices.first.map { " (\($0.name))" } ?? "")).tag("")
                ForEach(voices, id: \.identifier) { Text("\($0.name) — \(SpeechOut.qualityLabel($0))").tag($0.identifier) }
            }
            .frame(maxWidth: 420)
        }
    }

    @ViewBuilder private var google: some View {
        let controller = model.controller
        if controller.isConnectingGoogle {
            HStack { ProgressView().controlSize(.small); Text("Connexion en cours (regarde ton navigateur)…") }
        } else if controller.googleAuth.isConnected {
            HStack {
                Text("✓ Connecté")
                Button("Déconnecter") { model.act { $0.disconnectGoogle() } }
            }
        } else if (try? GoogleAuth.loadClient()) != nil {
            Button("Connecter Google…") { model.act { $0.connectGoogle() } }
        } else {
            Text("Fichier google-oauth-client.json manquant ou illisible dans le dossier de Capri.").foregroundStyle(.secondary)
            Button("Ouvrir le dossier de Capri…") { NSWorkspace.shared.open(CapriSettings.supportDirectory) }
        }
    }
}

// MARK: Skin (avec aperçu animé)

private struct SkinSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let current = model.controller.skin
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("Apparence")
            HStack(alignment: .top, spacing: 14) {
                ForEach(Skin.allCases, id: \.self) { skin in
                    Button { model.act { $0.setSkin(skin) } } label: {
                        VStack(spacing: 8) {
                            SkinPreview(skin: skin).frame(width: 150, height: 180)
                            Text(skin.menuTitle).font(.system(size: 13, weight: skin == current ? .bold : .regular))
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.background))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(skin == current ? Theme.magenta : Color.secondary.opacity(0.3),
                                                                            lineWidth: skin == current ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("Clique sur un skin pour le choisir.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// L'aperçu animé d'un skin.
/// - pixel art : on fait défiler quelques poses (les PNG du skin), une par seconde et demie ;
/// - 3D : le vrai modèle, rendu image par image (TimelineView appelle `render` 15 fois par seconde).
struct SkinPreview: View {
    let skin: Skin
    @StateObject private var source = SkinPreviewSource()

    var body: some View {
        TimelineView(.animation(minimumInterval: skin == .threeD ? 1.0 / 15 : 0.25)) { context in
            if let image = source.image(for: skin, at: context.date) {
                Image(decorative: image, scale: 1).resizable().interpolation(skin == .original ? .high : .none)
                    .aspectRatio(contentMode: .fit)
            } else {
                ProgressView()
            }
        }
    }
}

/// Garde les images (et le modèle 3D) de l'aperçu, chargés une fois.
@MainActor
final class SkinPreviewSource: ObservableObject {
    private static let poses: [Pose] = [.float, .sitSwing, .juggle, .love, .peek, .hacking]
    private var images: [Pose: CGImage] = [:]
    private var model: Capri3D?
    private var loaded = false
    private let start = Date()

    func image(for skin: Skin, at date: Date) -> CGImage? {
        if !loaded { load(skin) }
        let elapsed = date.timeIntervalSince(start)
        if skin == .threeD, let model {
            return model.render(time: elapsed, pixels: CGSize(width: 240, height: 300))
        }
        let available = Self.poses.filter { images[$0] != nil }
        guard !available.isEmpty else { return nil }
        return images[available[Int(elapsed / 1.5) % available.count]]
    }

    private func load(_ skin: Skin) {
        loaded = true
        let bundle = SpriteLibrary.resourceBundle()
        if skin == .threeD, let capri = Capri3D(bundle: bundle) {
            capri.play("stand")
            model = capri
            return
        }
        for pose in Self.poses {
            guard let url = bundle.url(forResource: pose.rawValue, withExtension: "png", subdirectory: skin.folder),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            images[pose] = image
        }
    }
}

// MARK: Paramètres de Capri

private struct CapriSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let controller = model.controller
        let settings = model.settings
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Au démarrage")
            Toggle("Lancer Capri au démarrage de la session", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            if let note = model.launchAtLoginNote { Text(note).font(.caption).foregroundStyle(.secondary) }

            SectionTitle("Elle")
            Picker("Taille", selection: Binding(get: { controller.size }, set: { size in model.act { $0.setSize(size) } })) {
                ForEach(PetSize.allCases, id: \.self) { Text($0.menuTitle).tag($0) }
            }
            .pickerStyle(.segmented).frame(maxWidth: 420)
            Toggle("Rester tranquille (elle ne se balade plus)", isOn: Binding(get: { controller.machine.isCalm }, set: { _ in model.act { $0.toggleCalm() } }))

            Toggle("Elle réagit au HUB (agent fini, erreur, question) quand elle est visible",
                   isOn: Binding(get: { settings.hubReactions }, set: { on in model.act { $0.setAvatarRhythm(reactions: on) } }))
            Toggle("Rythme de la journée : elle dort la nuit et reste discrète pendant tes réunions",
                   isOn: Binding(get: { settings.dayRhythm }, set: { on in model.act { $0.setAvatarRhythm(rhythm: on) } }))
            if settings.dayRhythm {
                HStack(spacing: 16) {
                    Stepper("Nuit dès \(Briefing.label(minutes: settings.nightStart))",
                            value: Binding(get: { settings.nightStart }, set: { v in model.act { $0.setAvatarRhythm(nightStart: (v + 1440) % 1440) } }),
                            step: 30)
                    Stepper("jusqu'à \(Briefing.label(minutes: settings.nightEnd))",
                            value: Binding(get: { settings.nightEnd }, set: { v in model.act { $0.setAvatarRhythm(nightEnd: (v + 1440) % 1440) } }),
                            step: 30)
                }
                .frame(maxWidth: 460)
            }

            SectionTitle("Tour de contrôle (radar)")
            Toggle("Radar : bandeau en haut de l'écran (fenêtres VS Code, dépôts, branches)",
                   isOn: Binding(get: { settings.radar }, set: { _ in model.act { $0.toggleRadar() } }))
            if settings.radar {
                Picker("Écran du bandeau", selection: Binding(get: { settings.radarScreen }, set: { name in model.act { $0.setRadarScreen(name) } })) {
                    Text("Celui où je travaille").tag("")
                    ForEach(NSScreen.screens, id: \.localizedName) { Text($0.localizedName).tag($0.localizedName) }
                }
                .frame(maxWidth: 420)
            }
            Toggle("Personnalité de Capri dans les sessions d'agents",
                   isOn: Binding(get: { settings.agentPersona }, set: { _ in model.act { $0.toggleAgentPersona() } }))
            Toggle("Suivre mes sessions Claude (alertes de VS Code, terminal…)",
                   isOn: Binding(get: { settings.claudeHooks }, set: { _ in model.act { $0.toggleClaudeHooks() } }))

            SectionTitle("Projets")
            FolderSetting(label: "Dossier des projets", path: settings.projectsRoot) { path in model.act { $0.setProjectsFolders(root: path) } }
            FolderSetting(label: "Nouveaux workspaces", path: settings.workspacesDirectory) { path in model.act { $0.setProjectsFolders(workspaces: path) } }
            Text("Le panneau Projets (⌃⌥P, ou le bouton du HUB) cherche tes dépôts git et tes .code-workspace dans le dossier des projets.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            SectionTitle("Alertes CI")
            Text("Par défaut, une alerte « CI cassée » n'arrive que pour ce qui te concerne : tes PR (auteur, assigné, revue demandée), les PR liées à tes tickets, tes branches (dernier commit de toi, ou ouvertes en local). Coche un dépôt pour recevoir toutes ses alertes.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let ciRepos = Array(Set(controller.hub.mainRepoPaths + settings.ciAllAlertsRepos)).sorted()
            if ciRepos.isEmpty { Text("Aucun dépôt ouvert dans VS Code pour l'instant.").font(.caption).foregroundStyle(.secondary) }
            ForEach(ciRepos, id: \.self) { path in
                Toggle("Toutes les alertes CI · \((path as NSString).lastPathComponent)", isOn: Binding(
                    get: { settings.ciAllAlertsRepos.contains(path) }, set: { on in model.act { $0.setAllCIAlerts(on, repo: path) } }))
            }

            SectionTitle("Texte sélectionné")
            Picker("Raccourci (Explique / Traduis / Corrige)", selection: Binding(
                get: { settings.selectionShortcut }, set: { raw in model.act { $0.setSelectionShortcut(raw) } })) {
                ForEach(SelectionShortcut.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .frame(maxWidth: 420)
            if !settings.selectionShortcut.isEmpty, controller.selectionHotKey?.isRegistered == false {
                Text("⚠ Ce raccourci est déjà pris par une autre app : choisis-en un autre.").font(.caption).foregroundStyle(Theme.amber)
            }

            SectionTitle("Mémoire")
            MemoryEditor()

            SectionTitle("Outils")
            Button("Ouvrir le navigateur de Capri") { controller.browser.show() }

            SectionTitle("Fichiers")
            HStack {
                Button("Ouvrir settings.json") { NSWorkspace.shared.open(CapriSettings.fileURL) }
                Button("Ouvrir le dossier de Capri") { NSWorkspace.shared.open(CapriSettings.supportDirectory) }
            }
        }
    }
}

// MARK: Autorisations macOS

private struct PermissionsSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("Autorisations macOS")
            Text("Capri ne les demande qu'au moment où une fonction en a besoin. Ici, tu vois leur état.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(CapriPermission.allCases) { permission in
                HStack(alignment: .top, spacing: 10) {
                    Text(symbol(permission.status)).foregroundStyle(color(permission.status)).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(permission.title).bold()
                        Text(permission.purpose).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    switch permission.status {
                    case .granted: Text("Accordée").foregroundStyle(.secondary)
                    case .notAsked: Button("Autoriser…") { request(permission) }
                    case .denied: Button("Ouvrir Réglages Système") { request(permission) }
                    }
                }
            }
        }
    }

    private func request(_ permission: CapriPermission) {
        Task { @MainActor in
            await permission.request(calendar: model.controller.calendar)
            if permission == .calendar, permission.status == .granted { model.controller.requestCalendarAccess() }
            model.refresh()
        }
    }

    private func symbol(_ status: CapriPermission.Status) -> String {
        switch status {
        case .granted: return "✓"
        case .denied: return "✗"
        case .notAsked: return "○"
        }
    }

    private func color(_ status: CapriPermission.Status) -> Color {
        switch status {
        case .granted: return Theme.green
        case .denied: return Theme.amber
        case .notAsked: return .secondary
        }
    }
}

// MARK: - Rendu de vérification

/// Mode caché `Capri --settings-render <dossier>` : dessine chaque onglet des réglages en PNG,
/// sans rien afficher à l'écran (pour vérifier le look après une modification).
@MainActor
enum SettingsRender {
    static func run(directory: String) -> Never {
        let controller = PetController(library: SpriteLibrary())
        let model = SettingsModel(controller: controller)
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for tab in SettingsTab.allCases {
            model.tab = tab
            let host = NSHostingView(rootView: SettingsView(model: model).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 560)
            host.appearance = NSAppearance(named: .aqua)   // fond clair : le PNG se lit partout
            // Laisse SwiftUI faire quelques tours (mise en page, chargement des images).
            for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.15)); host.layoutSubtreeIfNeeded() }
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let path = (directory as NSString).appendingPathComponent("settings-\(tab.rawValue).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print("✓ \(path)")
        }
        exit(0)
    }
}

/// La mémoire de Capri (memoire.md), modifiable ici. « Enregistrer » écrit le fichier.
private struct MemoryEditor: View {
    @State private var text = Memory.load()
    @State private var saved = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Ce qu'elle sait de toi. Dis-lui « retiens que… » pour ajouter un fait ; ce fichier reste sur ton Mac (hors du dépôt).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 110, maxHeight: 180)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                .onChange(of: text) { _, _ in saved = false }
            HStack {
                Button("Enregistrer") { Memory.save(text); saved = true }.disabled(saved)
                Button("Relire") { text = Memory.load(); saved = true }
                Button("Ouvrir memoire.md") { Memory.save(text); NSWorkspace.shared.open(Memory.fileURL) }
            }
        }
    }
}

/// Un dossier réglable : un champ (modifiable à la main) et « Choisir… ».
private struct FolderSetting: View {
    let label: String
    let path: String
    let onChange: (String) -> Void
    @State private var text = ""

    var body: some View {
        HStack {
            Text(label).frame(width: 150, alignment: .leading)
            TextField("~/Project", text: $text).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                .onSubmit { onChange(text) }
            Button("Choisir…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.directoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                if panel.runModal() == .OK, let url = panel.url {
                    let chosen = (url.path as NSString).abbreviatingWithTildeInPath
                    text = chosen
                    onChange(chosen)
                }
            }
        }
        .onAppear { text = path }
    }
}
