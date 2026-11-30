import AppKit
import SwiftUI

/// Le presse-papiers. Les tests utilisent un presse-papiers privé (nommé) pour ne jamais
/// écraser ce que tu as copié toi-même.
@MainActor
enum Clipboard {
    static var pasteboard: NSPasteboard = .general

    static func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// Un petit bouton qui copie un texte (le Markdown brut, sans balise d'humeur) et affiche « ✓ Copié ».
struct CopyButton: View {
    let text: String
    var label = "⧉ Copier"
    @State private var copied = false
    var body: some View {
        if label == "⧉" {
            // Icône seule (message, bloc de code) : le bouton commun.
            IconButton(copied ? "checkmark" : "doc.on.doc", help: copied ? "Copié" : "Copier (Markdown)",
                       tint: copied ? Theme.green : Theme.dim, size: 14) { copy() }
        } else {
            Button { copy() } label: {
                Label(copied ? "Copié" : label.replacingOccurrences(of: "⧉ ", with: ""), systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(Theme.mono(11.5, .semibold)).foregroundStyle(copied ? Theme.green : Theme.dim)
                    .padding(.horizontal, 8).frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).stroke(Theme.dim.opacity(0.4)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copier (Markdown)")
        }
    }

    private func copy() {
        Clipboard.copy(MarkdownText.clean(text))
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// Un message de Claude : le Markdown, et une icône de copie qui apparaît au survol.
struct ClaudeMessageView: View {
    let text: String
    @State private var hovering = false
    var body: some View {
        MarkdownText(text: text)
            .overlay(alignment: .topTrailing) {
                if hovering { CopyButton(text: text, label: "⧉").padding(2).background(Theme.background.opacity(0.85)) }
            }
            .onHover { hovering = $0 }
    }
}
