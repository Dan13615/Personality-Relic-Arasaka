import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Agents : lancer un agent dans un dépôt, suivre son avancée, et prévenir quand il a fini ou attend une réponse.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Agents

    /// Une nouvelle discussion dans un dossier (clic sur un dépôt, un worktree ou une branche du radar) :
    /// un onglet « brouillon » dans le panneau de droite, avec le prompt et ses réglages en bas.
    func openLauncher(for repo: GitRepoInfo) {
        let busy = agentManager.agents.contains { $0.folder == repo.path && ($0.light == .working || $0.light == .waiting) }
        let model = LauncherModel(folder: repo.path, repo: repo, options: settings.agentOptions, models: claudeModels,
                                  busyWarning: busy ? "Un agent de Capri travaille déjà ici : coche « Nouveau worktree » pour l'isoler." : nil)
        sidePanel.openDraft(model)
    }

    /// Lancement depuis un brouillon du panneau de droite.
    func launch(_ draft: LauncherModel) {
        settings.agentOptions = draft.options
        settings.save()
        if let agent = agentManager.launch(folder: draft.folder, repo: draft.repo, options: draft.options, prompt: draft.prompt,
                                            attachments: draft.attachments, extraDirectories: draft.extraDirectories,
                                            projectFile: draft.projectFile) {
            sidePanel.replace(draft: draft, with: agent)
        }
    }

    /// La discussion d'un agent, dans le panneau de droite.
    func openProgress(_ agent: AgentRunner) {
        // Session restaurée que VS Code a rouverte : on montre la session vivante (lecture seule).
        if agent.liveElsewhere, let id = agent.sessionID,
           let live = agentManager.externals.first(where: { $0.sessionID == id }) {
            openExternal(live)
            return
        }
        alerts.dismiss(key: "agent:" + agent.id.uuidString)
        alerts.dismiss(key: "agent-perm:" + agent.id.uuidString)
        sidePanel.open(agent)
    }

    /// Une session VS Code ou terminal : sa conversation en direct dans le panneau de droite
    /// (lecture seule, depuis son transcript). Sans transcript lisible : on met sa fenêtre devant.
    func openExternal(_ session: ExternalSession) {
        agentManager.markSeen(session)
        if let viewer = agentManager.viewer(for: session) {
            log.notice("Panneau : session externe \(session.name, privacy: .public)")
            sidePanel.open(viewer)
            return
        }
        log.notice("Panneau : pas de transcript pour \(session.sessionID, privacy: .public), on met sa fenêtre devant")
        if let window = hub.window(containing: session.cwd) {
            hub.windowWatcher.raise(window)
        } else if let app = ProcessTree.hostApplication(of: session.pid) {
            app.activate()
        }
    }

    func openInVSCode(_ folder: String) {
        if let window = hub.window(containing: folder) { hub.windowWatcher.raise(window); return }
        guard let vscode = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode") else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: folder)], withApplicationAt: vscode, configuration: NSWorkspace.OpenConfiguration())
    }

    /// « Continuer dans le terminal » : un petit fichier .command que Terminal ouvre et exécute
    /// (pas d'AppleScript : aucune autorisation « Automatisation » à demander).
    func continueInTerminal(_ agent: AgentRunner) {
        guard let session = agent.sessionID else { return }
        agentManager.withClaude { [weak self] claude in self?.openTerminal(for: agent, session: session, claude: claude) }
    }

    func openTerminal(for agent: AgentRunner, session: String, claude: URL) {
        if agent.isRunning { agent.terminate() }   // une session ne doit pas tourner à deux endroits
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = "#!/bin/zsh\ncd \(quote(agent.workingDirectory)) && exec \(quote(claude.path)) --resume \(session)\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("capri-\(session.prefix(8)).command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
            NSWorkspace.shared.open(url)
        } catch {
            log.error("Terminal : \(error.localizedDescription, privacy: .public)")
        }
    }

    func agentScreen(_ agent: AgentRunner) -> NSScreen {
        hub.window(containing: agent.folder).flatMap { hub.screen(of: $0) } ?? NSScreen.withMouse ?? screen
    }

    func agentTurnEnded(_ agent: AgentRunner) {
        alerts.dismiss(key: "agent-perm:" + agent.id.uuidString)
        react(agent.light == .error ? .agentFailed : .agentFinished, title: agent.title)
        guard !agent.isViewed else { return }
        let last = agent.entries.last { $0.kind == .text }?.text ?? agent.lastSummary
        let failed = agent.light == .error
        let place = agent.repo.map { "\($0.name) (\($0.branchLabel))" } ?? (agent.folder as NSString).lastPathComponent
        alerts.push(RadarAlert(key: "agent:" + agent.id.uuidString, label: "agent",
                               title: (failed ? "Agent arrêté · " : "Agent fini · ") + agent.title,
                               text: place + " — " + ClaudeSessionAlerts.excerpt(last), time: ClaudeSessionAlerts.clock(),
                               actions: [RadarAlert.Action(title: "Ouvrir", isPrimary: true) { [weak self] in
                                   self?.openProgress(agent)
                               }, RadarAlert.Action(title: "OK") { agent.isViewed = true; agent.isViewed = false }],
                               autoClose: nil), on: agentScreen(agent))
    }

    func agentNeedsPermission(_ agent: AgentRunner) {
        guard !agent.isViewed, let pending = agent.pendingPermission else { return }
        react(.needsAnswer, title: agent.title)
        alerts.push(RadarAlert(key: "agent-perm:" + agent.id.uuidString, label: "agent",
                               title: (pending.kind == .question ? "Claude a une question · " : pending.kind == .plan ? "Claude propose un plan · " : "Claude attend ta permission · ") + agent.title,
                               text: pending.text + (pending.detail.isEmpty ? "" : "\n" + ClaudeSessionAlerts.excerpt(pending.detail, limit: 160)),
                               time: ClaudeSessionAlerts.clock(),
                               actions: [RadarAlert.Action(title: "Ouvrir", isPrimary: true) { [weak self] in
                                   self?.openProgress(agent)
                               }], autoClose: nil), on: agentScreen(agent))
    }

    /// Agenda en mode radar : une alerte sous le bandeau de l'écran de la souris (mêmes boutons).
    func showCalendarAlert(_ notification: EventNotification) {
        guard Date().timeIntervalSince(notification.start) <= 15 * 60 else { return }   // périmée
        let time = notification.isAllDay ? "aujourd'hui" : "à " + CalendarService.french(notification.start, withDay: false)
        alerts.push(RadarAlert(key: "cal:" + notification.key, label: "rappel", title: notification.title,
                               text: LocalLines.notification(notification), time: time, actions: [
                                   RadarAlert.Action(title: "OK", isPrimary: true) {},
                                   RadarAlert.Action(title: "Dans 5 min") { [weak self] in self?.snooze(notification) },
                                   RadarAlert.Action(title: "Ouvrir") { [weak self] in self?.openEvent(notification) },
                               ], autoClose: 600), on: NSScreen.withMouse ?? screen)
    }

    /// Mode radar : Capri a fini de répondre pendant que la bulle était fermée.
    func replyEndedWhileClosed() {
        guard radarMode, !chat.isOpen,
              let last = chat.model.messages.last(where: { $0.role == .capri }), !last.text.isEmpty else { return }
        alerts.push(RadarAlert(key: "reply:" + last.id.uuidString, label: "réponse", title: "Capri a répondu",
                               text: ClaudeSessionAlerts.excerpt(last.text, limit: 220), time: ClaudeSessionAlerts.clock(),
                               actions: [RadarAlert.Action(title: "Ouvrir", isPrimary: true) { [weak self] in
                                   if self?.chat.isOpen == false { self?.toggleChat() }
                               }]), on: NSScreen.withMouse ?? screen)
    }

    /// « Ranger les worktrees d'agents… » : ceux des dépôts du radar et des agents, sauf où un agent tourne.
    func cleanWorktrees() {
        var repos = hub.mainRepoPaths
        for agent in agentManager.agents {
            guard let repo = agent.repo else { continue }
            repos.append(repo.kind == .main ? repo.path : (repo.parentPath ?? repo.path))
        }
        let busy = Set(agentManager.agents.filter(\.isRunning).map(\.workingDirectory))
        WorktreeJanitor.run(repos: repos, busy: busy) { [weak self] summary in
            guard let self else { return }
            log.notice("\(summary, privacy: .public)")
            self.alerts.push(RadarAlert(label: "HUB", title: summary, text: "", actions: [], autoClose: 8), on: self.radar.screen ?? self.screen)
        }
    }

    // MARK: Le panneau des projets (Hub/ProjectsPanel.swift)

    func setUpProjects() {
        projectsPanel.connect(agents: agentManager, hub: hub, ci: radar.ci)
        projectsPanel.screen = { [weak self] in self?.radar.screen ?? self?.screen }
        projectsPanel.model.root = { [weak self] in self?.settings.projectsRoot ?? "~/Project" }
        projectsPanel.model.workspacesDirectory = { [weak self] in self?.settings.workspacesDirectory ?? "~/Project/Workspaces" }
        projectsPanel.actions = ProjectActions(
            openInVSCode: { [weak self] project in self?.openInVSCode(project) },
            newDiscussion: { [weak self] project in self?.newDiscussion(in: project) },
            openAgent: { [weak self] agent in self?.openProgress(agent) },
            trash: { [weak self] project in self?.confirmTrash(project) },
            toggleExpanded: { [weak self] in self?.projectsPanel.toggleExpanded() },
            hide: { [weak self] in self?.projectsPanel.hide() },
            settings: { [weak self] in self?.showSettings(tab: .capri) })
        radar.onProjects = { [weak self] in self?.projectsPanel.toggle() }
        // ⌃⌥P (si une autre app l'a déjà, macOS refuse : on ne l'écrase pas).
        projectsHotKey = HotKey(keyCode: kVK_ANSI_P, modifiers: controlKey | optionKey, name: "⌃⌥P") { [weak self] in
            self?.projectsPanel.toggle()
        }
    }

    /// « Ouvrir dans VS Code » : le .code-workspace dans VS Code (qui ramène la fenêtre si elle est déjà ouverte).
    func openInVSCode(_ project: CapriProject) {
        let configuration = NSWorkspace.OpenConfiguration()
        if let vscode = WindowWatcher.bundleIDs.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
            NSWorkspace.shared.open([project.file], withApplicationAt: vscode, configuration: configuration)
        } else {
            NSWorkspace.shared.open(project.file)
        }
        log.notice("Projet ouvert dans VS Code : \(project.name, privacy: .public)")
    }

    /// « Nouvelle discussion » : un brouillon dans le panneau de droite, dans le dépôt principal,
    /// avec les autres dépôts du projet en --add-dir.
    func newDiscussion(in project: CapriProject) {
        guard let main = projectsPanel.model.mainRepo(of: project) else { return }
        let model = LauncherModel(folder: main, repo: Git.info(for: main), options: settings.agentOptions, models: claudeModels, busyWarning: nil)
        model.projectName = project.name
        model.projectFile = project.id
        model.extraDirectories = project.extraDirectories(main: main)
        sidePanel.openDraft(model)
    }

    /// Supprimer un projet : on dit exactement ce qui part (le fichier) et ce qui reste (les dépôts).
    func confirmTrash(_ project: CapriProject) {
        let alert = NSAlert()
        alert.messageText = "Supprimer le projet « \(project.name) » ?"
        alert.informativeText = "Le fichier \((project.file.path as NSString).abbreviatingWithTildeInPath) va à la Corbeille (récupérable). "
            + "Les \(project.folders.count) dépôt(s) et leurs fichiers ne sont pas touchés."
        alert.addButton(withTitle: "Mettre à la Corbeille")
        alert.addButton(withTitle: "Annuler")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        projectsPanel.model.trash(project)
    }
}
