import AppKit
import SwiftUI

/// La fenêtre d'un panneau collé à un bord de l'écran du bandeau : le panneau des discussions
/// (à DROITE) et le panneau des projets (à GAUCHE) partagent ce code, donc les mêmes dimensions
/// (un quart de la largeur, au moins 360 points, toute la hauteur utile), le même mode « agrandi »
/// et le même comportement : il flotte sur tous les Spaces, ne vole pas le focus en apparaissant,
/// et prend le clavier quand tu cliques dedans.
@MainActor
final class EdgePanel {
    enum Edge { case left, right }

    let edge: Edge
    /// Pour les journaux (« Panneau de droite », « Panneau des projets »).
    let name: String
    let window = ChatPanel()
    var screen: () -> NSScreen? = { NSScreen.main }
    /// Agrandi : presque tout l'écran (voir `expandedFrame`).
    var isExpanded: () -> Bool = { false }
    /// Vrai une fois la vue SwiftUI posée. (Une fenêtre AppKit a TOUJOURS une vue de contenu vide
    /// par défaut : tester `contentView == nil` ne marche pas, voir le bug du 30 novembre.)
    private var isHosted = false

    init(edge: Edge, name: String) {
        self.edge = edge
        self.name = name
    }

    var isVisible: Bool { window.isVisible }
    var frame: CGRect { window.frame }

    /// Pose la vue SwiftUI la première fois seulement.
    func hostIfNeeded<Content: View>(_ make: () -> Content) {
        guard !isHosted else { return }
        let host = NSHostingView(rootView: make())
        // C'est NOUS qui donnons sa taille à la fenêtre (sinon SwiftUI la ré-agrandit à son contenu).
        host.sizingOptions = []
        window.contentView = host
        isHosted = true
    }

    func show(key: Bool) {
        place()
        if key { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
        log.notice("\(self.name, privacy: .public) : cadre \(NSStringFromRect(self.window.frame), privacy: .public) sur \(self.screen()?.localizedName ?? "?", privacy: .public)")
    }

    func hide() {
        if window.isVisible { log.notice("\(self.name, privacy: .public) : masqué") }
        window.orderOut(nil)
    }

    /// Écrans modifiés, réveil, bandeau sur un autre écran : on se recolle au bord.
    func relayout() {
        if window.isVisible { place() }
    }

    func place(animated: Bool = false) {
        guard let screen = screen() ?? NSScreen.screens.first else { return }
        let frame = isExpanded() ? Self.expandedFrame(for: screen.visibleFrame) : Self.frame(for: screen.visibleFrame, edge: edge)
        if window.frame != frame {
            window.setFrame(frame, display: true, animate: animated && window.isVisible)
        }
    }

    // MARK: Géométrie (testée dans le hub-selftest)

    static let expandedMargin: CGFloat = 32
    /// La hauteur du bandeau replié avec son halo (8 + 30 + 8) : le panneau agrandi commence dessous.
    static let capsuleHeight: CGFloat = 46

    /// Un quart de la largeur utile (au moins 360 points), toute la hauteur, collé au bord choisi.
    static func frame(for visible: CGRect, edge: Edge) -> CGRect {
        let width = min(visible.width, max(360, (visible.width / 4).rounded(.down)))
        let x = edge == .right ? visible.maxX - width : visible.minX
        return CGRect(x: x, y: visible.minY, width: width, height: visible.height)
    }

    /// Agrandi : la zone utile moins une marge de chaque côté ; en haut, la marge commence SOUS le bandeau.
    static func expandedFrame(for visible: CGRect) -> CGRect {
        let margin = max(24, min(expandedMargin, visible.width / 10, visible.height / 10))
        return CGRect(x: visible.minX + margin, y: visible.minY + margin,
                      width: visible.width - 2 * margin, height: visible.height - 2 * margin - capsuleHeight).integral
    }
}
