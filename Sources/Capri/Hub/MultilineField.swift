import AppKit
import SwiftUI

/// Le champ de texte multi-ligne des panneaux de Capri, comme le chat de l'extension VS Code :
/// Entrée (et Maj+Entrée) passe à la ligne, ⌘↩ envoie. Un seul champ partout (réponse à l'agent,
/// nouvelle discussion, « Autre… », remarques des cartes), donc un seul comportement.
///
/// C'est une vraie NSTextView (AppKit) emballée pour SwiftUI : le TextField de SwiftUI envoie
/// sur Entrée (onSubmit), et un bouton ⌘↩ global se battrait avec ceux des cartes. Ici, c'est le
/// champ qui a le clavier qui décide, et lui seul.
struct MultilineField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat = 12
    var minHeight: CGFloat = 20
    var maxHeight: CGFloat = 140
    /// Prendre le clavier dès l'apparition (zone de prompt d'une nouvelle discussion).
    var autoFocus = false
    /// ⌘V d'une image (capture d'écran) ou de fichiers copiés dans le Finder : ils deviennent des
    /// fichiers joints. nil = ⌘V normal (texte seulement).
    var onPasteFiles: (([URL]) -> Void)? = nil
    /// ⌘↩
    var onCommit: () -> Void
    /// Hauteur du contenu (le champ grandit avec le texte, jusqu'à `maxHeight`).
    @Binding var height: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let textView = CapriTextView()
        textView.delegate = context.coordinator
        textView.onCommit = { context.coordinator.parent.onCommit() }
        textView.onPasteFiles = { urls in context.coordinator.parent.onPasteFiles?(urls) }
        textView.acceptsPastedFiles = { context.coordinator.parent.onPasteFiles != nil }
        textView.placeholder = placeholder
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.textColor = NSColor(white: 0.92, alpha: 1)
        textView.insertionPointColor = NSColor(red: 0.95, green: 0.12, blue: 0.52, alpha: 1)
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        scroll.documentView = textView
        DispatchQueue.main.async {
            context.coordinator.measure(textView)
            if autoFocus { textView.window?.makeFirstResponder(textView) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? CapriTextView else { return }
        if textView.string != text {
            textView.string = text
            context.coordinator.measure(textView)
        }
        textView.placeholder = placeholder
        textView.needsDisplay = true
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MultilineField
        init(_ parent: MultilineField) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            measure(textView)
        }

        func measure(_ textView: NSTextView) {
            guard let container = textView.textContainer, let layout = textView.layoutManager else { return }
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height + textView.textContainerInset.height * 2
            let height = min(max(used, parent.minHeight), parent.maxHeight)
            if abs(parent.height - height) > 0.5 {
                DispatchQueue.main.async { self.parent.height = height }
            }
        }
    }
}

/// La NSTextView du champ : ⌘↩ = envoyer ; Entrée garde son rôle normal (nouvelle ligne).
final class CapriTextView: NSTextView {
    var onCommit: () -> Void = {}
    var placeholder = ""
    var onPasteFiles: ([URL]) -> Void = { _ in }
    var acceptsPastedFiles: () -> Bool = { false }

    /// ⌘V : une image dans le presse-papiers (⌘⇧⌃4, copie depuis Aperçu…) est enregistrée en PNG
    /// et jointe au prompt ; des fichiers copiés dans le Finder sont joints tels quels.
    /// Du texte se colle normalement.
    override func paste(_ sender: Any?) {
        if acceptsPastedFiles(), let urls = PastedFiles.from(NSPasteboard.general), !urls.isEmpty {
            onPasteFiles(urls)
            return
        }
        super.paste(sender)
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76   // Entrée, ou Entrée du pavé numérique
        if isReturn && event.modifierFlags.contains(.command) {
            onCommit()
            return
        }
        super.keyDown(with: event)
    }

    // ⌘↩ peut aussi arriver comme « équivalent clavier » (avant keyDown) : même traitement.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.contains(.command) {
            onCommit()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? .monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor(white: 0.55, alpha: 1),
        ]
        (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height), withAttributes: attributes)
    }
}

/// Le champ, avec sa hauteur qui suit le texte.
struct GrowingField: View {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat = 12
    var minHeight: CGFloat = 20
    var maxHeight: CGFloat = 140
    var autoFocus = false
    var onPasteFiles: (([URL]) -> Void)? = nil
    var onCommit: () -> Void
    @State private var height: CGFloat = 20

    var body: some View {
        MultilineField(text: $text, placeholder: placeholder, fontSize: fontSize, minHeight: minHeight, maxHeight: maxHeight,
                       autoFocus: autoFocus, onPasteFiles: onPasteFiles, onCommit: onCommit, height: $height)
            .frame(height: max(height, minHeight))
    }
}
