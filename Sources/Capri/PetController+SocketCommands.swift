import AppKit
import Combine
import AVFoundation
import SpriteKit
import os

// Les commandes du socket local, une petite fonction par commande.
//
// Avant, `handleSocket` était un énorme `switch` d'environ 30 cas. Maintenant c'est une TABLE :
// un dictionnaire « nom de la commande → fonction à appeler ». Avantages :
// - chaque commande se lit (et se teste) seule ;
// - ajouter une commande = écrire une fonction + une ligne dans la table ;
// - la liste complète des commandes se voit d'un coup d'œil, tout en haut.
//
// Les commandes « debug-… » servent aux autotests et aux scripts de vérification.

/// Ce que reçoit une commande (le JSON décodé) et de quoi répondre.
typealias SocketRequest = [String: Any]
typealias SocketReply = ([String: Any]) -> Void
/// Une commande : elle reçoit Capri (le contrôleur), la requête et la fonction de réponse.
/// `@MainActor` : elles touchent à l'interface, donc tournent sur le fil principal.
typealias SocketCommand = @MainActor (PetController, SocketRequest, @escaping SocketReply) async -> Void

extension PetController {
    /// La table des commandes. `$0` = Capri, `$1` = la requête, `$2` = la réponse.
    static let socketCommands: [String: SocketCommand] = [
        "list": { await $0.commandList($1, $2) },
        "call": { await $0.commandCall($1, $2) },
        "chat": { await $0.commandChat($1, $2) },
        "google-test-cleanup": { await $0.commandGoogleTestCleanup($1, $2) },
        "debug-drop": { await $0.commandDebugDrop($1, $2) },
        "debug-approve": { await $0.commandDebugApprove($1, $2) },
        "debug-listen": { await $0.commandDebugListen($1, $2) },
        "debug-pose": { await $0.commandDebugPose($1, $2) },
        "debug-hit": { await $0.commandDebugHit($1, $2) },
        "debug-snapshot": { await $0.commandDebugSnapshot($1, $2) },
        "debug-agents": { await $0.commandDebugAgents($1, $2) },
        "debug-agent-launch": { await $0.commandDebugAgentLaunch($1, $2) },
        "debug-agent": { await $0.commandDebugAgent($1, $2) },
        "debug-agent-answer": { await $0.commandDebugAgentAnswer($1, $2) },
        "debug-agent-send": { await $0.commandDebugAgentSend($1, $2) },
        "debug-agent-questions": { await $0.commandDebugAgentQuestions($1, $2) },
        "debug-agent-plan": { await $0.commandDebugAgentPlan($1, $2) },
        "debug-agent-copy": { await $0.commandDebugAgentCopy($1, $2) },
        "debug-agent-stop": { await $0.commandDebugAgentStop($1, $2) },
        "debug-agent-remove": { await $0.commandDebugAgentRemove($1, $2) },
        "debug-side": { await $0.commandDebugSide($1, $2) },
        "debug-open-external": { await $0.commandDebugOpenExternal($1, $2) },
        "debug-side-snapshot": { await $0.commandDebugSideSnapshot($1, $2) },
        "debug-open-launcher": { await $0.commandDebugOpenLauncher($1, $2) },
        "debug-side-keys": { await $0.commandDebugSideKeys($1, $2) },
        "debug-side-expand": { await $0.commandDebugSideExpand($1, $2) },
        "debug-side-hide": { await $0.commandDebugSideHide($1, $2) },
        "debug-alert": { await $0.commandDebugAlert($1, $2) },
        "debug-alerts": { await $0.commandDebugAlerts($1, $2) },
        "debug-dismiss-alerts": { await $0.commandDebugDismissAlerts($1, $2) },
        "debug-state": { await $0.commandDebugState($1, $2) },
        "debug-hub": { await $0.commandDebugHub($1, $2) },
    ]

    func commandList(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        send(["tools": registry.definitions])
    }

    func commandCall(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        let name = request["name"] as? String ?? ""
        let result = await registry.call(name, arguments: request["arguments"] as? [String: Any] ?? [:])
        send(["text": result.text, "isError": result.isError])
    }

    func commandChat(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        await runSelfTest(messages: request["messages"] as? [String] ?? [],
                          answers: request["answers"] as? [String], send: send)
    }

    func commandGoogleTestCleanup(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        send(await googleTestCleanup())
    }

    func commandDebugDrop(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : la lâcher en l'air à un endroit précis (pour vérifier les passages d'un écran à l'autre).
        guard !isDragging, let x = request["x"] as? Double, let y = request["y"] as? Double else { send(["ok": false]); return }
        if currentNotification != nil { dismissNotification(reason: "test") }
        feet = CGPoint(x: x, y: y)
        velocity = .zero
        silentLanding = true
        machine.dragBegan()
        moveWindow()
        machine.dragEnded()
        send(["ok": true])
    }

    func commandDebugApprove(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : la décision du portier de dev, avec une fausse bulle qui note les choix et répond.
        let tool = request["tool"] as? String ?? "Bash"
        let input = request["input"] as? [String: Any] ?? [:]
        let answer = request["answer"] as? String ?? "Refuser"
        var offered: [String] = []
        var asked = ""
        let result = await DevGate.decide(tool: tool, input: input, always: settings.devAlways,
                                          ask: { question, choices in asked = question; offered = choices; return answer },
                                          remember: { _ in })
        send(["allow": result.allow, "line": result.line, "question": asked, "choices": offered])
    }

    func commandDebugListen(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : écoute le vrai micro quelques secondes (sans rien envoyer) et dit ce qui est arrivé.
        let seconds = request["seconds"] as? Double ?? 6
        let probe = SpeechIn()
        probe.silence = 1000   // pas d'envoi automatique pendant le test
        if let path = request["record"] as? String { probe.recordURL = URL(fileURLWithPath: path) }
        var transcript = ""
        var problem = ""
        probe.onTranscript = { transcript = $0 }
        probe.onProblem = { p in
            switch p {
            case .modelMissing: problem = "modèle absent"
            case .micDenied: problem = "micro refusé"
            case .unclear: problem = "son sans mots"
        case .failed(let detail): problem = detail
            }
        }
        await probe.start()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        let listening = probe.isListening
        probe.stop(send: false)
        try? await Task.sleep(nanoseconds: 500_000_000)
        send(["micAuthorization": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
              "listening": listening, "format": probe.micDescription,
              "buffers": probe.stats.buffers, "frames": probe.stats.frames, "peak": probe.stats.peak,
              "transcript": transcript, "problem": problem])
    }

    func commandDebugPose(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : afficher une pose tout de suite (pour vérifier les clips 3D), ex. {"op":"debug-pose","pose":"peek"}.
        guard let raw = request["pose"] as? String, let pose = Pose(rawValue: raw) else { send(["ok": false]); return }
        sleepRenderingPaused = false   // si elle dort, l'affichage est en pause : on le relance
        updateRendering()
        // "hold": 5 → elle garde cette pose 5 s, sans changer d'activité (le temps d'une capture).
        // Si elle dort, on impose une pause de 5 s : à la fin, elle se rendort (et l'affichage se remet en pause).
        if let hold = request["hold"] as? Double ?? (machine.state == .sleeping ? 5 : nil) {
            debugHoldUntil = CACurrentMediaTime() + max(0, min(hold, 600))
        }
        scene.show(pose, facingRight: request["right"] as? Bool ?? facingRight, glitch: false)
        send(["ok": true])
    }

    func commandDebugHit(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : le point (en points, origine en bas à gauche de la fenêtre) est-il sur Capri ?
        let x = request["x"] as? Double ?? 0, y = request["y"] as? Double ?? 0
        send(["hit": scene.isOpaque(at: CGPoint(x: x, y: y))])
    }

    func commandDebugSnapshot(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : enregistre l'image actuelle de la fenêtre de Capri en PNG.
        guard let path = request["path"] as? String, let image = view.texture(from: scene)?.cgImage() else { send(["ok": false]); return }
        let rep = NSBitmapImageRep(cgImage: image)
        let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
        send(["ok": ok, "skin": library.skin.rawValue, "pose": scene.currentPose.rawValue, "clip": scene.currentClip3D ?? "-"])
    }

    func commandDebugAgents(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Avant une relance de Capri : y a-t-il un agent au travail ?
        send(["agents": agentManager.agents.map { "\($0.title) [\($0.light)] \($0.isRunning ? "programme ouvert" : "fermé") \($0.folder)" },
              "busy": !agentManager.running.isEmpty])
    }

    func commandDebugAgentLaunch(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : lancer un agent dans un dossier (à utiliser dans un dépôt jetable).
        guard let folder = request["folder"] as? String, let prompt = request["prompt"] as? String else { send(["ok": false]); return }
        var options = AgentOptions()
        options.mode = request["mode"] as? String ?? ""
        options.model = request["model"] as? String ?? ""
        options.newWorktree = request["worktree"] as? Bool ?? false
        let repo = Git.info(for: folder)
        let agent = agentManager.launch(folder: folder, repo: repo, options: options, prompt: prompt)
        if request["open"] as? Bool == true, let agent { openProgress(agent) }
        send(["ok": agent != nil, "id": agent?.id.uuidString ?? ""])
    }

    func commandDebugAgent(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id) else { send(["ok": false]); return }
        send(["light": String(describing: agent.light), "title": agent.title, "session": agent.sessionID ?? "",
              "running": agent.isRunning, "cwd": agent.workingDirectory,
              "pending": agent.pendingPermission.map { ["id": $0.id, "text": $0.text, "detail": $0.detail, "choices": $0.choices,
                                                       "questions": $0.questions.map { q in ["question": q.question, "options": q.options.map(\.label), "multi": q.multiSelect] }] } ?? [:],
              "tasks": agent.tasks.map { "\($0.status): \($0.subject)" },
              "entries": agent.entries.map { e -> String in
                  switch e.kind {
                  case .tool: return "[\(e.state)] \(e.tool) \(e.target) +\(e.added) -\(e.removed)"
                  case .permission: return "permission: \(e.text) → \(e.answer ?? "en attente")"
                  default: return "\(e.kind): " + String(e.text.prefix(120))
                  }
              },
              "viewed": agent.isViewed, "alerts": alerts.all.map(\.title)])
    }

    func commandDebugAgentAnswer(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id), let pending = agent.pendingPermission else { send(["ok": false]); return }
        // Le choix est désigné par son numéro (0 = Oui, 1 = la suggestion du CLI…) ou par son texte.
        let choice = (request["index"] as? Int).flatMap { $0 < pending.choices.count ? pending.choices[$0] : nil }
            ?? request["choice"] as? String ?? "Oui"
        agent.answer(pending.id, with: choice, message: request["message"] as? String)
        send(["ok": true, "choice": choice])
    }

    func commandDebugAgentSend(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id), let prompt = request["prompt"] as? String else { send(["ok": false]); return }
        agentManager.send(prompt, to: agent)
        send(["ok": true])
    }

    func commandDebugAgentQuestions(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : répondre aux questions de Claude ({"answers": {"question": "réponse"}}, ou "skip": true).
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id),
              let pending = agent.pendingPermission, pending.kind == .question else { send(["ok": false]); return }
        agent.answerQuestions(pending.id, answers: request["skip"] as? Bool == true ? nil : request["answers"] as? [String: String] ?? [:])
        send(["ok": true])
    }

    func commandDebugAgentPlan(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : décider d'un plan (index 0 = modifs auto, 1 = valider chaque modif, 2 = continuer à planifier).
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id),
              let pending = agent.pendingPermission, pending.kind == .plan else { send(["ok": false]); return }
        let index = min(max(request["index"] as? Int ?? 0, 0), 2)
        agent.answerPlan(pending.id, choice: AgentGate.planChoices[index], feedback: request["feedback"] as? String)
        send(["ok": true, "choice": AgentGate.planChoices[index]])
    }

    func commandDebugAgentCopy(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : « Copier la réponse » du dernier tour, dans un presse-papiers PRIVÉ (nommé),
        // pour ne jamais écraser ce que Daniil a copié.
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id),
              let result = agent.entries.last(where: { $0.kind == .result }),
              let final = AgentProgressView.finalAnswer(in: agent.entries, before: result.id) else { send(["ok": false]); return }
        let previous = Clipboard.pasteboard
        let board = NSPasteboard(name: NSPasteboard.Name(request["pasteboard"] as? String ?? "com.dan13615.capri.test"))
        Clipboard.pasteboard = board
        Clipboard.copy(MarkdownText.clean(final))
        Clipboard.pasteboard = previous
        send(["ok": true, "copied": board.string(forType: .string) ?? ""])
    }

    func commandDebugAgentStop(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id) else { send(["ok": false]); return }
        agent.stop()
        send(["ok": true])
    }

    func commandDebugAgentRemove(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        guard let id = request["id"] as? String, let agent = agentManager.agent(id: id) else { send(["ok": false]); return }
        sidePanel.remove(agent: agent)
        agentManager.remove(agent)
        send(["ok": true])
    }

    func commandDebugSide(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : l'état du panneau de droite (onglets, cadre, écran).
        send(["visible": sidePanel.isVisible, "frame": NSStringFromRect(sidePanel.frame),
              "screen": radar.screen?.localizedName ?? "?", "strip": radar.screen.map { NSStringFromRect($0.visibleFrame) } ?? "?",
              "tabs": sidePanel.model.tabs.map { tab -> String in
                  switch tab {
                  case .agent(let a): return "\(a.isExternal ? "externe" : "agent"): \(a.title) [\(a.light)] \(a.entries.count) lignes"
                  case .draft(let d): return "brouillon: \(d.folder)"
                  }
              },
              "externals": agentManager.externals.map { "\($0.name) \($0.status) \($0.sessionID)" }])
    }

    func commandDebugOpenExternal(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : ouvrir une session externe dans le panneau, comme un clic dans l'encart.
        guard let id = request["session"] as? String, let session = agentManager.externals.first(where: { $0.sessionID == id }) else {
            send(["ok": false]); return
        }
        openExternal(session)
        send(["ok": sidePanel.isVisible])
    }

    func commandDebugSideSnapshot(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        send(["ok": sidePanel.snapshot(to: request["path"] as? String ?? "/tmp/capri-side.png"), "info": sidePanel.debugInfo])
    }

    func commandDebugOpenLauncher(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        guard let folder = request["folder"] as? String, let repo = Git.info(for: folder) else { send(["ok": false]); return }
        openLauncher(for: repo)
        send(["ok": sidePanel.isVisible])
    }

    func commandDebugSideKeys(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : vraies touches dans le dernier champ du panneau (Entrée = ligne, ⌘↩ = envoyer).
        let agentsBefore = agentManager.agents.count
        let typed = sidePanel.typeForTest()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        send(["typed": typed ?? "(aucun champ)", "agentsBefore": agentsBefore, "agentsAfter": agentManager.agents.count,
              "tabs": sidePanel.model.tabs.map(\.id)])
    }

    func commandDebugSideExpand(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : basculer agrandi / à droite (même chemin que le bouton), ou Échap ("escape": true).
        if request["escape"] as? Bool == true { sidePanel.escapeForTest() } else { sidePanel.toggleExpanded() }
        try? await Task.sleep(nanoseconds: 600_000_000)
        send(["expanded": sidePanel.model.expanded, "visible": sidePanel.isVisible, "frame": NSStringFromRect(sidePanel.frame),
              "screen": radar.screen.map { NSStringFromRect($0.visibleFrame) } ?? "?", "info": sidePanel.debugInfo])
    }

    func commandDebugSideHide(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        sidePanel.hide()
        send(["ok": true])
    }

    func commandDebugAlert(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : une fausse alerte d'agenda (rien n'est créé dans ton agenda), par le vrai chemin.
        let minutes = request["minutes"] as? Double ?? 5
        let fake = EventNotification(key: "test-\(UUID().uuidString)", eventID: nil,
                                     title: request["title"] as? String ?? "Test du radar",
                                     start: Date().addingTimeInterval(minutes * 60), location: nil, notes: nil,
                                     isAllDay: false, isCapriReminder: false)
        enqueue(fake)
        send(["ok": true, "radar": radarMode, "alerts": alerts.all.map(\.title)])
    }

    func commandDebugAlerts(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        // Test : les alertes affichées ou en attente, et le dernier événement de hook reçu.
        send(["alerts": alerts.all.map { ["label": $0.label, "title": $0.title, "text": $0.text] },
              "lastHook": sessionAlerts.lastEvent, "radar": radarMode, "petVisible": panel.isVisible,
              "paused": view.isPaused, "hooksInstalled": ClaudeHooks.isInstalled])
    }

    func commandDebugDismissAlerts(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        for alert in alerts.all { alerts.dismiss(alert.id) }
        send(["ok": true])
    }

    func commandDebugState(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        send(["state": String(describing: machine.state), "feet": [feet.x, feet.y],
              "window": NSStringFromRect(panel.frame), "screen": panel.screen?.localizedName ?? "?",
              "paused": view.isPaused])
    }

    /// Test : ce que voit le radar (autorisation, fenêtres VS Code, dépôts par fenêtre).
    func commandDebugHub(_ request: SocketRequest, _ send: @escaping SocketReply) async {
        send(["trusted": hub.trusted, "rawWindows": hub.windows.map { "\($0.title) folders=\($0.folders) focused=\($0.isFocused) frame=\(NSStringFromRect($0.axFrame))" },
              "screens": hub.screens.map { screen in screen.windows.map { "\($0.window.title) → \($0.groups.map(\.main.name))" } },
              "front": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?",
              "probe": WindowWatcher.probe()])
    }
}
