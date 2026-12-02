import AppKit
import AVFoundation
import EventKit
import ApplicationServices

/// Les autorisations macOS dont Capri peut avoir besoin, et leur état.
///
/// Règle : on ne DEMANDE une autorisation que quand une fonction en a besoin (clic sur 🎙,
/// rappel à créer, radar allumé…). La fenêtre de réglages se contente d'afficher l'état, avec un
/// bouton pour demander (si macOS n'a encore rien demandé) ou pour ouvrir Réglages Système
/// (si c'est refusé : macOS ne repose jamais la question lui-même).
enum CapriPermission: String, CaseIterable, Identifiable {
    case accessibility, calendar, microphone

    var id: String { rawValue }

    enum Status: Equatable { case granted, denied, notAsked }

    var title: String {
        switch self {
        case .accessibility: return "Accessibilité"
        case .calendar: return "Calendriers"
        case .microphone: return "Micro"
        }
    }

    /// À quoi elle sert, en une phrase.
    var purpose: String {
        switch self {
        case .accessibility: return "Le radar lit les fenêtres de VS Code (titre, position) pour montrer tes dépôts et branches."
        case .calendar: return "Les rappels de rendez-vous, et les rappels que tu lui demandes de créer."
        case .microphone: return "Lui parler (🎙 ou ⌃⌥V). La reconnaissance se fait sur ton Mac."
        }
    }

    var status: Status {
        switch self {
        case .accessibility:
            // macOS ne dit pas « jamais demandé » pour l'accessibilité : soit c'est coché, soit non.
            return AXIsProcessTrusted() ? .granted : .notAsked
        case .calendar:
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return .granted
            case .notDetermined: return .notAsked
            default: return .denied
            }
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notAsked
            default: return .denied
            }
        }
    }

    /// La page de Réglages Système correspondante.
    var settingsURL: URL? {
        let anchor: String
        switch self {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .calendar: anchor = "Privacy_Calendars"
        case .microphone: anchor = "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    /// Demande à macOS (sa fenêtre ne s'affiche que si la question n'a jamais été posée),
    /// sinon ouvre la bonne page de Réglages Système.
    @MainActor
    func request(calendar: CalendarService) async {
        switch (self, status) {
        case (_, .granted):
            return
        case (.accessibility, _):
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(options), let url = settingsURL { NSWorkspace.shared.open(url) }
        case (.calendar, .notAsked):
            _ = await calendar.ensureAccess()
        case (.microphone, .notAsked):
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            if let url = settingsURL { NSWorkspace.shared.open(url) }
        }
    }
}
