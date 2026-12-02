import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Un raccourci pour le texte sélectionné
//
// Tu sélectionnes du texte dans n'importe quelle app, tu presses le raccourci (⌃⌥E par défaut,
// réglable dans Réglages → Capri) : la bulle s'ouvre avec ce texte et trois boutons,
// « Explique », « Traduis », « Corrige ».
//
// Vie privée : Capri ne lit la sélection QU'AU MOMENT où tu presses le raccourci.
// Comment : par l'Accessibilité (l'élément qui a le focus donne son « texte sélectionné »). Si
// l'app ne le permet pas, on fait un ⌘C à ta place, puis on remet ton presse-papiers comme avant.

enum SelectionShortcut: String, CaseIterable, Identifiable {
    case none = ""
    case ctrlOptE = "ctrl-opt-e"
    case ctrlOptX = "ctrl-opt-x"
    case ctrlOptT = "ctrl-opt-t"
    case ctrlOptS = "ctrl-opt-s"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "Aucun"
        case .ctrlOptE: return "⌃⌥E"
        case .ctrlOptX: return "⌃⌥X"
        case .ctrlOptT: return "⌃⌥T"
        case .ctrlOptS: return "⌃⌥S"
        }
    }
    var keyCode: Int? {
        switch self {
        case .none: return nil
        case .ctrlOptE: return kVK_ANSI_E
        case .ctrlOptX: return kVK_ANSI_X
        case .ctrlOptT: return kVK_ANSI_T
        case .ctrlOptS: return kVK_ANSI_S
        }
    }
}

enum SelectionAssist {
    /// Les trois actions proposées, et la consigne envoyée à Capri pour chacune.
    static let actions: [(title: String, instruction: String)] = [
        ("Explique", "Explique-moi ce texte simplement"),
        ("Traduis", "Traduis ce texte (en français s'il est dans une autre langue, sinon en anglais)"),
        ("Corrige", "Corrige l'orthographe et la grammaire de ce texte, et donne-moi seulement la version corrigée"),
    ]

    /// Le message envoyé quand on clique sur une action.
    static func prompt(instruction: String, text: String) -> String {
        "\(instruction) :\n\n\(text)"
    }

    /// Lit le texte sélectionné dans l'app au premier plan (nil s'il n'y en a pas).
    @MainActor
    static func readSelection() async -> String? {
        if let text = selectionByAccessibility(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        return await selectionByCopy()
    }

    private static func selectionByAccessibility() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        var selected: AnyObject?
        guard AXUIElementCopyAttributeValue(unsafeDowncast(element, to: AXUIElement.self), kAXSelectedTextAttribute as CFString, &selected) == .success
        else { return nil }
        return selected as? String
    }

    /// ⌘C envoyé à l'app au premier plan, lecture, puis ton presse-papiers est remis comme avant.
    @MainActor
    private static func selectionByCopy() async -> String? {
        guard AXIsProcessTrusted() else { return nil }   // envoyer une touche demande aussi l'Accessibilité
        let board = NSPasteboard.general
        let saved = board.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        } ?? []
        let before = board.changeCount
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard board.changeCount != before else { return nil }
        let text = board.string(forType: .string)
        board.clearContents()
        if !saved.isEmpty { board.writeObjects(saved) }
        return text
    }
}
