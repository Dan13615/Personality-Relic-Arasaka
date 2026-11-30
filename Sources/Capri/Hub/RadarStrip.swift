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

// MARK: - Le chef des bandeaux

/// Un bandeau par écran, juste sous la barre des menus, centré.
///
/// Les fenêtres sont (re)créées quand les écrans changent et au réveil, toujours depuis la boucle
/// principale (`DispatchQueue.main.async`), jamais depuis une boucle de rendu : déplacer une fenêtre
/// pendant que SpriteKit dessine avait figé Capri le 9 novembre (voir PetController).
@MainActor
final class RadarStripController {
    private let hub: Hub
    private var strips: [CGDirectDisplayID: (panel: RadarPanel, state: RadarStripState, host: NSView)] = [:]
    private var sizes: [CGDirectDisplayID: CGSize] = [:]
    private var collapseWork: [CGDirectDisplayID: DispatchWorkItem] = [:]
    private var subscriptions: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private(set) var isRunning = false
    /// Clic sur la pastille « Capri » d'un écran : ouvrir/fermer la discussion sous ce bandeau.
    var onCapri: (CGDirectDisplayID) -> Void = { _ in }
    /// Le menu habituel de Capri (clic droit sur le bandeau, ou bouton ⋯).
    var menuProvider: () -> NSMenu? = { nil }
    /// Le bandeau a bougé ou changé de taille : les alertes et la bulle accrochées dessous suivent.
    var onLayout: () -> Void = {}

    /// Clic sur un dépôt, un worktree ou sa branche : le lanceur d'agent pour ce dossier.
    var onLaunch: (GitRepoInfo, CGDirectDisplayID) -> Void = { _, _ in }
    /// Clic sur la lumière d'un agent de Capri : sa vue d'avancée.
    var onOpenAgent: (AgentRunner, CGDirectDisplayID) -> Void = { _, _ in }
    /// Clic sur la lumière d'une session externe : sa fenêtre VS Code devant.
    var onExternal: (ExternalSession) -> Void = { _ in }
    private let agents: AgentManager

    init(hub: Hub, agents: AgentManager) {
        self.hub = hub
        self.agents = agents
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        hub.start()
        rebuildPanels()
        // À chaque changement du hub, on montre ou cache les bandeaux (un écran sans VS Code n'a rien).
        hub.$screens.combineLatest(hub.$trusted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateVisibility() } }
            .store(in: &subscriptions)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        })
        // Retour dans une app : si tu viens d'autoriser Capri dans les Réglages, on le voit tout de suite.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hub.recheckTrust() }
        })
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        subscriptions.removeAll()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        for strip in strips.values { strip.panel.orderOut(nil) }
        strips.removeAll()
        sizes.removeAll()
        hub.stop()
    }

    private func screensChanged() {
        // Au réveil, macOS réarrange parfois les écrans en plusieurs fois : on refait aussi 2 s après.
        DispatchQueue.main.async { [weak self] in self?.rebuildPanels(); self?.hub.screensChanged() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.rebuildPanels(); self?.hub.screensChanged() }
    }

    /// Crée un bandeau pour chaque nouvel écran, retire ceux des écrans débranchés, replace le reste.
    private func rebuildPanels() {
        guard isRunning else { return }
        let screens = NSScreen.screens
        let ids = Set(screens.map(\.displayID))
        for (id, strip) in strips where !ids.contains(id) {
            strip.panel.orderOut(nil)
            strips[id] = nil
            sizes[id] = nil
        }
        for (index, screen) in screens.enumerated() {
            let id = screen.displayID
            if strips[id] == nil {
                let state = RadarStripState(screenID: id)
                let panel = RadarPanel()
                let view = RadarStripView(hub: hub, agents: agents, state: state,
                                          onRaise: { [weak self] window in self?.hub.raise(window) },
                                          onLaunch: { [weak self] repo in self?.onLaunch(repo, id) },
                                          onOpenAgent: { [weak self] agent in self?.onOpenAgent(agent, id) },
                                          onExternal: { [weak self] session in self?.onExternal(session) },
                                          onSize: { [weak self] size in self?.contentSized(size, screen: id) },
                                          onCapri: { [weak self] in self?.onCapri(id) },
                                          onMenu: { [weak self] in self?.popUpMenu(at: nil, in: nil) })
                let host = RadarHostingView(rootView: view)
                host.sizingOptions = []   // c'est nous qui donnons sa taille à la fenêtre
                host.onHover = { [weak self] inside in self?.hover(inside, screen: id) }
                host.onMenu = { [weak self] event, view in self?.popUpMenu(at: event, in: view) }
                panel.contentView = host
                strips[id] = (panel, state, host)
            }
            strips[id]?.state.isPrimary = index == 0
        }
        updateVisibility()
    }

    private func updateVisibility() {
        guard isRunning else { return }
        for (id, strip) in strips {
            // Le bandeau est toujours là quand le radar est allumé : sa pastille « Capri » remplace
            // l'avatar (discussion, menu), même sur un écran sans VS Code.
            place(id)
            if !strip.panel.isVisible { strip.panel.orderFrontRegardless() }
        }
    }

    /// SwiftUI nous dit la taille de son contenu : on ajuste la fenêtre, au prochain tour de boucle
    /// (changer la taille d'une fenêtre PENDANT que SwiftUI la met en page est interdit).
    private func contentSized(_ size: CGSize, screen id: CGDirectDisplayID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sizes[id] != size else { return }
            self.sizes[id] = size
            self.place(id)
        }
    }

    /// Juste sous la barre des menus (le haut de `visibleFrame`), centré sur l'écran.
    private func place(_ id: CGDirectDisplayID) {
        guard let strip = strips[id], let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
        let size = sizes[id] ?? strip.host.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let top = screen.visibleFrame.maxY
        let frame = NSRect(x: (screen.frame.midX - size.width / 2).rounded(), y: (top - size.height).rounded(),
                           width: size.width.rounded(.up), height: size.height.rounded(.up))
        if strip.panel.frame != frame {
            strip.panel.setFrame(frame, display: true)
            onLayout()
        }
    }

    /// Le point sous le bandeau REPLIÉ d'un écran : la bulle et les alertes s'y accrochent.
    /// On part du haut (8 points de marge pour le halo, puis 26 de pastille) : quand le bandeau se
    /// déplie au survol, il passe par-dessus un moment, mais la bulle ne saute pas pendant que tu tapes.
    func anchor(for id: CGDirectDisplayID) -> CGPoint? {
        guard isRunning, let strip = strips[id], strip.panel.isVisible else { return nil }
        return CGPoint(x: strip.panel.frame.midX, y: strip.panel.frame.maxY - 8 - 26)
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
    private func hover(_ inside: Bool, screen id: CGDirectDisplayID) {
        guard let state = strips[id]?.state, hub.trusted else { return }
        collapseWork[id]?.cancel()
        if inside {
            state.expanded = true
        } else {
            let work = DispatchWorkItem { [weak state] in state?.expanded = false }
            collapseWork[id] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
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

struct RadarStripView: View {
    @ObservedObject var hub: Hub
    @ObservedObject var agents: AgentManager
    @ObservedObject var state: RadarStripState
    var onRaise: (RadarWindow) -> Void
    var onLaunch: (GitRepoInfo) -> Void = { _ in }
    var onOpenAgent: (AgentRunner) -> Void = { _ in }
    var onExternal: (ExternalSession) -> Void = { _ in }
    var onSize: (CGSize) -> Void
    var onCapri: () -> Void = {}
    var onMenu: () -> Void = {}

    private var windows: [RadarWindow] { hub.screens.first { $0.id == state.screenID }?.windows ?? [] }

    var body: some View {
        content
            .fixedSize()
            .padding(8)                    // place pour le halo néon
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
    }

    @ViewBuilder private var content: some View {
        HStack(alignment: .top, spacing: 6) {
            capriPill
            // Les agents qui ne sont dans aucune fenêtre VS Code de cet écran… s'affichent sur l'écran principal.
            if state.isPrimary {
                ForEach(orphanAgents) { agent in agentPill(agent) }
            }
            radarContent
        }
    }

    /// La pastille « Capri » : elle remplace l'avatar quand le radar est allumé.
    /// Clic = discussion sous le bandeau ; ⋯ (ou clic droit) = son menu.
    private var capriPill: some View {
        HStack(spacing: 4) {
            Button(action: onCapri) {
                HStack(spacing: 5) {
                    Circle().fill(Theme.green).frame(width: 6, height: 6).shadow(color: Theme.green, radius: 3)
                    Text("CAPRI").font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Discuter avec Capri (⌃⌥C)")
            Button(action: onMenu) {
                Text("⋯").font(Theme.mono(12, .bold)).foregroundStyle(Theme.dim).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Le menu de Capri")
        }
        .padding(.horizontal, 10).frame(height: 24)
        .background(NeonPillBackground(radius: 12))
    }

    @ViewBuilder private var radarContent: some View {
        if !hub.trusted {
            if state.isPrimary { permissionPill }
        } else if state.expanded {
            expandedView
        } else {
            collapsedView
        }
    }

    // Sans l'autorisation d'Accessibilité, le radar est aveugle : on explique quoi faire.
    private var permissionPill: some View {
        HStack(spacing: 10) {
            Text("◉ RADAR").font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta)
            Text("Autorise Capri dans Réglages > Confidentialité et sécurité > Accessibilité")
                .font(Theme.mono(11)).foregroundStyle(Theme.text)
            Button("Ouvrir") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.plain)
            .font(Theme.mono(11, .bold))
            .foregroundStyle(Theme.green)
        }
        .padding(.horizontal, 12).frame(height: 28)
        .background(NeonPillBackground(radius: 14))
    }

    // Replié : une pastille par fenêtre VS Code, « repo · branche · N modifiés ».
    private var collapsedView: some View {
        HStack(spacing: 6) {
            ForEach(windows) { window in
                pill(window)
                    .onTapGesture { state.expanded = true }
            }
        }
    }

    private func pill(_ window: RadarWindow) -> some View {
        HStack(spacing: 5) {
            Circle().fill(dotColor(window.primary)).frame(width: 6, height: 6)
            Text(window.primary?.name ?? window.fallbackName).foregroundStyle(Theme.text)
            if let repo = window.primary {
                Text("·").foregroundStyle(Theme.dim)
                Text(repo.branchLabel).foregroundStyle(Theme.magenta)
                Text("·").foregroundStyle(Theme.dim)
                Text(repo.changedLabel).foregroundStyle(repo.changed > 0 ? Theme.amber : Theme.dim)
                if let sync = repo.syncLabel { Text(sync).foregroundStyle(Theme.green) }
            }
            if window.window.folders.count > 1 {
                Text("+\(window.window.folders.count - 1)").foregroundStyle(Theme.dim)
            }
            // Les agents qui travaillent dans les dépôts de cette fenêtre : lumière + titre du plus actif.
            let active = activity(in: window)
            if !active.isEmpty {
                Text("│").foregroundStyle(Theme.dim.opacity(0.5))
                ForEach(Array(active.prefix(3).enumerated()), id: \.offset) { _, item in AgentLightView(light: item.light) }
                if let title = active.first?.title { Text(title).foregroundStyle(Theme.text.opacity(0.85)).frame(maxWidth: 160) }
            }
        }
        .font(Theme.mono(11))
        .lineLimit(1)
        .padding(.horizontal, 10).frame(height: 24)
        .background(NeonPillBackground(radius: 12))
        .contentShape(Rectangle())
    }

    // Déplié : chaque fenêtre, ses dépôts, leurs worktrees et sous-modules. Un clic = la fenêtre devant.
    private var expandedView: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(windows) { window in
                VStack(alignment: .leading, spacing: 3) {
                    Button { onRaise(window) } label: {
                        HStack(spacing: 6) {
                            Text("▣").foregroundStyle(Theme.magenta)
                            Text(windowLabel(window))
                                .foregroundStyle(Theme.dim).lineLimit(1).frame(maxWidth: 360, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                    if window.groups.isEmpty {
                        Text("   (pas de dépôt git)").foregroundStyle(Theme.dim)
                    }
                    ForEach(window.groups) { group in
                        row(group.main, prefix: "", window: window)
                        ForEach(group.worktrees) { row($0, prefix: "  ⎇ ", window: window) }
                        ForEach(group.submodules) { row($0, prefix: "  ◫ ", window: window) }
                    }
                }
            }
        }
        .font(Theme.mono(11))
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(minWidth: 320, alignment: .leading)
        .background(NeonPillBackground(radius: 12))
    }

    /// Le titre de la fenêtre sans le chemin (déjà visible dans les lignes) : « fichier · dossier ».
    private func windowLabel(_ window: RadarWindow) -> String {
        let parts = WindowWatcher.parseTitle(window.window.title).segments.filter { !$0.hasPrefix("/") && !$0.hasPrefix("~/") }
        return parts.isEmpty ? "VS Code" : parts.joined(separator: " · ")
    }

    /// Une ligne : clic = lancer un agent ICI ; ↗ = la fenêtre VS Code devant ; les lumières des agents
    /// de ce dossier (clic = leur vue d'avancée, ou leur fenêtre pour une session externe).
    private func row(_ repo: GitRepoInfo, prefix: String, window: RadarWindow) -> some View {
        let isOpen = window.openPaths.contains(repo.path)
        return HStack(spacing: 6) {
            Button { onLaunch(repo) } label: {
                HStack(spacing: 6) {
                    Text(prefix + repo.name).foregroundStyle(isOpen ? Theme.green : Theme.text)
                        .fontWeight(isOpen ? .bold : .regular)
                    Text(repo.branchLabel).foregroundStyle(Theme.magenta)
                    Text(repo.changedLabel).foregroundStyle(repo.changed > 0 ? Theme.amber : Theme.dim)
                    if let sync = repo.syncLabel { Text(sync).foregroundStyle(Theme.green) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Lancer un agent dans \(repo.path)")
            ForEach(agentsIn(repo.path)) { agent in
                Button { onOpenAgent(agent) } label: {
                    HStack(spacing: 4) {
                        AgentLightView(light: agent.light)
                        Text(agent.title).foregroundStyle(Theme.text.opacity(0.85)).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                    }
                }
                .buttonStyle(.plain)
            }
            ForEach(agents.externals.filter { $0.cwd == repo.path && $0.light != nil }) { session in
                Button { onExternal(session) } label: {
                    HStack(spacing: 4) {
                        AgentLightView(light: session.light ?? .idle)
                        Text(session.name).foregroundStyle(Theme.dim).lineLimit(1).frame(maxWidth: 140, alignment: .leading)
                    }
                }
                .buttonStyle(.plain)
                .help("Session \(session.kind) : clic = sa fenêtre")
            }
            Spacer(minLength: 0)
            Button { onRaise(window) } label: { Text("↗").foregroundStyle(Theme.dim) }
                .buttonStyle(.plain)
                .help("Mettre la fenêtre VS Code devant")
        }
    }

    // MARK: Agents dans le bandeau

    /// Les agents de Capri qui travaillent dans ce dossier (ou dans un worktree créé depuis lui).
    private func agentsIn(_ path: String) -> [AgentRunner] {
        agents.agents.filter { $0.folder == path }
    }

    private struct Activity { let light: AgentLight; let title: String }

    /// Agents et sessions externes actifs dans les dépôts d'une fenêtre (les plus urgents d'abord).
    private func activity(in window: RadarWindow) -> [Activity] {
        let paths = Set(window.groups.flatMap { $0.all.map(\.path) })
        let mine = agents.agents.filter { paths.contains($0.folder) && $0.light != .idle }.map { Activity(light: $0.light, title: $0.title) }
        let others = agents.externals.filter { paths.contains($0.cwd) }.compactMap { s in s.light.map { Activity(light: $0, title: s.name) } }
        let rank: (AgentLight) -> Int = { switch $0 { case .waiting: 0; case .working: 1; case .error: 2; case .finished: 3; case .idle: 4 } }
        return (mine + others).sorted { rank($0.light) < rank($1.light) }
    }

    /// Les agents de Capri dont le dossier n'est dans aucune fenêtre VS Code.
    private var orphanAgents: [AgentRunner] {
        let paths = Set(hub.screens.flatMap { $0.windows.flatMap { $0.groups.flatMap { $0.all.map(\.path) } } })
        return agents.agents.filter { !paths.contains($0.folder) && $0.light != .idle }
    }

    private func agentPill(_ agent: AgentRunner) -> some View {
        Button { onOpenAgent(agent) } label: {
            HStack(spacing: 5) {
                AgentLightView(light: agent.light)
                Text(agent.title).foregroundStyle(Theme.text).lineLimit(1).frame(maxWidth: 180)
            }
            .font(Theme.mono(11))
            .padding(.horizontal, 10).frame(height: 24)
            .background(NeonPillBackground(radius: 12))
        }
        .buttonStyle(.plain)
    }

    private func dotColor(_ repo: GitRepoInfo?) -> Color {
        guard let repo else { return Theme.dim }
        return repo.changed > 0 ? Theme.amber : Theme.green
    }
}
