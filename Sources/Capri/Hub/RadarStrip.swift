import AppKit
import Combine
import SwiftUI

// MARK: - La fenêtre

/// La fenêtre du bandeau : même recette que celle de Capri (PetPanel) et de sa bulle.
/// Sans bord, transparente, sur tous les Spaces, et elle ne prend JAMAIS le focus :
/// cliquer dessus ne t'enlève pas le clavier dans VS Code.
final class RadarPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false                 // le halo néon est dessiné par SwiftUI
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// La vue qui héberge le SwiftUI. Deux réglages en plus :
/// - accepter le premier clic même si Capri n'est pas l'app active (sinon il faudrait cliquer deux fois) ;
/// - une « zone de suivi » de la souris active en permanence : le survol marche même quand la
///   fenêtre n'a pas le focus (c'est toujours le cas ici).
final class RadarHostingView<Content: View>: NSHostingView<Content> {
    var onHover: (Bool) -> Void = { _ in }
    /// Clic droit (ou ctrl+clic) n'importe où sur le bandeau : le menu de Capri.
    var onMenu: (NSEvent, NSView) -> Void = { _, _ in }
    override func rightMouseDown(with event: NSEvent) { onMenu(event, self) }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { onMenu(event, self) } else { super.mouseDown(with: event) }
    }
    private var area: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        self.area = area
    }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); onHover(true) }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); onHover(false) }
}

/// L'état d'un bandeau (un par écran) : replié ou déplié.
@MainActor
final class RadarStripState: ObservableObject {
    let screenID: CGDirectDisplayID
    @Published var expanded = false
    /// Le bandeau de l'écran principal affiche aussi le message d'autorisation.
    @Published var isPrimary = false
    init(screenID: CGDirectDisplayID) { self.screenID = screenID }
}

// MARK: - Le chef du bandeau

/// UN seul bandeau, juste sous la barre des menus, centré sur l'écran où tu travailles : celui de
/// la fenêtre au premier plan (on attend qu'il soit stable 1 s pour ne pas sautiller), ou l'écran
/// choisi dans le menu « Écran du bandeau ».
///
/// La fenêtre est (re)placée quand les écrans changent et au réveil, toujours depuis la boucle
/// principale (`DispatchQueue.main.async`), jamais depuis une boucle de rendu : déplacer une fenêtre
/// pendant que SpriteKit dessine avait figé Capri le 9 novembre (voir PetController).
@MainActor
final class RadarStripController {
    private let hub: Hub
    private let agents: AgentManager
    private let state = RadarStripState(screenID: 0)
    private var panel: RadarPanel?
    private var host: NSView?
    private var size: CGSize?
    private var collapseWork: DispatchWorkItem?
    private var subscriptions: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private var screenTimer: Timer?
    /// L'écran candidat (fenêtre au premier plan) et depuis quand il l'est : on change après 1 s.
    private var pending: (id: CGDirectDisplayID, since: Date)?
    private(set) var isRunning = false
    /// L'écran du bandeau.
    private(set) var screenID: CGDirectDisplayID?

    /// Clic sur « CAPRI » : ouvrir/fermer le détail (sessions, dépôts, nouvel agent).
    var onCapri: () -> Void = {}
    /// Le menu habituel de Capri (clic droit sur le bandeau, ou bouton ⋯).
    var menuProvider: () -> NSMenu? = { nil }
    /// Le bandeau a bougé ou changé de taille / d'écran : les alertes et le panneau suivent.
    var onLayout: () -> Void = {}
    /// Vrai quand le bandeau ne doit pas changer d'écran (le panneau de droite est ouvert dessous).
    var isPinned: () -> Bool = { false }
    /// Le nom de l'écran choisi dans le menu (vide = « Celui où je travaille »).
    var preferredScreenName: () -> String = { "" }
    /// Clic sur un dépôt, un worktree ou sa branche : une nouvelle discussion dans ce dossier.
    var onLaunch: (GitRepoInfo) -> Void = { _ in }
    /// Clic sur une session de Capri : sa discussion dans le panneau de droite.
    var onOpenAgent: (AgentRunner) -> Void = { _ in }
    /// Clic sur une session externe : sa fenêtre VS Code devant.
    var onExternal: (ExternalSession) -> Void = { _ in }
    /// « Retirer du hub » une session de Capri.
    /// Ouvrir / fermer le panneau des projets (à gauche).
    var onProjects: () -> Void = {}
    /// « Ranger les worktrees » (voir WorktreeJanitor.swift).
    var onCleanWorktrees: () -> Void = {}
    var onRemoveAgent: (AgentRunner) -> Void = { _ in }

    /// L'état des PR et de la CI de chaque branche (via `gh`, s'il est installé et connecté).
    let ci = CIWatcher()

    init(hub: Hub, agents: AgentManager) {
        self.hub = hub
        self.agents = agents
        ci.repos = { [weak hub] in hub?.allRepos ?? [] }
        state.isPrimary = true
    }

    var screen: NSScreen? { NSScreen.screens.first { $0.displayID == screenID } }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        hub.start()
        // Laisse le radar trouver les dépôts avant la première question à GitHub.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in if self?.isRunning == true { self?.ci.start() } }
        screenID = Self.chooseScreen(preferred: preferredScreenName(), frontmost: Self.frontmostWindowScreen(),
                                     screens: NSScreen.screens)?.displayID
        buildPanel()
        hub.$screens.combineLatest(hub.$trusted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.show() } }
            .store(in: &subscriptions)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        })
        // Retour dans une app : autorisation peut-être accordée, et peut-être un autre écran.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hub.recheckTrust(); self?.checkScreen() }
        })
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkScreen() } }
        RunLoop.main.add(timer, forMode: .common)
        screenTimer = timer
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        ci.stop()
        subscriptions.removeAll()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        screenTimer?.invalidate()
        screenTimer = nil
        panel?.orderOut(nil)
        panel = nil
        host = nil
        size = nil
        hub.stop()
    }

    /// Menu « Écran du bandeau » : on applique tout de suite.
    func preferenceChanged() {
        pending = nil
        if let target = Self.chooseScreen(preferred: preferredScreenName(), frontmost: Self.frontmostWindowScreen(), screens: NSScreen.screens) {
            move(to: target.displayID)
        }
    }

    private func screensChanged() {
        // Au réveil, macOS réarrange parfois les écrans en plusieurs fois : on refait aussi 2 s après.
        let redo = { [weak self] in
            guard let self, self.isRunning else { return }
            if self.screen == nil { self.screenID = NSScreen.screens.first?.displayID }
            self.hub.screensChanged()
            self.place()
            self.onLayout()
        }
        DispatchQueue.main.async(execute: redo)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: redo)
    }

    // MARK: Quel écran ?

    /// L'écran voulu : celui choisi par son nom dans le menu (s'il est branché), sinon celui de la
    /// fenêtre au premier plan, sinon le principal.
    static func chooseScreen(preferred: String, frontmost: NSScreen?, screens: [NSScreen]) -> NSScreen? {
        if !preferred.isEmpty, let named = screens.first(where: { $0.localizedName == preferred }) { return named }
        return frontmost ?? screens.first
    }

    /// L'écran de la fenêtre au premier plan. CGWindowList donne la position des fenêtres sans
    /// aucune autorisation (seuls leurs titres en demanderaient une) ; la première fenêtre « normale »
    /// (couche 0) de l'app active, dans l'ordre de superposition, est celle de devant.
    static func frontmostWindowScreen() -> NSScreen? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(),   // Capri elle-même : on ne bouge pas
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let primary = NSScreen.screens.first else { return nil }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 100, rect.height > 100 else { continue }
            // Mêmes coordonnées que l'Accessibilité (origine en haut à gauche de l'écran principal).
            let frame = WindowWatcher.cocoaFrame(fromAX: rect, primaryScreenHeight: primary.frame.height)
            return Hub.screen(for: frame, among: NSScreen.screens)
        }
        return nil
    }

    /// Appelé toutes les 0,5 s et quand l'app active change : le bandeau suit l'écran où tu travailles,
    /// mais seulement quand cet écran est le même depuis 1 s.
    private func checkScreen() {
        guard isRunning, preferredScreenName().isEmpty || !NSScreen.screens.contains(where: { $0.localizedName == preferredScreenName() }) else { return }
        // Panneau de droite ouvert : le bandeau reste avec lui sur cet écran.
        if isPinned() { pending = nil; return }
        guard let target = Self.frontmostWindowScreen()?.displayID, target != screenID else { pending = nil; return }
        if let pending, pending.id == target {
            if Date().timeIntervalSince(pending.since) >= 1 {
                self.pending = nil
                move(to: target)
            }
        } else {
            pending = (target, Date())
        }
    }

    private func move(to id: CGDirectDisplayID) {
        guard id != screenID else { return }
        screenID = id
        state.expanded = false
        place()
        onLayout()
    }

    // MARK: Fenêtre

    private func buildPanel() {
        let panel = RadarPanel()
        let view = RadarStripView(hub: hub, agents: agents, state: state, ci: ci,
                                  onRaise: { [weak self] window in self?.hub.raise(window) },
                                  onLaunch: { [weak self] repo in
                                      log.notice("Encart : clic sur le dépôt \(repo.name, privacy: .public)")
                                      self?.onLaunch(repo)
                                  },
                                  onOpenAgent: { [weak self] agent in
                                      log.notice("Encart : clic sur l'agent \(agent.title, privacy: .public)")
                                      self?.onOpenAgent(agent)
                                  },
                                  onExternal: { [weak self] session in
                                      log.notice("Encart : clic sur la session \(session.name, privacy: .public)")
                                      self?.onExternal(session)
                                  },
                                  onProjects: { [weak self] in self?.onProjects() },
                                  onCleanWorktrees: { [weak self] in self?.onCleanWorktrees() },
                                  onRemoveAgent: { [weak self] agent in self?.onRemoveAgent(agent) },
                                  onSize: { [weak self] size in self?.contentSized(size) },
                                  onCapri: { [weak self] in self?.state.expanded.toggle(); self?.onCapri() },
                                  onMenu: { [weak self] in self?.popUpMenu(at: nil, in: nil) },
                                  screenName: { [weak self] in self?.screen?.localizedName })
        let host = RadarHostingView(rootView: view)
        host.sizingOptions = []   // c'est nous qui donnons sa taille à la fenêtre
        host.onHover = { [weak self] inside in self?.hover(inside) }
        host.onMenu = { [weak self] event, view in self?.popUpMenu(at: event, in: view) }
        panel.contentView = host
        self.panel = panel
        self.host = host
        show()
    }

    private func show() {
        guard isRunning, let panel else { return }
        place()
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// SwiftUI nous dit la taille de son contenu : on ajuste la fenêtre, au prochain tour de boucle
    /// (changer la taille d'une fenêtre PENDANT que SwiftUI la met en page est interdit).
    private func contentSized(_ newSize: CGSize) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.size != newSize else { return }
            self.size = newSize
            self.place()
        }
    }

    /// Juste sous la barre des menus (le haut de `visibleFrame`), centré sur l'écran.
    private func place() {
        guard let panel, let host, let screen = screen ?? NSScreen.screens.first else { return }
        let size = self.size ?? host.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let top = screen.visibleFrame.maxY
        let frame = NSRect(x: (screen.frame.midX - size.width / 2).rounded(), y: (top - size.height).rounded(),
                           width: size.width.rounded(.up), height: size.height.rounded(.up))
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            onLayout()
        }
    }

    /// Le point sous le bandeau REPLIÉ : la bulle de discussion et les alertes s'y accrochent.
    /// On part du haut (8 points de marge pour le halo, puis 28 d'encart) : quand le bandeau se
    /// déplie au survol, il passe par-dessus un moment, mais rien ne saute pendant que tu tapes.
    func anchor(for id: CGDirectDisplayID?) -> CGPoint? {
        guard isRunning, let panel, panel.isVisible, id == nil || id == screenID else { return nil }
        return CGPoint(x: panel.frame.midX, y: panel.frame.maxY - 8 - 30)
    }

    /// Affiche le menu de Capri sous la souris.
    private func popUpMenu(at event: NSEvent?, in view: NSView?) {
        guard let menu = menuProvider() else { return }
        if let event, let view {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    /// Survol : on déplie tout de suite, on replie un peu après la sortie (sinon le bandeau
    /// clignoterait quand la souris frôle son bord pendant qu'il change de taille).
    private func hover(_ inside: Bool) {
        guard hub.trusted else { return }
        collapseWork?.cancel()
        if inside {
            state.expanded = true
        } else {
            let work = DispatchWorkItem { [weak self] in self?.state.expanded = false }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }
}

// MARK: - Le contenu (SwiftUI)

/// Le fond du bandeau : la même recette que les bulles de Capri (NeonBubbleBackground),
/// sombre, translucide, bordure magenta qui brille, mais sans pointe.
struct NeonPillBackground: View {
    var radius: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(.ultraThinMaterial)
            .overlay(shape.fill(Theme.background.opacity(0.82)))
            .overlay(shape.stroke(Theme.magenta.opacity(0.9), lineWidth: 1.2))
            .shadow(color: Theme.magenta.opacity(0.55), radius: 5)
    }
}

/// Une session affichée dans le bandeau : un agent de Capri ou une session Claude externe.
struct RadarSession: Identifiable {
    let id: String
    var light: AgentLight
    var title: String
    var branch: String?
    var folder: String
    var startedAt: Date
    var isCapri: Bool
    /// Elle travaille dans un dossier de la fenêtre VS Code au premier plan.
    var isFrontWindow = false
    var agent: AgentRunner?
    var external: ExternalSession?
    /// Ses sous-agents (Task/Agent), lus dans le flux (agents de Capri) ou dans le transcript (externes).
    var subagents: [AgentSubagent] = []

    var isActive: Bool { light == .working || light == .waiting || light == .finished }
}

/// L'arbre du bandeau déplié : sous quelle ligne (dépôt, worktree, sous-module) ranger chaque session.
enum RadarTree {
    /// La ligne la plus précise qui contient ce dossier (« ped/.claude/worktrees/x » → le worktree, pas « ped »).
    static func deepest(_ folder: String, among paths: [String]) -> String? {
        paths.filter { folder == $0 || folder.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }

    /// (identifiant, dossier) des sessions → par ligne, et celles qui ne sont dans aucun dépôt.
    static func place(_ sessions: [(id: String, folder: String)], among paths: [String]) -> (byPath: [String: [String]], others: [String]) {
        var byPath: [String: [String]] = [:]
        var others: [String] = []
        for session in sessions {
            if let path = deepest(session.folder, among: paths) { byPath[path, default: []].append(session.id) }
            else { others.append(session.id) }
        }
        return (byPath, others)
    }
}

/// Quelle session montrer dans l'encart replié (et combien d'autres sont actives, le « +N »).
enum RadarSummary {
    /// 1. une session qui attend ta permission ; 2. celle de la fenêtre VS Code de devant si elle
    /// travaille ; 3. le dernier agent de Capri qui travaille ou a fini (pas encore vu) ;
    /// 4. la dernière session.
    static func pick(_ sessions: [RadarSession]) -> (session: RadarSession?, others: Int) {
        let latest = sessions.sorted { $0.startedAt > $1.startedAt }
        let chosen = latest.first { $0.light == .waiting }
            ?? latest.first { $0.isFrontWindow && $0.light == .working }
            ?? latest.first { $0.isCapri && ($0.light == .working || $0.light == .finished) }
            ?? latest.first
        let others = sessions.filter { $0.isActive && $0.id != chosen?.id }.count
        return (chosen, others)
    }
}

struct RadarStripView: View {
    @ObservedObject var hub: Hub
    @ObservedObject var agents: AgentManager
    @ObservedObject var state: RadarStripState
    @ObservedObject var ci: CIWatcher
    var onRaise: (RadarWindow) -> Void
    var onLaunch: (GitRepoInfo) -> Void = { _ in }
    var onOpenAgent: (AgentRunner) -> Void = { _ in }
    var onExternal: (ExternalSession) -> Void = { _ in }
    var onProjects: () -> Void = {}
    var onCleanWorktrees: () -> Void = {}
    var onRemoveAgent: (AgentRunner) -> Void = { _ in }
    var onSize: (CGSize) -> Void
    var onCapri: () -> Void = {}
    var onMenu: () -> Void = {}
    var screenName: () -> String? = { nil }

    /// Toutes les fenêtres VS Code, de tous les écrans (avec le nom de leur écran).
    private var windows: [(window: RadarWindow, screen: String)] {
        hub.screens.flatMap { screen in
            let name = NSScreen.screens.first { $0.displayID == screen.id }?.localizedName ?? "?"
            return screen.windows.map { ($0, name) }
        }
    }

    /// La fenêtre VS Code au premier plan (si VS Code est l'app active).
    private var frontWindow: RadarWindow? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              WindowWatcher.bundleIDs.contains(front.bundleIdentifier ?? "") else { return nil }
        return windows.map(\.window).first { $0.window.isFocused && $0.window.pid == front.processIdentifier }
    }

    /// Toutes les sessions : agents de Capri et sessions externes.
    private var sessions: [RadarSession] {
        let repos = windows.flatMap { $0.window.groups.flatMap(\.all) }
        let frontPaths = Set(frontWindow?.groups.flatMap { $0.all.map(\.path) } ?? [])
        let mine = agents.agents.filter { !$0.liveElsewhere }.map { agent in
            // Son vrai dossier de travail (le worktree, s'il en a créé un) : l'arbre le range sous la bonne ligne.
            let place = RadarTree.deepest(agent.workingDirectory, among: repos.map(\.path)).flatMap { p in repos.first { $0.path == p } }
            return RadarSession(id: agent.id.uuidString, light: agent.light, title: agent.title,
                         branch: place?.branchLabel ?? agent.repo?.branchLabel,
                         folder: agent.workingDirectory, startedAt: agent.startedAt, isCapri: true,
                         isFrontWindow: frontPaths.contains(agent.folder), agent: agent, subagents: agent.subagents)
        }
        let others = agents.externals.map { session in
            RadarSession(id: session.id, light: session.light ?? .idle, title: session.name,
                         branch: RadarTree.deepest(session.cwd, among: repos.map(\.path)).flatMap { p in repos.first { $0.path == p } }?.branchLabel,
                         folder: session.cwd, startedAt: session.startedAt, isCapri: false,
                         isFrontWindow: frontPaths.contains(session.cwd), external: session,
                         subagents: agents.externalSubagents[session.sessionID] ?? [])
        }
        return mine + others
    }

    var body: some View {
        content
            .fixedSize()
            .padding(8)                    // place pour le halo néon
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
    }

    /// UN seul encart : « CAPRI · session · branche », qui se déplie vers le bas.
    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            capsule
            if hub.trusted && state.expanded {
                Rectangle().fill(Theme.magenta.opacity(0.3)).frame(height: 1).padding(.horizontal, 10)
                expandedView
            }
        }
        .background(NeonPillBackground(radius: 14))
    }

    // MARK: Replié

    private var capsule: some View {
        let summary = RadarSummary.pick(sessions)
        return HStack(spacing: 6) {
            Button(action: onCapri) {
                HStack(spacing: 5) {
                    Circle().fill(Theme.green).frame(width: 6, height: 6).shadow(color: Theme.green, radius: 3)
                    Text("CAPRI").font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Sessions, dépôts et nouvel agent (⌃⌥C : discuter avec Capri)")
            if !hub.trusted {
                separator
                Text("Autorise Capri dans Réglages > Confidentialité et sécurité > Accessibilité").foregroundStyle(Theme.text)
                Button("Ouvrir") {
                    if let url = CapriPermission.accessibility.settingsURL { NSWorkspace.shared.open(url) }
                }
                .buttonStyle(.plain).fontWeight(.bold).foregroundStyle(Theme.green)
            } else if let session = summary.session {
                separator
                Button { open(session) } label: {
                    HStack(spacing: 5) {
                        AgentLightView(light: session.light)
                        Text(session.title).foregroundStyle(Theme.text).frame(maxWidth: 260)
                        if let branch = session.branch {
                            Text("·").foregroundStyle(Theme.dim)
                            Text(branch).foregroundStyle(Theme.magenta)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if summary.others > 0 {
                    Text("+\(summary.others)").font(Theme.mono(10, .bold)).foregroundStyle(Theme.dim)
                        .help("\(summary.others) autre(s) session(s) active(s)")
                }
            } else if let repo = (frontWindow ?? windows.first?.window)?.primary {
                // Pas de session : le dépôt de la fenêtre VS Code de devant.
                separator
                Text(repo.name).foregroundStyle(Theme.text)
                separator
                Text(repo.branchLabel).foregroundStyle(Theme.magenta)
            }
            IconButton("sidebar.left", help: "Projets (⌃⌥P)", size: 15, hitSize: 26, action: onProjects)
            IconButton("ellipsis.circle", help: "Menu", size: 16, hitSize: 26, action: onMenu)
        }
        .font(Theme.mono(11))
        .lineLimit(1)
        .padding(.leading, 12).padding(.trailing, 4).frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture { if hub.trusted { state.expanded.toggle() } }
    }

    private var separator: some View { Text("·").foregroundStyle(Theme.dim) }

    private func open(_ session: RadarSession) {
        if let agent = session.agent { onOpenAgent(agent) } else if let external = session.external { onExternal(external) }
    }

    // MARK: Déplié

    /// UN arbre : chaque dépôt, puis ses worktrees et sous-modules, et sous chaque ligne (en retrait)
    /// les sessions qui tournent dans son dossier (la ligne la plus précise gagne). Les sessions hors
    /// de tout dépôt vont dans « Autres sessions », en bas. Clic sur une session = sa discussion ;
    /// sur une ligne de dépôt = une nouvelle discussion ; ↗ = la fenêtre VS Code devant.
    private var expandedView: some View {
        let tree = RadarTree.place(sessions.map { ($0.id, $0.folder) }, among: allRepos.map(\.path))
        let orphans = sessions.filter { tree.others.contains($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            if !windows.isEmpty {
                ForEach(windows, id: \.window.id) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Button { onRaise(entry.window) } label: {
                            HStack(spacing: 6) {
                                Text("▣").foregroundStyle(Theme.magenta)
                                Text(windowLabel(entry.window)).foregroundStyle(Theme.dim).lineLimit(1).frame(maxWidth: 300, alignment: .leading)
                                if hub.screens.count > 1 {
                                    Text(entry.screen).font(Theme.mono(9)).foregroundStyle(Theme.dim.opacity(0.8))
                                        .padding(.horizontal, 5).background(Capsule().stroke(Theme.dim.opacity(0.4)))
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        if entry.window.groups.isEmpty {
                            Text("   (pas de dépôt git)").foregroundStyle(Theme.dim)
                        }
                        ForEach(entry.window.groups) { group in
                            row(group.main, prefix: "", window: entry.window, tree: tree.byPath)
                            ForEach(group.worktrees) { row($0, prefix: "  ⎇ ", window: entry.window, tree: tree.byPath) }
                            ForEach(group.submodules) { row($0, prefix: "  ◫ ", window: entry.window, tree: tree.byPath) }
                        }
                    }
                }
            }
            if !orphans.isEmpty {
                Text("AUTRES SESSIONS").font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta).padding(.top, 2)
                ForEach(orphans.sorted { $0.startedAt > $1.startedAt }.prefix(8)) { session in sessionRow(session, indent: "") }
            }
            // Les totaux du jour (agents de Capri) : tours, durée, coût équivalent API.
            let today = agents.usage.totals(day: Date())
            if today.turns > 0 {
                Text("AUJOURD'HUI · " + today.label).font(Theme.mono(9.5)).foregroundStyle(Theme.dim).padding(.top, 2)
                    .help("Avec un abonnement, ce coût n'est pas facturé : c'est l'équivalent au tarif de l'API.")
            }
            Menu {
                ForEach(allRepos) { repo in Button("\(repo.name) · \(repo.branchLabel)") { onLaunch(repo) } }
            } label: {
                Label("Nouvel agent…", systemImage: "plus.circle").font(Theme.mono(12.5, .bold)).foregroundStyle(Theme.green)
                    .padding(.vertical, 5)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(allRepos.isEmpty)
            Button(action: onProjects) {
                Label("Projets… (⌃⌥P)", systemImage: "sidebar.left").font(Theme.mono(12.5, .bold)).foregroundStyle(Theme.magenta)
            }
            .buttonStyle(.plain)
            .help("Le panneau des projets : tes dépôts réunis en workspaces VS Code")
            Button(action: onCleanWorktrees) {
                Label("Ranger les worktrees d'agents…", systemImage: "trash.slash").font(Theme.mono(11)).foregroundStyle(Theme.dim)
            }
            .buttonStyle(.plain)
            .help("Supprime les worktrees .claude/worktrees/ des agents terminés ou fusionnés (avec confirmation)")
        }
        .font(Theme.mono(11))
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(minWidth: 380, alignment: .leading)
    }

    private var allRepos: [GitRepoInfo] {
        var result: [GitRepoInfo] = []
        for repo in windows.flatMap({ $0.window.groups.flatMap(\.all) }) where !result.contains(where: { $0.path == repo.path }) {
            result.append(repo)
        }
        return result
    }

    /// Le titre de la fenêtre sans le chemin : « fichier · dossier ».
    private func windowLabel(_ window: RadarWindow) -> String {
        let parts = WindowWatcher.parseTitle(window.window.title).segments.filter { !$0.hasPrefix("/") && !$0.hasPrefix("~/") }
        return parts.isEmpty ? "VS Code" : parts.joined(separator: " · ")
    }

    /// Une ligne : clic = nouvelle discussion ICI ; ↗ = VS Code devant. Dessous, en retrait, les
    /// sessions qui tournent dans CE dossier (dépôt, worktree ou sous-modules), avec leur branche.
    private func row(_ repo: GitRepoInfo, prefix: String, window: RadarWindow, tree: [String: [String]]) -> some View {
        let ids = Set(tree[repo.path] ?? [])
        let here = sessions.filter { ids.contains($0.id) }.sorted { $0.startedAt > $1.startedAt }
        let indent = String(repeating: " ", count: prefix.count + 2)
        return VStack(alignment: .leading, spacing: 2) {
            repoLine(repo, prefix: prefix, window: window)
            ForEach(here.prefix(8)) { session in sessionRow(session, indent: indent) }
        }
    }

    /// Une session dans l'arbre : sa lumière, son titre, son étiquette (capri, vscode, terminal…).
    /// Dessous, en retrait : ses sous-agents EN COURS (les finis restent visibles dans le panneau).
    private func sessionRow(_ session: RadarSession, indent: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            SessionRowView(session: session, indent: indent, tag: tag(session), onOpen: { open(session) },
                           onRemove: session.agent.map { agent in { onRemoveAgent(agent) } })
            ForEach(SubagentTracker.flattened(session.subagents).filter { $0.agent.state == .running }.prefix(6), id: \.agent.id) { item in
                Button { open(session) } label: {
                    SubagentRow(subagent: item.agent, indent: indent + "   ", depth: item.depth).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func tag(_ session: RadarSession) -> String {
        if session.isCapri { return "capri" }
        guard let external = session.external else { return "" }
        if let host = ProcessTree.hostApplication(of: external.pid)?.localizedName {
            return host.contains("Code") ? "vscode" : host.lowercased()
        }
        return external.kind
    }

    /// « #42 ✓ » : la PR de la branche et l'état de sa CI ; clic = la page GitHub.
    private func ciBadge(_ status: BranchCI) -> some View {
        let color: Color = status.state == .success ? Theme.green : status.state == .failure ? AgentLightView.color(.error)
            : status.state == .running ? AgentLightView.color(.working) : Theme.dim
        let text = (status.prNumber.map { "#\($0) " } ?? "CI ") + status.symbol
        return Text(text).foregroundStyle(color)
            .onTapGesture { if let url = status.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) } }
            .help(status.state == .failure ? "CI cassée — clic : ouvrir sur GitHub" : "PR / CI — clic : ouvrir sur GitHub")
    }

    private func repoLine(_ repo: GitRepoInfo, prefix: String, window: RadarWindow) -> some View {
        let isOpen = window.openPaths.contains(repo.path)
        return HStack(spacing: 6) {
            Button { onLaunch(repo) } label: {
                HStack(spacing: 6) {
                    Text(prefix + repo.name).foregroundStyle(isOpen ? Theme.green : Theme.text)
                        .fontWeight(isOpen ? .bold : .regular)
                    Text(repo.branchLabel).foregroundStyle(Theme.magenta)
                    Text(repo.changedLabel).foregroundStyle(repo.changed > 0 ? Theme.amber : Theme.dim)
                    if let sync = repo.syncLabel { Text(sync).foregroundStyle(Theme.green) }
                    if let status = ci.status(for: repo) { ciBadge(status) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Nouvelle discussion dans \(repo.path)")
            Spacer(minLength: 0)
            IconButton("arrow.up.forward.app", help: "Ouvrir dans VS Code") { onRaise(window) }
        }
    }
}


/// Une session dans l'arbre : clic = sa discussion ; au survol, ✕ « Retirer du hub » (sessions de Capri).
struct SessionRowView: View {
    let session: RadarSession
    let indent: String
    let tag: String
    var onOpen: () -> Void
    var onRemove: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onOpen) {
                HStack(spacing: 5) {
                    Text(indent + "↳").foregroundStyle(Theme.dim)
                    AgentLightView(light: session.light)
                    Text(session.title).foregroundStyle(session.light == .idle ? Theme.dim : Theme.text)
                        .lineLimit(1).frame(maxWidth: 280, alignment: .leading)
                    Text(session.light == .interrupted ? "interrompue" : tag).font(Theme.mono(9))
                        .foregroundStyle(session.light == .interrupted ? AgentLightView.color(.interrupted) : Theme.dim)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(session.folder)
            // Le bouton est TOUJOURS là (place réservée), juste invisible hors survol : sinon la ligne,
            // le bandeau et sa fenêtre changeaient de taille à chaque passage de la souris.
            if let onRemove {
                IconButton("xmark.circle", help: "Retirer du hub (la session reste reprenable dans VS Code)", action: onRemove)
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
        }
        .onHover { hovering = $0 }
    }
}
