import AppKit
import SwiftUI

/// Une alerte qui descend du bandeau du radar : rappel d'agenda, réponse de Capri, session Claude…
struct RadarAlert: Identifiable {
    struct Action {
        let title: String
        var isPrimary = false
        /// Ce que fait le bouton. L'alerte se ferme toujours ensuite.
        let run: @MainActor () -> Void
    }

    let id = UUID()
    /// Une clé pour éviter les doublons (la même alerte d'agenda deux fois…) ; `nil` = pas de contrôle.
    var key: String?
    /// L'étiquette « CAPRI://… » en haut : rappel, réponse, claude…
    var label: String
    var title: String
    var text: String
    var time: String = ""
    var actions: [Action]
    /// Fermeture automatique (en secondes), `nil` = reste jusqu'à un clic.
    var autoClose: TimeInterval? = 600
    /// Appelé quand l'alerte se ferme toute seule (sans clic).
    var onExpire: @MainActor () -> Void = {}
}

/// Ce que la vue SwiftUI affiche pour un écran.
@MainActor
final class RadarAlertStack: ObservableObject {
    @Published var visible: [RadarAlert] = []
    /// La position de la pointe le long du bord haut de la pile (en points depuis la gauche).
    @Published var tailPosition: CGFloat = RadarAlertController.width / 2
}

/// Les alertes, empilées sous le bandeau de chaque écran : la plus récente en haut, 3 au plus
/// à la fois ; les suivantes attendent leur tour (elles apparaissent quand une place se libère).
@MainActor
final class RadarAlertController {
    static let maxVisible = 3
    static let width: CGFloat = 320

    /// Où accrocher la pile sur un écran : le bas du bandeau (fourni par RadarStripController).
    var anchor: (CGDirectDisplayID) -> CGPoint? = { _ in nil }
    /// Un rectangle à éviter sur cet écran (la bulle de discussion, si elle y est ouverte).
    var avoid: (CGDirectDisplayID) -> CGRect? = { _ in nil }
    /// Toutes les alertes sur cet écran (celui du bandeau unique), quel que soit l'écran demandé.
    var screenOverride: () -> NSScreen? = { nil }

    private struct ScreenStack {
        let panel: ChatPanel
        let stack: RadarAlertStack
        var waiting: [RadarAlert] = []
    }
    private var screens: [CGDirectDisplayID: ScreenStack] = [:]
    private var timers: [UUID: DispatchWorkItem] = [:]

    /// Toutes les alertes affichées ou en attente (pour les tests et les doublons).
    var all: [RadarAlert] { screens.values.flatMap { $0.stack.visible + $0.waiting } }

    func contains(key: String) -> Bool { all.contains { $0.key == key } }

    /// Montre une alerte sur un écran. Une alerte avec une clé déjà présente est ignorée.
    func push(_ alert: RadarAlert, on requested: NSScreen) {
        if let key = alert.key, contains(key: key) { return }
        let screen = screenOverride() ?? requested
        let id = screen.displayID
        // La pile de cet écran : on la crée la première fois (pas de `!` : on garde la valeur dans `entry`).
        var entry: ScreenStack
        if let existing = screens[id] {
            entry = existing
        } else {
            let panel = ChatPanel()
            panel.onCancel = {}
            entry = ScreenStack(panel: panel, stack: RadarAlertStack())
            let view = RadarAlertsView(stack: entry.stack) { [weak self] alert, action in
                action?.run()
                self?.dismiss(alert.id)
            }
            panel.contentView = AlertHostingView(rootView: view)
        }
        // `stack` est une classe (partagée) ; `waiting` est dans la structure : on la réenregistre après.
        if entry.stack.visible.count < Self.maxVisible {
            entry.stack.visible.insert(alert, at: 0)
            startTimer(alert)
        } else {
            entry.waiting.append(alert)
        }
        screens[id] = entry
        layout(id)
    }

    func dismiss(_ alertID: UUID) {
        timers.removeValue(forKey: alertID)?.cancel()
        for (id, var entry) in screens {
            if entry.stack.visible.contains(where: { $0.id == alertID }) {
                entry.stack.visible.removeAll { $0.id == alertID }
                // Une place se libère : la plus ancienne en attente monte.
                if !entry.waiting.isEmpty {
                    let next = entry.waiting.removeFirst()
                    entry.stack.visible.append(next)
                    startTimer(next)
                }
                screens[id] = entry
                layout(id)
                return
            }
            if entry.waiting.contains(where: { $0.id == alertID }) {
                entry.waiting.removeAll { $0.id == alertID }
                screens[id] = entry
                return
            }
        }
    }

    func dismiss(key: String) {
        for alert in all where alert.key == key { dismiss(alert.id) }
    }

    /// Replace les piles (le bandeau a changé de taille, la bulle s'est ouverte, les écrans ont changé).
    func relayout() {
        var ids = Set(NSScreen.screens.map(\.displayID))
        // Le bandeau a changé d'écran : ses alertes le suivent.
        if let target = screenOverride()?.displayID { ids = [target] }
        for (id, entry) in screens where !ids.contains(id) {
            // Écran débranché : ses alertes vont sur l'écran principal.
            entry.panel.orderOut(nil)
            screens[id] = nil
            if let main = screenOverride() ?? NSScreen.screens.first {
                for alert in entry.stack.visible + entry.waiting { timers.removeValue(forKey: alert.id)?.cancel(); push(alert, on: main) }
            }
        }
        for id in screens.keys { layout(id) }
    }

    private func startTimer(_ alert: RadarAlert) {
        guard let delay = alert.autoClose else { return }
        let work = DispatchWorkItem { [weak self] in
            alert.onExpire()
            self?.dismiss(alert.id)
        }
        timers[alert.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Taille et place de la pile : sous le bandeau, centrée, la pointe de la première alerte
    /// sur le bas du bandeau. Si la bulle de discussion est là, la pile se met à sa droite.
    private func layout(_ id: CGDirectDisplayID) {
        guard let entry = screens[id], let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
        guard !entry.stack.visible.isEmpty else { entry.panel.orderOut(nil); return }
        // Le changement de taille se fait au tour de boucle suivant, quand SwiftUI a mis à jour la vue.
        DispatchQueue.main.async { [weak self] in
            guard let self, let entry = self.screens[id], let host = entry.panel.contentView else { return }
            let size = host.fittingSize
            let area = screen.visibleFrame
            var point = self.anchor(id) ?? CGPoint(x: screen.frame.midX, y: area.maxY)
            // La pointe (sous la marge de 8 points du halo) touche le point d'accroche.
            var frame = CGRect(x: point.x - size.width / 2, y: point.y + 8 - size.height, width: size.width, height: size.height)
            if let avoid = self.avoid(id), avoid.intersects(frame) {
                // À droite de ce qu'il faut éviter s'il y a la place, sinon à gauche.
                if avoid.maxX + 4 + size.width <= area.maxX {
                    frame.origin.x = avoid.maxX + 4
                } else {
                    frame.origin.x = avoid.minX - 4 - size.width
                }
                point.x = frame.midX
            }
            frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
            frame.origin.y = max(frame.minY, area.minY)
            let tail = point.x - frame.minX
            if abs(entry.stack.tailPosition - tail) > 0.5 { entry.stack.tailPosition = tail }
            entry.panel.setFrame(frame.integral, display: true)
            if !entry.panel.isVisible { entry.panel.orderFrontRegardless() }
        }
    }
}

/// Accepte le premier clic : les boutons marchent même si Capri n'est pas l'app active.
final class AlertHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - SwiftUI

struct RadarAlertsView: View {
    @ObservedObject var stack: RadarAlertStack
    var onAction: (RadarAlert, RadarAlert.Action?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(stack.visible.enumerated()), id: \.element.id) { index, alert in
                card(alert, first: index == 0)
            }
        }
        .padding(8)                     // place pour le halo néon
        .fixedSize()
    }

    private func card(_ alert: RadarAlert, first: Bool) -> some View {
        // La première carte « pend » du bandeau : pointe vers le haut. Les autres sont de simples cartes.
        let tail = BubbleTail(edge: .top, position: max(0, stack.tailPosition - 8))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(Theme.magenta).frame(width: 6, height: 6).shadow(color: Theme.magenta, radius: 3)
                Text("CAPRI://\(alert.label)").font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta)
                Spacer()
                Text(alert.time).font(Theme.mono(10)).foregroundStyle(Theme.dim)
                IconButton("xmark", help: "Fermer") { onAction(alert, nil) }
            }
            Text(alert.title).font(Theme.mono(12.5, .bold)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if !alert.text.isEmpty {
                Text(alert.text).font(Theme.mono(12)).foregroundStyle(Theme.text.opacity(0.85))
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ButtonRow(buttons: alert.actions.map { action in
                ChatButton(title: action.title, isPrimary: action.isPrimary) { onAction(alert, action) }
            })
        }
        .padding(14)
        .frame(width: RadarAlertController.width, alignment: .leading)
        .padding(first ? tail.insets : EdgeInsets())
        .background {
            if first { NeonBubbleBackground(tail: tail) } else { NeonPillBackground(radius: 12) }
        }
    }
}
