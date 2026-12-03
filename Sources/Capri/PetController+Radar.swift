import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Mode radar (tour de contrôle) : bandeau, panneau latéral, alertes et hooks de Claude Code.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Actions du menu

    /// Menu « Radar » : allume ou éteint le bandeau des fenêtres VS Code (réglage gardé).
    func toggleRadar() {
        let wasOpen = chat.isOpen
        if wasOpen { chat.close() }
        settings.radar.toggle()
        settings.save()
        if settings.radar { radar.start() } else { radar.stop() }
        applyRadarMode()
        if wasOpen { toggleChat() }   // la bulle se rouvre au bon endroit (sous le radar, ou sur Capri)
    }

    /// Menu « Écran du bandeau » ("" = celui où je travaille).
    func setRadarScreen(_ name: String) {
        settings.radarScreen = name
        settings.save()
        radar.preferenceChanged()
    }

    /// Menu « Personnalité de Capri dans les sessions » (vaut pour les prochains agents).
    func toggleAgentPersona() {
        settings.agentPersona.toggle()
        settings.save()
    }

    /// Menu « Suivre mes sessions Claude » : installe ou retire les hooks (réglage gardé).
    func toggleClaudeHooks() {
        settings.claudeHooks.toggle()
        settings.save()
        applyClaudeHooks()
    }

    // MARK: - Mode radar

    func setUpRadar() {
        alerts.anchor = { [weak self] id in self?.radar.anchor(for: id) }
        // Un seul bandeau : toutes les alertes descendent de lui, sur son écran.
        alerts.screenOverride = { [weak self] in
            guard let self, self.radarMode, self.radar.isRunning else { return nil }
            return self.radar.screen
        }
        alerts.avoid = { [weak self] id in
            guard let self, self.radarMode else { return nil }
            var frames: [CGRect] = []
            if self.sidePanel.screenID == id { frames.append(self.sidePanel.frame) }
            if self.chat.isOpen, self.chatScreenID == id { frames.append(self.chat.frame) }
            guard var union = frames.first else { return nil }
            for frame in frames.dropFirst() { union = union.union(frame) }
            return union
        }
        // Mode radar : « CAPRI » déplie le bandeau (sessions, dépôts, nouvel agent) ; la bulle classique reste sur ⌃⌥C.
        radar.preferredScreenName = { [weak self] in self?.settings.radarScreen ?? "" }
        radar.onLaunch = { [weak self] repo in self?.openLauncher(for: repo) }
        radar.onOpenAgent = { [weak self] agent in self?.openProgress(agent) }
        radar.onCleanWorktrees = { [weak self] in self?.cleanWorktrees() }
        setUpProjects()
        radar.ci.allAlertsRepos = { [weak self] in Set(self?.settings.ciAllAlertsRepos ?? []) }
        // CI cassée sur une branche qui te concerne : une alerte (avec « Ouvrir » la page GitHub).
        radar.ci.onBroken = { [weak self] repo, branch, url in
            guard let self else { return }
            let open = url.flatMap(URL.init(string:)).map { link in
                [RadarAlert.Action(title: "Ouvrir", isPrimary: true) { NSWorkspace.shared.open(link) }]
            } ?? []
            self.alerts.push(RadarAlert(label: "CI", title: "CI cassée · \(repo) · \(branch)", text: "", actions: open),
                             on: self.radar.screen ?? self.screen)
        }
        radar.onRemoveAgent = { [weak self] agent in
            self?.sidePanel.remove(agent: agent)
            self?.agentManager.remove(agent)
        }
        // Garder les sessions après une relance : les onglets ouverts sont enregistrés avec elles.
        agentManager.tabState = { [weak self] in
            guard let self else { return ([], nil) }
            let open = self.sidePanel.model.tabs.compactMap { tab -> String? in
                if case .agent(let agent) = tab, !agent.isExternal { return agent.sessionID }
                return nil
            }
            var selected: String?
            if case .agent(let agent)? = self.sidePanel.model.current { selected = agent.sessionID }
            return (open, selected)
        }
        sidePanelSubscription = sidePanel.model.$tabs.combineLatest(sidePanel.model.$selected)
            .sink { [weak self] _ in self?.agentManager.schedulePersist() }
        let restored = agentManager.restore()
        sidePanel.model.tabs = restored.tabs.map { .agent($0) }
        sidePanel.model.selected = (restored.selected ?? restored.tabs.first).map { SideTab.agent($0).id }
        radar.onExternal = { [weak self] session in self?.openExternal(session) }
        sidePanel.screen = { [weak self] in self?.radar.screen ?? NSScreen.withMouse }
        radar.isPinned = { [weak self] in self?.sidePanel.isVisible ?? false }
        // Agrandi ou à droite : le choix est gardé (onglets, masquer/montrer, relance).
        sidePanel.model.expanded = settings.sidePanelExpanded
        sidePanel.onExpandedChange = { [weak self] expanded in
            self?.settings.sidePanelExpanded = expanded
            self?.settings.save()
        }
        sidePanel.actions = SideActions(
            launch: { [weak self] draft in self?.launch(draft) },
            send: { [weak self] agent, text, files in
                guard let self else { return }
                if agent.isExternal {
                    // « Continuer ici » : une copie de la session, dans un nouvel onglet.
                    if let copy = self.agentManager.continueHere(agent, prompt: text, attachments: files) { self.sidePanel.open(copy) }
                } else {
                    self.agentManager.send(text, to: agent, attachments: files)
                }
            },
            stop: { agent in agent.stop() },
            openVSCode: { [weak self] agent in
                guard let self else { return }
                if agent.isExternal, self.hub.window(containing: agent.folder) == nil,
                   let session = self.agentManager.externals.first(where: { $0.sessionID == agent.externalSessionID }),
                   let app = ProcessTree.hostApplication(of: session.pid) {
                    app.activate()   // une session de terminal (ou de l'app Claude) : on active son app
                } else {
                    self.openInVSCode(agent.workingDirectory)
                }
            },
            terminal: { [weak self] agent in self?.continueInTerminal(agent) },
            remove: { [weak self] agent in
                self?.sidePanel.remove(agent: agent)
                self?.agentManager.remove(agent)
            },
            closeTab: { [weak self] tab in
                self?.sidePanel.close(tab)
                if case .agent(let agent) = tab, agent.isExternal { self?.agentManager.closeViewer(agent) }
            },
            hide: { [weak self] in self?.sidePanel.hide() },
            toggleExpanded: { [weak self] in self?.sidePanel.toggleExpanded() })
        // On cherche le `claude` le plus récent en arrière-plan (chaque `--version` prend un instant).
        ClaudeCLI.shared.startSearch()
        agentManager.onTurnEnded = { [weak self] agent in self?.agentTurnEnded(agent) }
        agentManager.onNeedsPermission = { [weak self] agent in self?.agentNeedsPermission(agent) }
        radar.menuProvider = { [weak self] in self?.menuProvider?() }
        radar.onLayout = { [weak self] in self?.radarLayoutChanged() }
        if settings.radar { radar.start() }
        applyRadarMode()
        applyClaudeHooks()
    }

    /// Radar allumé : Capri disparaît, son affichage et sa machine à états se mettent en pause.
    /// Radar éteint : elle revient exactement comme avant.
    func applyRadarMode() {
        if radarMode {
            // Une notification « à l'ancienne » (Capri téléportée) en cours : elle passe sous le radar.
            if let pending = currentNotification {
                notificationWindow.hide()
                currentNotification = nil
                notificationQueue.insert(pending, at: 0)
                machine.notificationDone()
            }
            speech.hide()
            panel.orderOut(nil)
            for notification in notificationQueue { showCalendarAlert(notification) }
            notificationQueue.removeAll()
            agentManager.startPolling()
        } else {
            sidePanel.hide()
            agentManager.stopPolling()
            panel.orderFrontRegardless()
            ensureOnScreen(reason: "radar éteint")
        }
        updateRendering()
        log.notice("Mode radar : \(self.radarMode ? "oui (avatar caché)" : "non", privacy: .public)")
    }

    func applyClaudeHooks() {
        if settings.claudeHooks {
            if hookServer == nil {
                let server = HookSocketServer { [weak self] event, ppid in
                    guard let self else { return }
                    // Les sessions lancées par Capri ont leur propre alerte : on ignore leurs hooks.
                    let session = event["session_id"] as? String ?? ""
                    if self.agentManager.owns(sessionID: session) { return }
                    self.agentManager.hookEvent(name: event["hook_event_name"] as? String ?? "", sessionID: session)
                    self.sessionAlerts.handle(event, ppid: ppid)
                    // L'avatar réagit aussi aux sessions VS Code / terminal (s'il est visible).
                    let name = self.agentManager.externals.first { $0.sessionID == session }?.name ?? "ta session"
                    switch event["hook_event_name"] as? String {
                    case "Stop": self.react(.agentFinished, title: name)
                    case "Notification": self.react(.needsAnswer, title: name)
                    default: break
                    }
                }
                server.start()
                hookServer = server
            }
            do { try ClaudeHooks.install() } catch {
                log.error("Hooks Claude : \(error.localizedDescription, privacy: .public)")
                alerts.push(RadarAlert(label: "erreur", title: "Hooks Claude non installés", text: error.localizedDescription,
                                       actions: [RadarAlert.Action(title: "OK") {}]), on: NSScreen.withMouse ?? screen)
            }
        } else {
            hookServer?.stop()
            hookServer = nil
            do { try ClaudeHooks.uninstall() } catch {
                log.error("Retrait des hooks Claude : \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Le bandeau a bougé : la bulle (si elle est ouverte sous le radar) et les alertes suivent.
    func radarLayoutChanged() {
        if radarMode, chat.isOpen, let (point, target) = radarChatAnchor(chatScreenID) { chat.place(below: point, on: target) }
        sidePanel.relayout()
        projectsPanel.relayout()
        alerts.relayout()
    }

    /// Où accrocher la bulle sur un écran : sous le bandeau, sinon en haut au centre.
    func radarChatAnchor(_ id: CGDirectDisplayID?) -> (CGPoint, NSScreen)? {
        let target = id.flatMap { id in NSScreen.screens.first { $0.displayID == id } } ?? NSScreen.withMouse
        guard let target else { return nil }
        if let point = radar.anchor(for: nil), let stripScreen = radar.screen { return (point, stripScreen) }
        return (CGPoint(x: target.frame.midX, y: target.visibleFrame.maxY - 4), target)
    }
}
