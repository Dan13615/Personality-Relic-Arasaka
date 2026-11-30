import AppKit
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

/// Les fenêtres des agents, accrochées sous le bandeau : le lanceur, la liste « Agents » et la vue
/// d'avancée. Ce sont des ChatPanel : elles ne volent pas le focus en apparaissant, mais peuvent
/// recevoir le clavier quand tu tapes dedans (prompt, réponse à l'agent).
@MainActor
final class AgentPanels {
    /// Où accrocher une bulle sur un écran (`nil` = l'écran de la souris).
    var anchor: (CGDirectDisplayID?) -> (CGPoint, NSScreen)? = { _ in nil }

    private final class Slot {
        let panel = ChatPanel()
        let layout = BubbleLayout()
        var screenID: CGDirectDisplayID?
        var size = CGSize.zero
    }
    private let launcher = Slot()
    private let list = Slot()
    private let progress = Slot()
    /// L'agent affiché dans la vue d'avancée.
    private(set) weak var shownAgent: AgentRunner?

    init() {
        launcher.panel.onCancel = { [weak self] in self?.closeLauncher() }
        list.panel.onCancel = { [weak self] in self?.closeList() }
        progress.panel.onCancel = { [weak self] in self?.closeProgress() }
    }

    var isLauncherOpen: Bool { launcher.panel.isVisible }
    var isListOpen: Bool { list.panel.isVisible }
    var isProgressOpen: Bool { progress.panel.isVisible }

    // MARK: Ouvrir / fermer

    func showLauncher(_ model: LauncherModel, on screenID: CGDirectDisplayID?) {
        closeList()
        present(launcher, content: LauncherView(model: model), screenID: screenID, key: true)
    }

    func closeLauncher() { launcher.panel.orderOut(nil) }

    func showList<V: View>(_ view: V, on screenID: CGDirectDisplayID?) {
        present(list, content: view, screenID: screenID, key: false)
    }

    func closeList() { list.panel.orderOut(nil) }

    func showProgress<V: View>(_ view: V, for agent: AgentRunner, on screenID: CGDirectDisplayID?) {
        shownAgent?.isViewed = false
        shownAgent = agent
        agent.isViewed = true
        closeList()
        present(progress, content: view, screenID: screenID, key: true, fixed: AgentProgressView.size)
    }

    func closeProgress() {
        progress.panel.orderOut(nil)
        shownAgent?.isViewed = false
        shownAgent = nil
    }

    func closeAll() {
        closeLauncher()
        closeList()
        closeProgress()
    }

    /// Le bandeau a bougé : les bulles ouvertes suivent.
    func relayout() {
        for slot in [launcher, list, progress] where slot.panel.isVisible { place(slot) }
    }

    /// Les cadres ouverts sur un écran (les alertes se décalent pour ne pas les couvrir).
    func frames(on screenID: CGDirectDisplayID) -> [CGRect] {
        [launcher, list, progress].filter { $0.panel.isVisible && $0.screenID == screenID }.map { $0.panel.frame }
    }

    // MARK: Placement

    private func present<V: View>(_ slot: Slot, content: V, screenID: CGDirectDisplayID?, key: Bool, fixed: CGSize? = nil) {
        // On mesure le contenu, puis la bulle l'entoure (marges + pointe vers le haut).
        let host = NSHostingView(rootView: AnchoredBubble(layout: slot.layout, content: content))
        slot.panel.contentView = host
        if let fixed {
            slot.size = fixed
        } else {
            let measure = NSHostingView(rootView: content)
            slot.size = measure.fittingSize
        }
        slot.screenID = screenID
        place(slot)
        if key {
            // La fenêtre devient « clé » : le clavier y va (prompt, réponse). Elle ne s'active pas pour autant.
            slot.panel.makeKeyAndOrderFront(nil)
        } else {
            slot.panel.orderFrontRegardless()
        }
    }

    private func place(_ slot: Slot) {
        guard let (point, screen) = anchor(slot.screenID) else { return }
        slot.screenID = screen.displayID
        let (frame, tail) = BubblePlacement.frame(content: slot.size, below: point, on: screen)
        if slot.layout.tail != tail { slot.layout.tail = tail }
        slot.panel.setFrame(frame, display: true)
    }
}
