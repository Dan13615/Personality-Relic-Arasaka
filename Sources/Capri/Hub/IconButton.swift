import SwiftUI

/// LE bouton à icône de Capri (bandeau, arbre, panneau de droite, alertes) : une icône SF Symbol
/// d'environ 15 points, une zone de clic d'au moins 28 × 28 points, un fond arrondi au survol
/// pour qu'on voie que c'est un bouton, et une info-bulle. Un seul style, des tailles cohérentes.
struct IconButton: View {
    let symbol: String
    let help: String
    var tint: Color = Theme.dim
    var size: CGFloat = 15
    var hitSize: CGFloat = 28
    let action: () -> Void
    @State private var hovering = false

    init(_ symbol: String, help: String, tint: Color = Theme.dim, size: CGFloat = 15, hitSize: CGFloat = 28,
         action: @escaping () -> Void) {
        self.symbol = symbol
        self.help = help
        self.tint = tint
        self.size = size
        self.hitSize = hitSize
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(hovering ? Theme.text : tint)
                .frame(width: hitSize, height: hitSize)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Theme.magenta.opacity(hovering ? 0.22 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
    }
}
