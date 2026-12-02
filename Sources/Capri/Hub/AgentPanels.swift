import AppKit
import Combine
import SwiftUI

/// Une vue posée dans une bulle néon dont la pointe remonte vers le bandeau du radar.
struct AnchoredBubble<Content: View>: View {
    @ObservedObject var layout: BubbleLayout
    let content: Content
    var body: some View {
        content
            .padding(layout.tail.insets)
            .background(NeonBubbleBackground(tail: layout.tail))
            .padding(ChatWindowController.margin)
    }
}

// MARK: - Le panneau de droite

/// Un onglet du panneau : une discussion (agent) ou un brouillon (nouvelle discussion pas encore lancée).
enum SideTab: Identifiable {
    case agent(AgentRunner)
    case draft(LauncherModel)

    var id: String {
        switch self {
        case .agent(let agent): return "agent-" + agent.id.uuidString
        case .draft(let model): return "draft-" + model.id.uuidString
        }
    }
}

/// Ce que le panneau de droite affiche : ses onglets et celui qui est choisi.
@MainActor
final class SidePanelModel: ObservableObject {
    @Published var tabs: [SideTab] = []
    @Published var selected: String?
    /// Agrandi : presque tout l'écran (une marge de chaque côté) au lieu du quart droit.
    @Published var expanded = false

    var current: SideTab? { tabs.first { $0.id == selected } ?? tabs.first }
}

/// Les actions du panneau, fournies par le contrôleur (lancer, relancer, arrêter…).
struct SideActions {
    var launch: (LauncherModel) -> Void = { _ in }
    var send: (AgentRunner, String, [URL]) -> Void = { _, _, _ in }
    var stop: (AgentRunner) -> Void = { _ in }
    var openVSCode: (AgentRunner) -> Void = { _ in }
    var terminal: (AgentRunner) -> Void = { _ in }
    var remove: (AgentRunner) -> Void = { _ in }
    var closeTab: (SideTab) -> Void = { _ in }
    var hide: () -> Void = {}
    var toggleExpanded: () -> Void = {}
}

/// Les discussions avec le code, dans un panneau collé au bord DROIT de l'écran du bandeau :
/// un quart de sa largeur (au moins 360 points), toute sa hauteur utile (de sous la barre des
/// menus jusqu'au-dessus du Dock). Il flotte sur tous les Spaces, ne vole pas le focus en
/// apparaissant, mais prend le clavier quand tu cliques dedans pour taper.
/// On ne touche jamais à tes fenêtres VS Code : le panneau passe simplement par-dessus.
@MainActor
final class SidePanelController {
    let model = SidePanelModel()
    var actions = SideActions()
    /// L'écran où se coller (celui du bandeau).
    var screen: () -> NSScreen? = { NSScreen.main }
    private let panel = ChatPanel()
    private var subscription: AnyCancellable?
    /// Vrai une fois la vue SwiftUI posée dans la fenêtre.
    /// (Bug du 30 novembre : on testait `panel.contentView == nil`, mais une fenêtre AppKit a
    /// TOUJOURS une vue de contenu vide par défaut. La vue n'était donc jamais posée : le panneau
    /// s'ouvrait bien à droite… complètement transparent, donc invisible.)
    private var isHosted = false

    init() {
        // Échap : agrandi → on revient à droite ; à droite → on masque.
        panel.onCancel = { [weak self] in
            guard let self else { return }
            if self.model.expanded { self.toggleExpanded() } else { self.hide() }
        }
        // L'onglet choisi change : on note quel agent est « vu » (pas d'alerte, lumière verte → grise).
        subscription = model.$selected.combineLatest(model.$tabs).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateViewed() } }
    }

    var isVisible: Bool { panel.isVisible }

    /// Test : l'image du contenu du panneau (sans autorisation « Enregistrement de l'écran » :
    /// Capri dessine sa propre fenêtre dans une image).
    func snapshot(to path: String) -> Bool {
        guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        return (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
    }

    /// Test : de VRAIES touches envoyées à la fenêtre du panneau (comme le clavier), dans le
    /// dernier champ de texte : « a », Entrée, « b », puis ⌘↩. Renvoie le texte avant ⌘↩.
    func typeForTest() -> String? {
        func fields(in view: NSView) -> [CapriTextView] {
            (view as? CapriTextView).map { [$0] } ?? view.subviews.flatMap(fields(in:))
        }
        guard let root = panel.contentView, let field = fields(in: root).last else { return nil }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: panel.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                    panel.sendEvent(event)
                }
            }
        }
        key("a", code: 0)
        key("\r", code: 36)
        key("b", code: 11)
        let before = field.string
        key("\r", code: 36, flags: .command)
        return before
    }

    /// Test : comme la touche Échap dans le panneau.
    func escapeForTest() { panel.cancelOperation(nil) }

    /// Test : les infos de la fenêtre.
    var debugInfo: [String: Any] {
        ["key": panel.isKeyWindow, "level": panel.level.rawValue, "occlusionVisible": panel.occlusionState.contains(.visible),
         "alpha": panel.alphaValue, "content": NSStringFromRect(panel.contentView?.frame ?? .zero),
         "fitting": NSStringFromSize(panel.contentView?.fittingSize ?? .zero)]
    }
    var frame: CGRect { panel.frame }
    var screenID: CGDirectDisplayID? { isVisible ? screen()?.displayID : nil }

    /// Le cadre du panneau pour une zone d'écran utile (`visibleFrame`).
    /// La marge autour du panneau agrandi (jamais moins de 24 points).
    static let expandedMargin: CGFloat = 32
    /// La hauteur du bandeau replié avec son halo (8 + 30 + 8) : le panneau agrandi commence dessous.
    static let capsuleHeight: CGFloat = 46

    /// Agrandi : la zone utile de l'écran (sous la barre des menus, au-dessus du Dock), moins une marge
    /// de chaque côté ; en haut, la marge commence SOUS le bandeau, qui reste visible.
    static func expandedFrame(for visible: CGRect) -> CGRect {
        let margin = max(24, min(expandedMargin, visible.width / 10, visible.height / 10))
        return CGRect(x: visible.minX + margin, y: visible.minY + margin,
                      width: visible.width - 2 * margin, height: visible.height - 2 * margin - capsuleHeight).integral
    }

    /// Le réglage gardé (agrandi ou à droite) : lu au lancement, écrit à chaque bascule.
    var onExpandedChange: (Bool) -> Void = { _ in }

    /// Agrandir / remettre à droite (bouton, ou ⌃⌘F). Les agents ne sont pas touchés.
    func toggleExpanded() {
        model.expanded.toggle()
        onExpandedChange(model.expanded)
        log.notice("Panneau de droite : \(self.model.expanded ? "agrandi" : "à droite")")
        place(animated: true)
    }

    static func frame(for visible: CGRect) -> CGRect {
        let width = min(visible.width, max(360, (visible.width / 4).rounded(.down)))
        return CGRect(x: visible.maxX - width, y: visible.minY, width: width, height: visible.height)
    }

    // MARK: Onglets

    func openDraft(_ draft: LauncherModel) {
        // Un brouillon déjà ouvert pour ce dossier : on le reprend.
        if case .draft(let existing)? = model.tabs.first(where: { if case .draft(let d) = $0 { return d.folder == draft.folder }; return false }) {
            model.selected = SideTab.draft(existing).id
        } else {
            model.tabs.append(.draft(draft))
            model.selected = SideTab.draft(draft).id
        }
        show(key: true)
    }

    func open(_ agent: AgentRunner, focus: Bool = true) {
        if !model.tabs.contains(where: { $0.id == SideTab.agent(agent).id }) { model.tabs.append(.agent(agent)) }
        model.selected = SideTab.agent(agent).id
        show(key: focus)
    }

    /// Le brouillon devient une vraie discussion, au même endroit dans les onglets.
    func replace(draft: LauncherModel, with agent: AgentRunner) {
        if let index = model.tabs.firstIndex(where: { $0.id == SideTab.draft(draft).id }) {
            model.tabs[index] = .agent(agent)
        } else {
            model.tabs.append(.agent(agent))
        }
        model.selected = SideTab.agent(agent).id
        show(key: true)
    }

    func close(_ tab: SideTab) {
        model.tabs.removeAll { $0.id == tab.id }
        if model.selected == tab.id { model.selected = model.tabs.last?.id }
        if model.tabs.isEmpty { hide() }
    }

    func remove(agent: AgentRunner) { close(.agent(agent)) }

    func isShowing(_ agent: AgentRunner) -> Bool {
        isVisible && model.current?.id == SideTab.agent(agent).id
    }

    // MARK: Fenêtre

    func show(key: Bool) {
        log.notice("Panneau de droite : ouvert (\(self.model.tabs.count) onglet(s))")
        if !isHosted {
            let host = NSHostingView(rootView: SidePanelView(model: model, actions: { [weak self] in self?.actions ?? SideActions() }))
            // C'est NOUS qui donnons sa taille à la fenêtre : sans ça, SwiftUI la ré-agrandit à la
            // taille « idéale » de son contenu (le panneau agrandi débordait de 18 points en bas).
            host.sizingOptions = []
            panel.contentView = host
            isHosted = true
        }
        place()
        if key { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
        log.notice("Panneau de droite : cadre \(NSStringFromRect(self.panel.frame), privacy: .public) sur \(self.screen()?.localizedName ?? "?", privacy: .public), contenu \(NSStringFromSize(self.panel.contentView?.fittingSize ?? .zero), privacy: .public)")
        updateViewed()
    }

    /// ✕ ou Échap : on cache. Les agents continuent, leur lumière reste dans le bandeau.
    func hide() {
        if panel.isVisible { log.notice("Panneau de droite : masqué") }
        panel.orderOut(nil)
        updateViewed()
    }

    /// Écrans modifiés, réveil, bandeau sur un autre écran : on se recolle à droite.
    func relayout() {
        if panel.isVisible { place() }
    }

    private func place(animated: Bool = false) {
        guard let screen = screen() ?? NSScreen.screens.first else { return }
        let frame = model.expanded ? Self.expandedFrame(for: screen.visibleFrame) : Self.frame(for: screen.visibleFrame)
        if panel.frame != frame {
            panel.setFrame(frame, display: true, animate: animated && panel.isVisible)
            log.notice("Panneau de droite : cadre demandé \(NSStringFromRect(frame), privacy: .public), obtenu \(NSStringFromRect(self.panel.frame), privacy: .public)")
        }
    }

    private func updateViewed() {
        for tab in model.tabs {
            if case .agent(let agent) = tab { agent.isViewed = isShowing(agent) }
        }
    }
}

// MARK: - SwiftUI

struct SidePanelView: View {
    @ObservedObject var model: SidePanelModel
    let actions: () -> SideActions
    /// Rendu PNG : pas de ScrollView ni de champs AppKit (ImageRenderer ne les dessine pas).
    var rendering = false

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1)
            Group {
                switch model.current {
                case .agent(let agent)?:
                    AgentProgressView(agent: agent,
                                      onSend: { actions().send(agent, $0, $1) },
                                      onStop: { actions().stop(agent) },
                                      onClose: { actions().hide() },
                                      onOpenVSCode: { actions().openVSCode(agent) },
                                      onTerminal: { actions().terminal(agent) },
                                      onRemove: { actions().remove(agent) }, rendering: rendering, wide: model.expanded)
                        .id(agent.id)
                case .draft(let draft)?:
                    ComposerView(model: draft, onLaunch: { actions().launch($0) }, onClose: { actions().closeTab(.draft(draft)) },
                                 rendering: rendering)
                        .id(draft.id)
                case nil:
                    Text("Aucune discussion.").font(Theme.mono(12)).foregroundStyle(Theme.dim)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(NeonPillBackground(radius: 14))
        .padding(8)
    }

    /// Les onglets : une lumière et un titre par discussion ; ✕ ferme l'onglet (l'agent continue).
    private var tabBar: some View {
        HStack(spacing: 4) {
            if rendering {
                HStack(spacing: 4) { ForEach(model.tabs) { tab in tabButton(tab) } }
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(model.tabs) { tab in tabButton(tab) }
                    }
                }
            }
            ZStack {
                // ⌃⌘F : agrandir / remettre à droite.
                Button("") { actions().toggleExpanded() }
                    .keyboardShortcut("f", modifiers: [.control, .command])
                    .opacity(0).frame(width: 0, height: 0)
                IconButton(model.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           help: model.expanded ? "Remettre à droite (⌃⌘F)" : "Agrandir (⌃⌘F)") { actions().toggleExpanded() }
            }
            IconButton("sidebar.right", help: "Masquer le panneau (Échap). Les agents continuent.") { actions().hide() }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private func tabButton(_ tab: SideTab) -> some View {
        let selected = model.current?.id == tab.id
        return HStack(spacing: 5) {
            Button { model.selected = tab.id } label: {
                HStack(spacing: 5) {
                    switch tab {
                    case .agent(let agent): TabLabel(agent: agent)
                    case .draft(let draft):
                        Text("＋").foregroundStyle(Theme.green)
                        Text(draft.repo?.name ?? (draft.folder as NSString).lastPathComponent).foregroundStyle(Theme.text)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            IconButton("xmark", help: "Fermer l'onglet (l'agent continue)", size: 12, hitSize: 24) { actions().closeTab(tab) }
        }
        .font(Theme.mono(11.5))
        .lineLimit(1)
        .padding(.leading, 10).padding(.trailing, 2).padding(.vertical, 2)
        .background(Capsule().fill(selected ? Theme.magenta.opacity(0.25) : Color.clear))
        .overlay(Capsule().stroke(Theme.magenta.opacity(selected ? 0.8 : 0.3)))
    }
}

/// Le titre d'un onglet d'agent (observé : la lumière et le titre changent en direct).
private struct TabLabel: View {
    @ObservedObject var agent: AgentRunner
    var body: some View {
        AgentLightView(light: agent.light, size: 6)
        Text(agent.title).foregroundStyle(Theme.text).frame(maxWidth: 140)
    }
}

/// Une nouvelle discussion, comme dans le chat de l'extension VS Code : en haut où l'agent va
/// travailler, en bas la zone de prompt avec ses réglages (modèle, effort, mode, worktree).
struct ComposerView: View {
    @ObservedObject var model: LauncherModel
    var onLaunch: (LauncherModel) -> Void
    var onClose: () -> Void
    var rendering = false
    @FocusState private var focused: Bool

    private static let effortNames = ["low": "Bas", "medium": "Moyen", "high": "Élevé", "xhigh": "Très élevé", "max": "Max"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("CAPRI://nouvelle-discussion").font(Theme.mono(10.5, .bold)).foregroundStyle(Theme.magenta)
                Text(model.header).font(Theme.mono(13, .bold)).foregroundStyle(Theme.text)
                Text(model.subheader).font(Theme.mono(10)).foregroundStyle(Theme.dim).lineLimit(2).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Text("L'agent travaillera dans ce dossier, avec tes réglages Claude Code et les CLAUDE.md du projet.")
                .font(Theme.mono(10.5)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            if let warning = model.busyWarning {
                Text("⚠ " + warning).font(Theme.mono(10.5)).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if rendering && model.prompt.isEmpty {
                        Text("Que doit faire l'agent ici ?  (⌘↩ pour lancer)")
                            .font(Theme.mono(12)).foregroundStyle(Theme.dim).padding(.top, 1).padding(.leading, 5)
                    }
                    if rendering {
                        Text(model.prompt).font(Theme.mono(12)).foregroundStyle(Theme.text).padding(.leading, 5)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        // Entrée = nouvelle ligne, ⌘↩ = lancer.
                        GrowingField(text: $model.prompt, placeholder: "Que doit faire l'agent ici ?  (⌘↩ pour lancer)",
                                     minHeight: 90, maxHeight: 160, autoFocus: true,
                                     onPasteFiles: { urls in for url in urls where !model.attachments.contains(url) { model.attachments.append(url) } }) { launch() }
                    }
                }
                .frame(minHeight: 90, maxHeight: 160)
                // Fichiers joints : 📎 ou glisser-déposer sur ce cadre (logs, captures…).
                if !rendering { AttachmentBar(files: $model.attachments) }
                // Les réglages, sous la zone de texte, comme dans l'extension.
                HStack(spacing: 6) {
                    selector(model.options.model.isEmpty ? "Par défaut" : (model.models.first { $0.value == model.options.model }?.displayName ?? model.options.model)) {
                        Button("Par défaut") { model.options.model = "" }
                        ForEach(model.models, id: \.value) { info in Button(info.displayName) { model.options.model = info.value } }
                    }
                    if !model.efforts.isEmpty {
                        selector(model.options.effort.isEmpty ? "Effort" : (Self.effortNames[model.options.effort] ?? model.options.effort)) {
                            Button("Par défaut") { model.options.effort = "" }
                            ForEach(model.efforts, id: \.self) { effort in Button(Self.effortNames[effort] ?? effort) { model.options.effort = effort } }
                        }
                    }
                    selector(AgentOptions.modes.first { $0.value == model.options.mode }?.label ?? model.options.mode) {
                        ForEach(AgentOptions.modes, id: \.value) { mode in Button(mode.label) { model.options.mode = mode.value } }
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Button { model.options.newWorktree.toggle() } label: {
                        HStack(spacing: 4) {
                            Text(model.options.newWorktree ? "☑" : "☐").foregroundStyle(model.options.newWorktree ? Theme.green : Theme.dim)
                            Text("Nouveau worktree").foregroundStyle(Theme.text)
                        }
                        .font(Theme.mono(10.5))
                    }
                    .buttonStyle(.plain)
                    .help("Travailler dans un worktree isolé (.claude/worktrees/) au lieu de ce dossier")
                    Spacer()
                    Button { launch() } label: {
                        Text("Lancer ⌘↩").font(Theme.mono(11, .bold)).foregroundStyle(Theme.background)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(Capsule().fill(model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Theme.dim : Theme.magenta))
                    }
                    .buttonStyle(.plain)
                    .help("Lancer (⌘↩ dans la zone de texte)")
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.magenta.opacity(0.4)))
            .acceptsFileDrop($model.attachments)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { focused = true }
    }

    private func launch() {
        guard !model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        onLaunch(model)
    }

    /// Un petit sélecteur (menu) ; au rendu PNG, un simple libellé (les menus macOS ne s'y dessinent pas).
    @ViewBuilder private func selector<Content: View>(_ value: String, @ViewBuilder content: () -> Content) -> some View {
        let label = Text(value + " ▾").font(Theme.mono(10.5)).foregroundStyle(Theme.text)
        Group {
            if rendering { label } else {
                Menu { content() } label: { label }.menuStyle(.borderlessButton).fixedSize()
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().stroke(Theme.magenta.opacity(0.5)))
    }
}
