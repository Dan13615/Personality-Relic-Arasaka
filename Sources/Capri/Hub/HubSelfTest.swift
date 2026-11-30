import AppKit
import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers

/// `Capri --hub-selftest` : vérifie le radar sans interface.
///
/// 1. des tests des petites fonctions (lecture du titre, de git status, conversion des coordonnées) ;
/// 2. les verrous IDE trouvés (SANS le jeton : la structure IDELock n'a pas de champ pour lui) ;
/// 3. l'état git des dossiers trouvés, regroupés comme dans le radar ;
/// 4. les fenêtres VS Code, si l'autorisation d'Accessibilité est donnée (jamais demandée ici).
@MainActor
enum HubSelfTest {
    static func run() -> Never {
        var passed = 0, failed = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { passed += 1; print("✓ \(name)") } else { failed += 1; print("✗ \(name)") }
        }
        let home = NSHomeDirectory()

        print("── Tests unitaires")
        let t1 = WindowWatcher.parseTitle("● main.swift - Capri - ~/Project/Capri")
        check("titre : chemin avec ~ développé", t1.path == home + "/Project/Capri")
        let t2 = WindowWatcher.parseTitle("README.md - Mon - Projet - /Users/x/Mon - Projet")
        check("titre : chemin contenant « - » gardé entier", t2.path == "/Users/x/Mon - Projet")
        let t3 = WindowWatcher.parseTitle("Capri - ~/Project/Capri")
        check("titre sans éditeur actif", t3.path == home + "/Project/Capri")
        let t4 = WindowWatcher.parseTitle("app.ts — ped (Workspace)")
        check("titre sans chemin → segments", t4.path == nil && t4.segments == ["app.ts", "ped (Workspace)"])

        let lockA = IDELock(port: 1, pid: 1, ideName: "VS Code", workspaceFolders: ["/p/dev-launcher/ped", "/p/dev-launcher/SHREK"])
        let lockB = IDELock(port: 2, pid: 1, ideName: "VS Code", workspaceFolders: ["/p/Capri"])
        let resolved = WindowWatcher.resolveFolders(titles: ["x.swift - Capri - /p/Capri", "app.ts - SHREK (Workspace)"], locks: [lockA, lockB])
        check("fenêtre → dossier par le titre", resolved[0] == ["/p/Capri"])
        check("multi-dossiers → verrou, dossier nommé en premier", resolved[1] == ["/p/dev-launcher/SHREK", "/p/dev-launcher/ped"])
        let alone = WindowWatcher.resolveFolders(titles: ["Untitled (Workspace)"], locks: [lockA])
        check("espace sans nom : seul verrou restant", alone[0] == lockA.workspaceFolders)

        let status = Git.parseStatus("""
        # branch.oid f7976ef478438db042e02032d41f92aa7e16679c
        # branch.head main
        # branch.upstream origin/main
        # branch.ab +2 -1
        1 .M N... 100644 100644 100644 a b README.md
        ? notes.txt
        """)
        check("git status : branche, ↑2 ↓1, 2 modifiés",
              status == Git.Status(branch: "main", shortSHA: "f7976ef", ahead: 2, behind: 1, changed: 2))
        check("git status : HEAD détaché", Git.parseStatus("# branch.oid abcdef1234\n# branch.head (detached)\n").branch == nil)
        check("worktree list", Git.parseWorktrees("worktree /a\nHEAD 1\nbranch refs/heads/main\n\nworktree /b\nHEAD 2\ndetached\n") == ["/a", "/b"])
        check("FSEvents : HEAD oui, objects non", GitWatcher.isInteresting("/r/.git/HEAD") && !GitWatcher.isInteresting("/r/.git/objects/ab/cd"))
        check("FSEvents : index.lock ignoré, refs oui", !GitWatcher.isInteresting("/r/.git/index.lock") && GitWatcher.isInteresting("/r/.git/refs/heads/main"))
        // Écran principal 1512×982 ; un écran AU-DESSUS : y négatifs en Accessibilité.
        let above = WindowWatcher.cocoaFrame(fromAX: CGRect(x: 0, y: -1440, width: 2560, height: 1415), primaryScreenHeight: 982)
        check("coordonnées : écran au-dessus → y Cocoa > hauteur du principal", above.minY == 1007 && above.maxY == 2422)
        let below = WindowWatcher.cocoaFrame(fromAX: CGRect(x: 0, y: 32, width: 800, height: 600), primaryScreenHeight: 982)
        check("coordonnées : fenêtre sous la barre des menus", below.minY == 350)

        // Hooks : la fusion dans settings.json garde tout le reste, dans le même ordre.
        let original = "{\n  \"model\": \"opus\",\n  \"hooks\": {\n    \"Stop\": [\n      {\n        \"hooks\": [\n          {\n            \"type\": \"command\",\n            \"command\": \"say fini\"\n          }\n        ]\n      }\n    ]\n  },\n  \"theme\": \"dark\"\n}\n"
        let installed = (try? ClaudeHooks.merge(original, install: true)) ?? ""
        check("hooks : ajoutés à Stop et Notification", installed.components(separatedBy: ClaudeHooks.marker).count == 3)
        check("hooks : le hook existant et les autres clés sont gardés",
              installed.contains("say fini") && installed.contains("\"theme\": \"dark\"") && installed.hasPrefix("{\n  \"model\""))
        check("hooks : async et délai court", installed.contains("\"async\": true") && installed.contains("\"timeout\": 5"))
        check("hooks : réinstaller ne double rien", (try? ClaudeHooks.merge(installed, install: true)) == installed)
        check("hooks : retirer rend le fichier d'origine", (try? ClaudeHooks.merge(installed, install: false)) == original)
        let bare = "{\n  \"model\": \"opus\"\n}\n"
        check("hooks : sans hooks avant → plus de clé hooks après retrait",
              (try? ClaudeHooks.merge((try? ClaudeHooks.merge(bare, install: true)) ?? "", install: false)) == bare)
        check("hooks : JSON invalide → refus, rien d'écrit", (try? ClaudeHooks.merge("{ cassé", install: true)) == nil)
        check("extrait : une ligne, 200 caractères max",
              ClaudeSessionAlerts.excerpt("Ligne 1\n\n```swift\nlet x = 1\n```\n" + String(repeating: "a", count: 300)).count == 201)

        print("\n── Verrous IDE (~/.claude/ide, sans le jeton)")
        let locks = IDELock.readAll()
        if locks.isEmpty { print("  (aucun : VS Code fermé, ou extension Claude Code absente)") }
        for lock in locks {
            print("  port \(lock.port) · pid \(lock.pid) · \(lock.ideName)")
            for folder in lock.workspaceFolders { print("    \(folder)") }
        }

        print("\n── Écrans")
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for screen in NSScreen.screens {
            print("  #\(screen.displayID) \(screen.localizedName) \(NSStringFromRect(screen.frame)) visible \(NSStringFromRect(screen.visibleFrame))")
        }

        print("\n── Fenêtres VS Code (Accessibilité)")
        var windowFolders: [String] = []
        if AXIsProcessTrusted() {
            let windows = WindowWatcher.readWindows().map(\.window)
            if windows.isEmpty { print("  (aucune fenêtre VS Code ouverte)") }
            for window in windows {
                let frame = WindowWatcher.cocoaFrame(fromAX: window.axFrame, primaryScreenHeight: primaryHeight)
                let screen = Hub.screen(for: frame, among: NSScreen.screens)
                print("  « \(window.title) » écran #\(screen?.displayID ?? 0) AX \(NSStringFromRect(window.axFrame)) → Cocoa \(NSStringFromRect(frame))")
                for folder in window.folders { print("    \(folder)") }
                windowFolders += window.folders
            }
        } else {
            print("  (Accessibilité non autorisée pour ce programme : rien à lire. L'app la demande quand le radar s'allume.)")
        }

        print("\n── Git (lecture seule, GIT_OPTIONAL_LOCKS=0)")
        // Les dossiers des verrous et des fenêtres, plus ceux de ~/Project pour montrer le regroupement.
        let project = home + "/Project"
        var demo: [String] = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: project))?.sorted() ?? [] where !name.hasPrefix(".") {
            let path = project + "/" + name
            demo.append(path)
            if name.hasSuffix("-wt") {   // un dossier qui range des worktrees
                for sub in (try? FileManager.default.contentsOfDirectory(atPath: path))?.sorted() ?? [] where !sub.hasPrefix(".") {
                    demo.append(path + "/" + sub)
                }
            }
        }
        var folders: [String] = []
        for folder in locks.flatMap(\.workspaceFolders) + windowFolders + demo where !folders.contains(folder) { folders.append(folder) }
        let started = Date()
        let snapshot = Git.snapshot(folders: folders)
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        for group in snapshot.groups {
            print("  \(line(group.main))")
            for worktree in group.worktrees { print("    ⎇ \(line(worktree))") }
            for submodule in group.submodules { print("    ◫ \(line(submodule))") }
        }
        print("  (\(folders.count) dossiers, \(snapshot.groups.count) groupes, lus en \(elapsed) ms)")
        let equipe = snapshot.groups.first { $0.main.name == "2026-equipe-04" }
        if let equipe {
            check("2026-equipe-04 : ses worktrees de 2026-equipe-04-wt sont regroupés dessous",
                  equipe.worktrees.contains { $0.path.contains("2026-equipe-04-wt/") })
        }
        if let launcher = snapshot.groups.first(where: { $0.main.name == "dev-launcher" }) {
            check("dev-launcher : ses sous-modules sont rangés dessous", !launcher.submodules.isEmpty)
        }

        // `--render <dossier>` : dessine le bandeau (replié, déplié, sans autorisation) en PNG,
        // avec les vrais dépôts lus ci-dessus et deux fausses fenêtres.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--render"), index + 1 < arguments.count {
            render(snapshot: snapshot, to: arguments[index + 1])
        }

        print("\n\(passed) réussis, \(failed) échoués")
        exit(failed == 0 ? 0 : 1)
    }

    private static func render(snapshot: GitSnapshot, to directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        func fake(_ title: String, _ folders: [String], x: CGFloat) -> RadarWindow {
            let window = VSCodeWindow(id: title, pid: 0, title: title, axFrame: CGRect(x: x, y: 40, width: 900, height: 700), folders: folders)
            var groups: [GitRepoGroup] = []
            var open = Set<String>()
            for folder in folders {
                guard let path = snapshot.repoForFolder[folder] else { continue }
                open.insert(path)
                if let group = snapshot.group(containing: path), !groups.contains(where: { $0.id == group.id }) { groups.append(group) }
            }
            let primary = folders.first.flatMap { snapshot.repoForFolder[$0] }.flatMap { snapshot.repo(at: $0) }
            return RadarWindow(window: window, primary: primary, groups: groups, openPaths: open)
        }
        let project = NSHomeDirectory() + "/Project"
        let windows = [
            fake("RadarStrip.swift - Capri - ~/Project/Capri", [project + "/Capri"], x: 0),
            fake("app.ts - dev-launcher (Workspace)", ["ped", "SHREK", "app-notary", "origin"].map { project + "/dev-launcher/" + $0 }, x: 500),
            fake("main.py - talent-engine - ~/Project/2026-equipe-04-wt/talent-engine", [project + "/2026-equipe-04-wt/talent-engine"], x: 900),
        ]
        let hub = Hub()
        let state = RadarStripState(screenID: 1)
        state.isPrimary = true
        hub.preview(screens: [RadarScreen(id: 1, windows: windows)], trusted: true)
        func save(_ name: String) {
            let view = RadarStripView(hub: hub, state: state, onRaise: { _ in }, onSize: { _ in })
            let renderer = ImageRenderer(content: view.background(Color(white: 0.25)))
            renderer.scale = 2
            guard let image = renderer.cgImage,
                  let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: directory).appendingPathComponent(name) as CFURL,
                                                                    UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            print("  → \(directory)/\(name)")
        }
        print("\n── Rendu du bandeau")
        save("radar-replie.png")
        state.expanded = true
        save("radar-deplie.png")
        hub.preview(screens: [], trusted: false)
        save("radar-autorisation.png")
        state.isPrimary = false
        save("radar-ecran-sans-vscode.png")

        // La pile d'alertes, telle qu'elle descend du bandeau.
        let stack = RadarAlertStack()
        stack.tailPosition = 120
        stack.visible = [
            RadarAlert(label: "claude", title: "Claude a fini · Capri (radar)",
                       text: "J'ai ajouté le mode radar : l'avatar se cache et les alertes descendent du bandeau…", time: "14:32",
                       actions: [.init(title: "Ouvrir", isPrimary: true) {}, .init(title: "OK") {}]),
            RadarAlert(label: "rappel", title: "Point hebdo équipe", text: "Dans 10 minutes : Point hebdo équipe. Lien de visio prêt.",
                       time: "à 15 h", actions: [.init(title: "OK", isPrimary: true) {}, .init(title: "Dans 5 min") {}, .init(title: "Ouvrir") {}]),
            RadarAlert(label: "réponse", title: "Capri a répondu", text: "C'est noté, Daniil ! À 11 h 05 je te le rappelle.",
                       time: "14:30", actions: [.init(title: "Ouvrir", isPrimary: true) {}]),
        ]
        let renderer = ImageRenderer(content: RadarAlertsView(stack: stack) { _, _ in }.background(Color(white: 0.25)))
        renderer.scale = 2
        if let image = renderer.cgImage,
           let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: directory).appendingPathComponent("radar-alertes.png") as CFURL,
                                                             UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            print("  → \(directory)/radar-alertes.png")
        }
    }

    private static func line(_ repo: GitRepoInfo) -> String {
        var text = "\(repo.name) · \(repo.branchLabel) · \(repo.changedLabel)"
        if let sync = repo.syncLabel { text += " · \(sync)" }
        return text + "  [\(repo.path)]"
    }
}
