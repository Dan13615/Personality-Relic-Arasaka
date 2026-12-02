import AppKit
import Combine

/// Une fenêtre VS Code avec ce que git sait de ses dossiers.
struct RadarWindow: Equatable, Identifiable {
    let window: VSCodeWindow
    /// Le dépôt du premier dossier de la fenêtre (celui qu'on affiche dans la pastille).
    let primary: GitRepoInfo?
    /// Les groupes (dépôt principal + worktrees + sous-modules) touchés par cette fenêtre.
    let groups: [GitRepoGroup]
    /// Les dossiers de la fenêtre qui sont dans un dépôt (pour les surligner dans le détail).
    let openPaths: Set<String>
    var id: String { window.id }

    /// Le nom affiché si la fenêtre n'a pas de dépôt git (ou pas encore lu).
    var fallbackName: String {
        if let folder = window.folders.first { return (folder as NSString).lastPathComponent }
        return WindowWatcher.parseTitle(window.title).segments.last ?? "VS Code"
    }
}

/// Les fenêtres VS Code d'un écran.
struct RadarScreen: Equatable, Identifiable {
    let id: CGDirectDisplayID
    var windows: [RadarWindow]
}

/// Le « hub » : il rassemble ce que voient les observateurs (fenêtres, verrous IDE, git) et le
/// range par écran, puis par fenêtre VS Code, puis par dépôt et worktree.
///
/// C'est un `ObservableObject` : quand une propriété `@Published` change, SwiftUI redessine
/// automatiquement les vues qui l'utilisent (le bandeau du radar).
@MainActor
final class Hub: ObservableObject {
    @Published private(set) var trusted = AXIsProcessTrusted()
    @Published private(set) var screens: [RadarScreen] = []

    let windowWatcher = WindowWatcher()
    let gitWatcher = GitWatcher()
    private(set) var windows: [VSCodeWindow] = []
    private var git = GitSnapshot()
    private(set) var isRunning = false

    init() {
        windowWatcher.onUpdate = { [weak self] windows, trusted in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.windows = windows
                self.trusted = trusted
                // Les dossiers changent → git relit ; sinon il garde son rythme (FSEvents + 30 s).
                self.gitWatcher.setFolders(Array(Set(windows.flatMap(\.folders))).sorted())
                self.rebuild()
            }
        }
        gitWatcher.onUpdate = { [weak self] snapshot in
            MainActor.assumeIsolated {
                self?.git = snapshot
                self?.rebuild()
            }
        }
    }

    /// Les dépôts principaux vus par le radar (pour le ménage des worktrees).
    var mainRepoPaths: [String] { git.groups.map(\.main.path) }
    /// Tous les dépôts vus (principaux, worktrees, sous-modules), pour l'état des PR et de la CI.
    var allRepos: [GitRepoInfo] { git.groups.flatMap(\.all) }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        gitWatcher.start()
        windowWatcher.start()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        windowWatcher.stop()
        gitWatcher.stop()
        windows = []
        screens = []
    }

    /// À appeler quand les écrans changent : les fenêtres sont rangées à nouveau.
    func screensChanged() {
        rebuild()
        windowWatcher.refresh()
    }

    func raise(_ window: RadarWindow) { windowWatcher.raise(window.window) }

    /// Après un clic sur « Ouvrir les réglages » : on revérifie l'autorisation régulièrement
    /// (le minuteur de 2 s le fait déjà), et tout de suite au retour dans Capri.
    func recheckTrust() { windowWatcher.refresh() }

    /// Pour `--hub-selftest --render` : affiche des données données à la main, sans observateurs.
    func preview(screens: [RadarScreen], trusted: Bool) {
        self.screens = screens
        self.trusted = trusted
    }

    // MARK: Rangement

    private func rebuild() {
        let nsScreens = NSScreen.screens
        // L'écran principal (celui de la barre des menus) est toujours le premier de la liste ;
        // c'est lui qui sert de repère aux coordonnées d'Accessibilité.
        guard let primary = nsScreens.first else { screens = []; return }
        let primaryHeight = primary.frame.height
        var byScreen: [CGDirectDisplayID: [RadarWindow]] = [:]
        for window in windows {
            let frame = WindowWatcher.cocoaFrame(fromAX: window.axFrame, primaryScreenHeight: primaryHeight)
            guard let screen = Self.screen(for: frame, among: nsScreens) else { continue }
            byScreen[screen.displayID, default: []].append(radarWindow(for: window))
        }
        let result = nsScreens.map { screen in
            // Tri de gauche à droite, comme les fenêtres sur l'écran.
            RadarScreen(id: screen.displayID,
                        windows: (byScreen[screen.displayID] ?? []).sorted { $0.window.axFrame.minX < $1.window.axFrame.minX })
        }
        if result != screens { screens = result }
    }

    private func radarWindow(for window: VSCodeWindow) -> RadarWindow {
        var groups: [GitRepoGroup] = []
        var open = Set<String>()
        for folder in window.folders {
            guard let repoPath = git.repoForFolder[folder] else { continue }
            open.insert(repoPath)
            if let group = git.group(containing: repoPath), !groups.contains(where: { $0.id == group.id }) { groups.append(group) }
        }
        let primary = window.folders.first.flatMap { git.repoForFolder[$0] }.flatMap { git.repo(at: $0) }
        return RadarWindow(window: window, primary: primary, groups: groups, openPaths: open)
    }

    /// L'écran d'une fenêtre VS Code.
    func screen(of window: VSCodeWindow) -> NSScreen? {
        guard let primary = NSScreen.screens.first else { return nil }
        return Self.screen(for: WindowWatcher.cocoaFrame(fromAX: window.axFrame, primaryScreenHeight: primary.frame.height),
                           among: NSScreen.screens)
    }

    /// La fenêtre VS Code qui contient un dossier (le cwd d'une session Claude), la plus précise.
    func window(containing path: String) -> VSCodeWindow? {
        windows.compactMap { w in w.matchLength(for: path).map { (w, $0) } }.max { $0.1 < $1.1 }?.0
    }

    /// L'écran qui contient la plus grande partie de la fenêtre.
    static func screen(for frame: CGRect, among screens: [NSScreen]) -> NSScreen? {
        let best = screens.max { area($0.frame.intersection(frame)) < area($1.frame.intersection(frame)) }
        guard let best, area(best.frame.intersection(frame)) > 0 else { return nil }
        return best
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}

extension NSScreen {
    /// L'écran où se trouve la souris (sinon le principal).
    static var withMouse: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? screens.first
    }

    /// Le numéro de l'écran pour macOS (stable tant qu'il reste branché).
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
