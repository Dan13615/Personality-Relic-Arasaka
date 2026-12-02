import AppKit

/// Le menu de Capri, le même au clic droit sur elle et dans la barre des menus.
/// Il est reconstruit à chaque ouverture, pour que les libellés reflètent l'état actuel.
@MainActor
final class CapriMenu: NSObject, NSMenuDelegate {
    private let controller: PetController
    private var statusItem: NSStatusItem?

    init(controller: PetController) {
        self.controller = controller
    }

    func installStatusItem(icon: NSImage?) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = icon ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Capri")
        item.button?.toolTip = "Capri"
        let menu = NSMenu()
        menu.delegate = self      // → menuNeedsUpdate est appelé juste avant chaque ouverture
        item.menu = menu
        statusItem = item
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        fill(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        fill(menu)
        controller.refreshOllama()   // pour la prochaine ouverture
    }

    private func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        // Discuter, avec le raccourci global affiché à droite (⌃⌥C).
        let chat = item(controller.chat.isOpen ? "Fermer la discussion" : "Discuter", #selector(toggleChat), key: "c")
        chat.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(chat)
        menu.addItem(item("Nouvelle conversation", #selector(newConversation)))

        let brainItem = NSMenuItem(title: "Cerveau", action: nil, keyEquivalent: "")
        let brainMenu = NSMenu()
        brainMenu.autoenablesItems = false
        let claudeName = controller.claudeModels.first { $0.value == controller.settings.claudeModel }?.displayName ?? controller.settings.claudeModel
        let claude = item("Claude (\(claudeName))", #selector(chooseBrain(_:)))
        claude.representedObject = "claude"
        claude.state = controller.activeBrain is ClaudeBrain ? .on : .off
        brainMenu.addItem(claude)
        addClaudeItems(to: brainMenu)
        brainMenu.addItem(.separator())
        // Tout vient de ce qui est vraiment installé : Ollama lancé, et ses modèles (`ollama list`).
        let models = OllamaBrain.installedModelsNow()
        let ollamaInstalled = models != nil
        let hasModels = !(models ?? []).isEmpty
        let current = controller.settings.ollamaModel
        let ollamaTitle: String
        if !ollamaInstalled { ollamaTitle = "Ollama (non installé)" }
        else if !hasModels { ollamaTitle = "Ollama (aucun modèle)" }
        else if models?.contains(current) == true { ollamaTitle = "Ollama (\(current))" }
        else { ollamaTitle = "Ollama" }
        let ollama = item(ollamaTitle, #selector(chooseBrain(_:)))
        ollama.representedObject = "ollama"
        ollama.isEnabled = hasModels
        ollama.state = controller.activeBrain is OllamaBrain ? .on : .off
        brainMenu.addItem(ollama)

        // Les modèles installés, lus à chaque ouverture du menu ; le modèle choisi est coché.
        if let models {
            let modelItem = NSMenuItem(title: "Modèle Ollama", action: nil, keyEquivalent: "")
            let modelMenu = NSMenu()
            modelMenu.autoenablesItems = false
            if models.isEmpty {
                let none = NSMenuItem(title: "Aucun modèle : installe-en un avec ollama pull", action: nil, keyEquivalent: "")
                none.isEnabled = false
                modelMenu.addItem(none)
            }
            for model in models {
                let entry = item(OllamaBrain.isCloud(model) ? "\(model) (cloud)" : model, #selector(chooseOllamaModel(_:)))
                entry.representedObject = model
                entry.state = model == controller.settings.ollamaModel ? .on : .off
                modelMenu.addItem(entry)
            }
            modelItem.submenu = modelMenu
            brainMenu.addItem(modelItem)
        }
        brainItem.submenu = brainMenu
        menu.addItem(brainItem)

        menu.addItem(item("Modifier sa personnalité…", #selector(editPersona)))
        menu.addItem(.separator())

        menu.addItem(item("Navigateur de Capri", #selector(openBrowser)))
        let calendarItem = NSMenuItem(title: "Agenda des rappels", action: nil, keyEquivalent: "")
        calendarItem.submenu = calendarMenu()
        menu.addItem(calendarItem)
        addGoogleItems(to: menu)
        let permissions = NSMenuItem(title: "Autorisations…", action: nil, keyEquivalent: "")
        permissions.submenu = permissionsMenu()
        menu.addItem(permissions)
        menu.addItem(.separator())

        // Le radar : bandeau en haut des écrans avec les fenêtres VS Code, dépôts et branches.
        let radar = item("Radar", #selector(toggleRadar))
        radar.state = controller.settings.radar ? .on : .off
        radar.toolTip = "Bandeau en haut de chaque écran : fenêtres VS Code, dépôts, branches et worktrees"
        menu.addItem(radar)
        if controller.settings.radar {
            let screenItem = NSMenuItem(title: "Écran du bandeau", action: nil, keyEquivalent: "")
            let screenMenu = NSMenu()
            let auto = item("Celui où je travaille", #selector(chooseRadarScreen(_:)))
            auto.representedObject = ""
            auto.state = controller.settings.radarScreen.isEmpty ? .on : .off
            screenMenu.addItem(auto)
            screenMenu.addItem(.separator())
            for screen in NSScreen.screens {
                let entry = item(screen.localizedName, #selector(chooseRadarScreen(_:)))
                entry.representedObject = screen.localizedName
                entry.state = controller.settings.radarScreen == screen.localizedName ? .on : .off
                screenMenu.addItem(entry)
            }
            screenItem.submenu = screenMenu
            menu.addItem(screenItem)
        }
        let persona = item("Personnalité de Capri dans les sessions", #selector(toggleAgentPersona))
        persona.state = controller.settings.agentPersona ? .on : .off
        persona.toolTip = "Les agents lancés depuis le radar parlent comme Capri (le code reste neutre)"
        menu.addItem(persona)
        let hooks = item("Suivre mes sessions Claude", #selector(toggleClaudeHooks))
        hooks.state = controller.settings.claudeHooks ? .on : .off
        hooks.toolTip = "Alerte quand une session Claude Code (VS Code, terminal…) a fini ou attend ta permission"
        menu.addItem(hooks)
        menu.addItem(.separator())

        let calmTitle = controller.machine.isCalm ? "Reprendre" : "Rester tranquille"
        menu.addItem(item(calmTitle, #selector(toggleCalm)))

        let sleepTitle = controller.machine.state == .sleeping ? "Réveiller" : "Dormir"
        menu.addItem(item(sleepTitle, #selector(toggleSleep)))

        let sizeItem = NSMenuItem(title: "Taille", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for size in PetSize.allCases {
            let entry = item(size.menuTitle, #selector(chooseSize(_:)))
            entry.representedObject = size.rawValue
            entry.state = size == controller.size ? .on : .off
            sizeMenu.addItem(entry)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        // Les voix françaises installées sur le Mac (relues à chaque ouverture du menu).
        let voiceItem = NSMenuItem(title: "Voix", action: nil, keyEquivalent: "")
        let voiceMenu = NSMenu()
        voiceMenu.autoenablesItems = false
        let voices = SpeechOut.frenchVoices()
        let auto = item("Automatique" + (voices.first.map { " (\($0.name))" } ?? ""), #selector(chooseVoice(_:)))
        auto.representedObject = ""
        auto.state = controller.settings.voiceID.isEmpty ? .on : .off
        voiceMenu.addItem(auto)
        voiceMenu.addItem(.separator())
        if voices.isEmpty {
            let none = NSMenuItem(title: "Aucune voix française installée", action: nil, keyEquivalent: "")
            none.isEnabled = false
            voiceMenu.addItem(none)
        }
        for voice in voices {
            let entry = item("\(voice.name) — \(voice.language) · \(SpeechOut.qualityLabel(voice))", #selector(chooseVoice(_:)))
            entry.representedObject = voice.identifier
            entry.state = voice.identifier == controller.settings.voiceID ? .on : .off
            voiceMenu.addItem(entry)
        }
        voiceItem.submenu = voiceMenu
        menu.addItem(voiceItem)

        let skinItem = NSMenuItem(title: "Skin", action: nil, keyEquivalent: "")
        let skinMenu = NSMenu()
        for skin in Skin.allCases {
            let entry = item(skin.menuTitle, #selector(chooseSkin(_:)))
            entry.representedObject = skin.rawValue
            entry.state = skin == controller.skin ? .on : .off
            skinMenu.addItem(entry)
        }
        skinItem.submenu = skinMenu
        menu.addItem(skinItem)

        menu.addItem(.separator())
        menu.addItem(item("Réglages…", #selector(openSettings), key: ","))
        menu.addItem(item("Quitter Capri", #selector(quit), key: "q"))
    }

    /// Les outils de connecteurs autorisés « toujours ». Cliquer sur l'un d'eux le retire.
    private func permissionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let always = controller.settings.connectorAlways + controller.settings.devAlways
        if always.isEmpty {
            let empty = NSMenuItem(title: "Aucune autorisation permanente", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            let hint = NSMenuItem(title: "Clique pour retirer :", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
            for name in always {
                let title: String
                if name.hasPrefix("bash:") { title = "✓ Commande « \(name.dropFirst(5)) »" }
                else if name.hasPrefix("edit:") { title = "✓ Modifier les fichiers de \(name.dropFirst(5))" }
                else {
                    let (service, action) = ConnectorGate.parse(name)
                    title = "✓ \(service) · \(action.replacingOccurrences(of: "_", with: " "))"
                }
                let entry = item(title, #selector(revokeConnector(_:)))
                entry.representedObject = name
                menu.addItem(entry)
            }
        }
        return menu
    }

    @objc private func revokeConnector(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String { controller.revokeConnector(name) }
    }

    /// Google (Carnet + Tasks) : l'état de la connexion, en clair.
    private func addGoogleItems(to menu: NSMenu) {
        let auth = controller.googleAuth
        let status: NSMenuItem
        if controller.isConnectingGoogle {
            status = NSMenuItem(title: "Google : connexion en cours (regarde ton navigateur)…", action: nil, keyEquivalent: "")
            status.isEnabled = false
        } else if auth.isConnected {
            status = NSMenuItem(title: "Google : connecté ✓", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(item("Déconnecter Google", #selector(disconnectGoogle)))
            status.submenu = sub
        } else {
            do {
                _ = try GoogleAuth.loadClient()
                status = item("Connecter Google…", #selector(connectGoogle))
            } catch let error as GoogleAuth.AuthError {
                // Fichier client absent ou illisible : on le dit clairement, sans bouton qui ne mènerait à rien.
                if case .noClientFile = error {
                    status = NSMenuItem(title: "Google : fichier google-oauth-client.json manquant", action: nil, keyEquivalent: "")
                } else {
                    status = NSMenuItem(title: "Google : fichier google-oauth-client.json illisible", action: nil, keyEquivalent: "")
                }
                status.isEnabled = false
                menu.addItem(status)
                menu.addItem(item("   Ouvrir le dossier de Capri…", #selector(openSupportFolder)))
                return
            } catch {
                return
            }
        }
        menu.addItem(status)
    }

    /// Les agendas où Capri peut écrire ; celui des rappels est coché.
    private func calendarMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let service = controller.calendar
        guard service.hasAccess else {
            menu.addItem(item("Autoriser l'accès à l'agenda…", #selector(requestCalendarAccess)))
            return menu
        }
        let current = service.reminderCalendar?.calendarIdentifier
        // Regroupés par compte (Google, iCloud, Sur mon Mac…).
        let bySource = Dictionary(grouping: service.writableCalendars) { $0.source.title }
        for source in bySource.keys.sorted() {
            let header = NSMenuItem(title: source, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for calendar in (bySource[source] ?? []).sorted(by: { $0.title < $1.title }) {
                let entry = item("   " + calendar.title, #selector(chooseCalendar(_:)))
                entry.representedObject = calendar.calendarIdentifier
                entry.state = calendar.calendarIdentifier == current ? .on : .off
                menu.addItem(entry)
            }
        }
        if service.googleCalendars.isEmpty {
            menu.addItem(.separator())
            let hint = NSMenuItem(title: "Aucun agenda Google : Réglages Système → Comptes Internet", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
        return menu
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func toggleChat() { controller.toggleChat() }
    @objc private func openBrowser() { controller.browser.show() }
    @objc private func connectGoogle() { controller.connectGoogle() }
    @objc private func disconnectGoogle() { controller.disconnectGoogle() }
    @objc private func openSupportFolder() { NSWorkspace.shared.open(CapriSettings.supportDirectory) }
    @objc private func requestCalendarAccess() { controller.requestCalendarAccess() }

    @objc private func chooseCalendar(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let calendar = controller.calendar.store.calendar(withIdentifier: id) else { return }
        controller.calendar.chooseCalendar(calendar)
    }
    @objc private func newConversation() { controller.newConversation() }
    @objc private func editPersona() { controller.editPersona() }
    @objc private func toggleCalm() { controller.toggleCalm() }
    @objc private func toggleRadar() { controller.toggleRadar() }
    @objc private func toggleClaudeHooks() { controller.toggleClaudeHooks() }
    @objc private func toggleAgentPersona() { controller.toggleAgentPersona() }
    @objc private func chooseRadarScreen(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String { controller.setRadarScreen(name) }
    }

    /// « Modèle Claude » et « Effort » : la liste vient de ton programme `claude`, rien n'est écrit en dur.
    private func addClaudeItems(to menu: NSMenu) {
        let models = controller.claudeModels
        let current = controller.settings.claudeModel
        let modelItem = NSMenuItem(title: "Modèle Claude", action: nil, keyEquivalent: "")
        let modelMenu = NSMenu()
        modelMenu.autoenablesItems = false
        if models.isEmpty {
            let wait = NSMenuItem(title: "Liste en cours de chargement…", action: nil, keyEquivalent: "")
            wait.isEnabled = false
            modelMenu.addItem(wait)
        }
        for model in models {
            let entry = item(model.displayName, #selector(chooseClaudeModel(_:)))
            entry.representedObject = model.value
            entry.toolTip = model.description
            entry.state = model.value == current ? .on : .off
            modelMenu.addItem(entry)
        }
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        let effortItem = NSMenuItem(title: "Effort", action: nil, keyEquivalent: "")
        let effortMenu = NSMenu()
        effortMenu.autoenablesItems = false
        let efforts = models.first { $0.value == current }?.efforts ?? []
        if efforts.isEmpty {
            let none = NSMenuItem(title: "Non réglable avec ce modèle", action: nil, keyEquivalent: "")
            none.isEnabled = false
            effortMenu.addItem(none)
        } else {
            let names = ["low": "Bas", "medium": "Moyen", "high": "Élevé", "xhigh": "Très élevé", "max": "Maximum"]
            let byDefault = item("Par défaut", #selector(chooseClaudeEffort(_:)))
            byDefault.representedObject = ""
            byDefault.state = controller.settings.claudeEffort.isEmpty ? .on : .off
            effortMenu.addItem(byDefault)
            for effort in efforts {
                let entry = item(names[effort].map { "\($0) (\(effort))" } ?? effort, #selector(chooseClaudeEffort(_:)))
                entry.representedObject = effort
                entry.state = effort == controller.settings.claudeEffort ? .on : .off
                effortMenu.addItem(entry)
            }
        }
        effortItem.submenu = effortMenu
        menu.addItem(effortItem)
    }

    @objc private func chooseClaudeModel(_ sender: NSMenuItem) {
        if let model = sender.representedObject as? String { controller.setClaudeModel(model) }
    }

    @objc private func chooseClaudeEffort(_ sender: NSMenuItem) {
        if let effort = sender.representedObject as? String { controller.setClaudeEffort(effort) }
    }

    @objc private func chooseOllamaModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String else { return }
        controller.setOllamaModel(model)
    }

    @objc private func chooseBrain(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        controller.setBrain(name)
    }
    @objc private func toggleSleep() { controller.toggleSleep() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func openSettings() { controller.showSettings() }

    @objc private func chooseVoice(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { controller.setVoice(id) }
    }

    @objc private func chooseSkin(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let skin = Skin(rawValue: raw) else { return }
        controller.setSkin(skin)
    }

    @objc private func chooseSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let size = PetSize(rawValue: raw) else { return }
        controller.setSize(size)
    }
}
