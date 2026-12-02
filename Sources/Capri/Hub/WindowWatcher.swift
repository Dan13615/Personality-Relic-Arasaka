import AppKit
import ApplicationServices   // l'API d'Accessibilité (AXUIElement…)

/// Une fenêtre VS Code, telle que le radar la voit.
struct VSCodeWindow: Equatable, Identifiable {
    /// Identifiant stable tant que la fenêtre existe (pid de VS Code + empreinte de l'élément AX).
    let id: String
    let pid: pid_t
    let title: String
    /// Le cadre en coordonnées d'Accessibilité : origine en haut à gauche de l'écran principal,
    /// y vers le BAS. (Converti en coordonnées Cocoa par `Hub`, sur le fil principal.)
    let axFrame: CGRect
    /// Les dossiers ouverts dans cette fenêtre (un seul, ou plusieurs pour un espace de travail).
    let folders: [String]
    /// La fenêtre active de VS Code (celle qui a le clavier quand VS Code est au premier plan).
    var isFocused = false

    /// Ce dossier (le cwd d'une session Claude) est-il dans cette fenêtre ? Renvoie la longueur
    /// du dossier qui le contient (le plus précis gagne), ou `nil`.
    func matchLength(for path: String) -> Int? {
        folders.filter { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }.map(\.count).max()
    }
}

/// Lit les fenêtres de VS Code grâce à l'API d'Accessibilité de macOS.
///
/// L'Accessibilité, c'est ce qu'utilisent les lecteurs d'écran (VoiceOver) et les outils comme
/// Rectangle ou Raycast : elle permet de lire le titre et la position des fenêtres des AUTRES
/// apps, et de les mettre au premier plan. Comme c'est puissant, macOS exige que tu autorises
/// Capri une fois, dans Réglages Système → Confidentialité et sécurité → Accessibilité.
///
/// Les appels d'Accessibilité sont des messages envoyés à VS Code, qui doit répondre : on les
/// fait sur une file en arrière-plan, pour que Capri reste fluide même si VS Code rame.
final class WindowWatcher {
    static let bundleIDs = ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]

    /// Appelé sur le fil principal : les fenêtres, et si Capri a l'autorisation d'Accessibilité.
    var onUpdate: ([VSCodeWindow], Bool) -> Void = { _, _ in }

    private let queue = DispatchQueue(label: "com.dan13615.capri.windows", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    /// Les éléments AX des fenêtres vues au dernier tour, pour pouvoir les mettre au premier plan.
    private var elements: [String: AXUIElement] = [:]
    private var activationObserver: NSObjectProtocol?
    /// La fenêtre « Capri souhaite contrôler cet ordinateur » a déjà été montrée une fois
    /// (gardé entre deux lancements : on ne la remontre plus jamais toute seule).
    private static let promptedKey = "accessibilityPromptedOnce"
    private var last: ([VSCodeWindow], Bool)?

    /// Relit les fenêtres toutes les 2 s. La toute première fois que le radar démarre (une seule
    /// fois dans la vie de l'app, pas à chaque lancement), macOS affiche sa fenêtre « Capri souhaite
    /// contrôler cet ordinateur… ». Ensuite, c'est le bandeau (« Ouvrir ») ou les Réglages de Capri
    /// qui proposent d'autoriser : avant, la question revenait à chaque lancement tant que ce
    /// n'était pas coché.
    func start() {
        if !AXIsProcessTrusted(), !UserDefaults.standard.bool(forKey: Self.promptedKey) {
            UserDefaults.standard.set(true, forKey: Self.promptedKey)
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 2)
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
        }
        // Quand tu passes d'une app à l'autre, on relit tout de suite (sans attendre les 2 s).
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] _ in
            self?.refresh()
        }
    }

    func stop() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            elements = [:]
            last = nil
        }
    }

    func refresh() { queue.async { [weak self] in self?.poll() } }

    /// Met une fenêtre au premier plan : l'action AX « Raise », puis on active VS Code.
    func raise(_ window: VSCodeWindow) {
        queue.async { [self] in
            if let element = elements[window.id] {
                AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            }
            DispatchQueue.main.async {
                NSRunningApplication(processIdentifier: window.pid)?.activate()
            }
        }
    }

    // MARK: Lecture (sur `queue`)

    /// Les dernières fenêtres lues par l'Accessibilité, par VS Code (pid) : voir `withOffscreen`.
    private var remembered: [pid_t: [VSCodeWindow]] = [:]

    private func poll() {
        // Sans prompt : on vérifie juste. La fenêtre de macOS n'est demandée qu'une fois, dans start().
        let trusted = AXIsProcessTrusted()
        let found = trusted ? Self.readWindows() : []
        for (pid, list) in Dictionary(grouping: found.map(\.window), by: \.pid) { remembered[pid] = list }
        let running = NSWorkspace.shared.runningApplications.filter { Self.bundleIDs.contains($0.bundleIdentifier ?? "") }.map(\.processIdentifier)
        let windows = trusted
            ? Self.withOffscreen(found: found.map(\.window), running: running, offscreen: Self.offscreenBounds(of: running),
                                 remembered: remembered, locks: IDELock.readAll())
            : []
        remembered = remembered.filter { running.contains($0.key) }
        // Les éléments AX ne servent qu'à « mettre devant » ; ceux des fenêtres d'un autre Space restent les derniers connus.
        for entry in found { elements[entry.window.id] = entry.element }
        elements = elements.filter { id, _ in windows.contains { $0.id == id } }
        if let last, last.0 == windows, last.1 == trusted { return }
        last = (windows, trusted)
        DispatchQueue.main.async { [weak self] in self?.onUpdate(windows, trusted) }
    }

    /// Lit maintenant les fenêtres de VS Code (il faut l'autorisation d'Accessibilité).
    // MARK: Fenêtres sur un autre Space
    //
    // L'Accessibilité ne renvoie que les fenêtres VS Code du Space (bureau) où tu es. Quand VS Code
    // est sur un autre Space ou en plein écran et que tu travailles ailleurs, elle répond « 0 fenêtre »,
    // sans erreur : le radar perdait alors tous tes projets et ne montrait plus que les sessions.
    // Correction : si VS Code a encore des fenêtres (vues par le serveur de fenêtres, sans leur
    // titre), on garde les dernières lues ; si Capri vient de démarrer et n'en a jamais lu, on les
    // reconstruit depuis les verrous IDE de Claude Code (~/.claude/ide/*.lock : les dossiers ouverts).

    /// Les cadres des fenêtres « normales » de chaque VS Code, sur TOUS les Spaces (pas besoin
    /// de l'autorisation d'enregistrement d'écran : on ne lit ni titre ni contenu).
    static func offscreenBounds(of pids: [pid_t]) -> [pid_t: [CGRect]] {
        let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [pid_t: [CGRect]] = [:]
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(pid),
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.width >= 300, bounds.height >= 200 else { continue }
            result[pid, default: []].append(bounds)
        }
        return result
    }

    /// Les fenêtres à afficher : celles lues par l'Accessibilité, plus, pour chaque VS Code dont
    /// elle ne voit rien alors qu'il a des fenêtres ailleurs, les dernières connues (ou celles des verrous).
    static func withOffscreen(found: [VSCodeWindow], running: [pid_t], offscreen: [pid_t: [CGRect]],
                              remembered: [pid_t: [VSCodeWindow]], locks: [IDELock]) -> [VSCodeWindow] {
        var result = found
        for pid in running where !found.contains(where: { $0.pid == pid }) {
            guard let bounds = offscreen[pid], let frame = bounds.first else { continue }   // vraiment aucune fenêtre
            if let known = remembered[pid], !known.isEmpty {
                result += known.map { var window = $0; window.isFocused = false; return window }
                continue
            }
            // Jamais lues (Capri démarrée pendant que VS Code était ailleurs) : une par verrou IDE.
            let mine = locks.filter { $0.pid == pid }
            let candidates = mine.isEmpty && running.count == 1 ? locks.filter { $0.ideName.localizedCaseInsensitiveContains("code") } : mine
            for (index, lock) in candidates.enumerated() where !lock.workspaceFolders.isEmpty {
                let name = lock.workspaceFolders.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                result.append(VSCodeWindow(id: "lock:\(pid):\(lock.port)", pid: pid, title: name,
                                           axFrame: index < bounds.count ? bounds[index] : frame, folders: lock.workspaceFolders))
            }
        }
        return result
    }

    /// Diagnostic (commande debug-hub) : ce que l'Accessibilité renvoie pour chaque fenêtre VS Code.
    static func probe() -> [String] {
        var lines: [String] = []
        for app in NSWorkspace.shared.runningApplications where bundleIDs.contains(app.bundleIdentifier ?? "") {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, 0.5)
            var raw: AnyObject?
            let error = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &raw)
            let list = raw as? [AXUIElement] ?? []
            lines.append("app \(app.processIdentifier) windows err=\(error.rawValue) count=\(list.count)")
            for window in list {
                lines.append("  title=\(copy(window, kAXTitleAttribute) as? String ?? "?") subrole=\(copy(window, kAXSubroleAttribute) as? String ?? "?") min=\(copy(window, kAXMinimizedAttribute) as? Bool ?? false) frame=\(frame(of: window).map { NSStringFromRect($0) } ?? "nil")")
            }
        }
        return lines
    }

    static func readWindows() -> [(window: VSCodeWindow, element: AXUIElement)] {
        let locks = IDELock.readAll()
        var raw: [(id: String, pid: pid_t, title: String, frame: CGRect, element: AXUIElement, focused: Bool)] = []
        let apps = NSWorkspace.shared.runningApplications.filter { bundleIDs.contains($0.bundleIdentifier ?? "") }
        for app in apps {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            // Si VS Code ne répond pas en 0,5 s, on passe : on réessaiera au prochain tour.
            AXUIElementSetMessagingTimeout(appElement, 0.5)
            let focused = copy(appElement, kAXFocusedWindowAttribute)
            for window in copy(appElement, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                // On ignore les fenêtres réduites dans le Dock et les petites fenêtres annexes.
                if copy(window, kAXMinimizedAttribute) as? Bool == true { continue }
                if let subrole = copy(window, kAXSubroleAttribute) as? String, subrole != kAXStandardWindowSubrole as String { continue }
                guard let frame = frame(of: window) else { continue }
                let title = copy(window, kAXTitleAttribute) as? String ?? ""
                let id = "\(app.processIdentifier):\(CFHash(window))"
                let isFocused = focused.map { CFEqual($0, window) } ?? false
                raw.append((id, app.processIdentifier, title, frame, window, isFocused))
            }
        }
        let folders = resolveFolders(titles: raw.map(\.title), locks: locks)
        return raw.enumerated().map { index, entry in
            (VSCodeWindow(id: entry.id, pid: entry.pid, title: entry.title, axFrame: entry.frame, folders: folders[index],
                          isFocused: entry.focused), entry.element)
        }
    }

    private static func copy(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    /// Position et taille arrivent emballées dans des `AXValue` : on les déballe en CGPoint/CGSize.
    private static func frame(of window: AXUIElement) -> CGRect? {
        guard let positionObject = copy(window, kAXPositionAttribute), let sizeObject = copy(window, kAXSizeAttribute),
              CFGetTypeID(positionObject) == AXValueGetTypeID(), CFGetTypeID(sizeObject) == AXValueGetTypeID() else { return nil }
        // Le type a été vérifié juste au-dessus (CFGetTypeID) : la conversion `as!` ne peut pas échouer,
        // mais on l'écrit sans `!` pour qu'une erreur future ne fasse jamais planter Capri.
        // (Les types Core Foundation se convertissent avec `unsafeDowncast`, `as?` n'est pas permis.)
        let positionValue = unsafeDowncast(positionObject, to: AXValue.self)
        let sizeValue = unsafeDowncast(sizeObject, to: AXValue.self)
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &point), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    // MARK: Titre → dossiers

    /// Ce qu'on tire du titre. Avec le réglage VS Code
    /// `"window.title": "${dirty}${activeEditorShort}${separator}${rootName}${separator}${rootPath}"`,
    /// un titre ressemble à « main.swift - Capri - ~/Project/Capri ».
    struct ParsedTitle: Equatable {
        var path: String?
        var segments: [String]
    }

    static func parseTitle(_ title: String) -> ParsedTitle {
        // `${separator}` vaut « - » (parfois « — ») entouré d'espaces.
        let separators = [" - ", " — "]
        var segments = [title]
        for separator in separators {
            segments = segments.flatMap { $0.components(separatedBy: separator) }
        }
        segments = segments.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Le chemin est le DERNIER élément du titre : on cherche le premier séparateur suivi de
        // « / » ou « ~/ », et on garde tout ce qui suit (même si le chemin contient « - »).
        var path: String?
        for separator in separators {
            for start in ["/", "~/"] {
                if let range = title.range(of: separator + start) {
                    let candidate = String(title[title.index(range.lowerBound, offsetBy: separator.count)...])
                    if candidate.count > (path?.count ?? -1) { path = candidate }
                }
            }
        }
        if path == nil, let first = segments.first, first.hasPrefix("/") || first.hasPrefix("~/") { path = first }
        if let p = path {
            path = (p.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        }
        return ParsedTitle(path: path, segments: segments)
    }

    /// Les dossiers d'un fichier d'espace de travail (.code-workspace, du JSON avec commentaires).
    /// On cherche juste les « "path": "…" », relatifs au dossier du fichier.
    static func workspaceFolders(file: String) -> [String] {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8),
              let regex = try? NSRegularExpression(pattern: #""path"\s*:\s*"([^"]+)""#) else { return [] }
        let base = (file as NSString).deletingLastPathComponent
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            let raw = (String(text[range]) as NSString).expandingTildeInPath
            let full = raw.hasPrefix("/") ? raw : (base as NSString).appendingPathComponent(raw)
            return (full as NSString).standardizingPath
        }
    }

    /// Retrouve les dossiers de chaque fenêtre, dans l'ordre des titres donnés.
    ///
    /// 1. Le chemin complet dans le titre (grâce au réglage `window.title`) ;
    /// 2. sinon, un nom de dossier du titre qui correspond à un dossier d'un verrou IDE ;
    /// 3. sinon (espace de travail sans nom, plusieurs dossiers), s'il ne reste qu'une fenêtre et
    ///    qu'un verrou non attribués, ils vont ensemble.
    static func resolveFolders(titles: [String], locks: [IDELock]) -> [[String]] {
        var result = Array(repeating: [String](), count: titles.count)
        var claimed = Set<Int>()   // ports des verrous déjà attribués
        var unresolved: [Int] = []
        for (index, title) in titles.enumerated() {
            let parsed = parseTitle(title)
            if let path = parsed.path {
                let folders = path.hasSuffix(".code-workspace") ? workspaceFolders(file: path) : [path]
                if !folders.isEmpty {
                    result[index] = folders
                    if let lock = locks.first(where: { !Set($0.workspaceFolders).isDisjoint(with: folders) }) { claimed.insert(lock.port) }
                    continue
                }
            }
            let names = Set(parsed.segments.map { $0.replacingOccurrences(of: " (Workspace)", with: "").replacingOccurrences(of: " (Espace de travail)", with: "") })
            if let lock = locks.first(where: { lock in !claimed.contains(lock.port) && lock.workspaceFolders.contains { names.contains(($0 as NSString).lastPathComponent) } }) {
                if lock.workspaceFolders.count == 1 {
                    result[index] = lock.workspaceFolders
                } else {
                    // Plusieurs dossiers : on met en premier celui dont le nom est dans le titre.
                    let named = lock.workspaceFolders.filter { names.contains(($0 as NSString).lastPathComponent) }
                    result[index] = named + lock.workspaceFolders.filter { !named.contains($0) }
                }
                claimed.insert(lock.port)
                continue
            }
            unresolved.append(index)
        }
        let free = locks.filter { !claimed.contains($0.port) && !$0.workspaceFolders.isEmpty }
        if unresolved.count == 1, free.count == 1 {
            result[unresolved[0]] = free[0].workspaceFolders
        }
        return result
    }

    /// Convertit un cadre d'Accessibilité (origine en haut à gauche de l'écran principal, y vers
    /// le bas) en cadre Cocoa (origine en bas à gauche de l'écran principal, y vers le haut).
    /// Un écran placé AU-DESSUS du principal (ton M27 au-dessus du MacBook) a donc des y
    /// négatifs en Accessibilité, et des y plus grands que la hauteur du principal en Cocoa.
    static func cocoaFrame(fromAX frame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryScreenHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}
