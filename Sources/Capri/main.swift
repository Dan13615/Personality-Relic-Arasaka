import AppKit

/// Point d'entrée. On crée l'application à la main (pas de storyboard, pas de SwiftUI pour l'instant).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Un menu principal invisible (Capri n'a pas de barre de menus à elle), juste pour que
    /// ⌘C, ⌘V, ⌘X, ⌘A et ⌘Z marchent dans la bulle et le navigateur : ces raccourcis passent par le menu Édition.
    static func editMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(NSMenuItem(title: "Quitter Capri", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Édition")
        edit.addItem(NSMenuItem(title: "Annuler", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Rétablir", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Couper", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copier", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Coller", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Tout sélectionner", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    private var controller: PetController?
    private var menu: CapriMenu?

    /// Quitter Capri avec des agents au travail : on demande d'abord (leurs sessions restent reprenables).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, !controller.agentManager.running.isEmpty else {
            controller?.agentManager.agents.forEach { $0.terminate() }
            return .terminateNow
        }
        let count = controller.agentManager.running.count
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Un agent travaille encore" : "\(count) agents travaillent encore"
        alert.informativeText = "Quitter Capri les arrête. Leurs sessions restent reprenables (claude --resume, ou « Continuer dans le terminal »)."
        alert.addButton(withTitle: "Quitter quand même")
        alert.addButton(withTitle: "Annuler")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        controller.agentManager.agents.forEach { $0.terminate() }
        return .terminateNow
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tout de suite : la recherche du programme `claude` (en arrière-plan, quelques secondes).
        ClaudeCLI.shared.startSearch()
        let library = SpriteLibrary()
        let controller = PetController(library: library)
        let menu = CapriMenu(controller: controller)
        controller.menuProvider = { [weak menu] in menu?.makeMenu() ?? NSMenu() }
        menu.installStatusItem(icon: library.menuBarIcon())
        NSApp.mainMenu = Self.editMenu()
        controller.start()
        self.controller = controller
        // Premier lancement : la fenêtre de réglages s'ouvre toute seule (une fois).
        controller.settingsWindow.showIfFirstLaunch()

        // Mode test caché : `Capri --open-chat ["message"]` ouvre la bulle (et envoie le message) au lancement.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--open-chat") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                controller.toggleChat()
                if index + 1 < arguments.count {
                    controller.chat.model.input = arguments[index + 1]
                    controller.chat.model.send()
                }
            }
        }
        self.menu = menu
    }
}

// Le code de ce fichier s'exécute sur le fil principal : on le dit explicitement à Swift.
MainActor.assumeIsolated {
    // Mode test caché : `Capri --selftest "message" ["message 2" …]`, sans interface.
    let arguments = CommandLine.arguments
    // Mode relais MCP : lancé par `claude` pour accéder aux pouvoirs de Capri (voir ToolServer.swift).
    if arguments.contains("--mcp-server") {
        MCPServer.run()
    }
    if let index = arguments.firstIndex(of: "--listen-selftest") {
        ListenSelfTest.run(file: index + 1 < arguments.count ? arguments[index + 1] : nil)
        dispatchMain()
    }
    if arguments.contains("--dev-selftest") {
        DevSelfTest.run()
    }
    // `Capri --hub-selftest` : verrous IDE (sans le jeton), état git et fenêtres VS Code.
    if arguments.contains("--hub-selftest") {
        HubSelfTest.run()
    }
    // `Capri --agents-restart-test <dépôt jetable>` : reprise des sessions après une relance (vrais agents).
    if let index = arguments.firstIndex(of: "--agents-restart-test"), index + 1 < arguments.count {
        AgentRestartTest.run(folder: arguments[index + 1])
    }
    // `Capri --markdown-scan <transcripts…>` : vérifie le rendu Markdown sur de vrais messages (comptes seulement).
    if let index = arguments.firstIndex(of: "--markdown-render"), index + 3 < arguments.count {
        MarkdownScan.render(file: arguments[index + 1], needle: arguments[index + 2], to: arguments[index + 3])
    }
    if let index = arguments.firstIndex(of: "--markdown-scan") {
        MarkdownScan.run(files: Array(arguments[(index + 1)...]))
    }
    if arguments.contains("--voice-selftest") {
        VoiceSelfTest.run()
    }
    if arguments.contains("--google-selftest") {
        GoogleSelfTest.run()
        dispatchMain()
    }
    if let index = arguments.firstIndex(of: "--selftest") {
        // `--answers "Refuser,Autoriser une fois"` : réponses aux demandes d'autorisation, dans l'ordre.
        var messages = Array(arguments[(index + 1)...])
        var answers: [String]?
        if let a = messages.firstIndex(of: "--answers"), a + 1 < messages.count {
            answers = messages[a + 1].components(separatedBy: ",")
            messages.removeSubrange(a...(a + 1))
        }
        SelfTest.run(messages: messages, answers: answers)
        dispatchMain()   // fait tourner la boucle principale ; SelfTest quitte à la fin
    }
    // Mode caché : `Capri --render-ui dossier`, dessine les bulles en PNG pour vérifier leur look.
    if let index = arguments.firstIndex(of: "--render-ui"), index + 1 < arguments.count {
        UIRender.run(directory: arguments[index + 1])
    }

    // Mode caché : `Capri --settings-render dossier`, dessine les onglets des réglages en PNG.
    if let index = arguments.firstIndex(of: "--settings-render"), index + 1 < arguments.count {
        SettingsRender.run(directory: arguments[index + 1])
    }

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    // « accessory » : pas d'icône dans le Dock ni dans Cmd+Tab. (Dans Capri.app, LSUIElement fait pareil.)
    app.setActivationPolicy(.accessory)
    app.run()   // ne revient qu'à la fermeture de l'app, donc `delegate` reste en vie
}
