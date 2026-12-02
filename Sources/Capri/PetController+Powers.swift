import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Pouvoirs : les outils de Capri, le serveur local (socket) qui les expose et les commandes de test.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Pouvoirs

    func setUpPowers() {
        registry.register(AppTools.all(registry: registry, settings: { [unowned self] in self.settings },
                                       saveDecision: { [weak self] name, decision in
                                           self?.settings.shortcutDecisions[name] = decision
                                           self?.settings.save()
                                       }))
        registry.register(FileTools.all(settings: { [unowned self] in self.settings }))
        registry.register(BrowserTools.all(browser: browser))
        registry.register(CalendarTools.all(calendar: calendar) { [weak self] in
            // L'agenda vient de changer (ou l'accès vient d'être accordé) : on surveille.
            self?.watcher.start()
            self?.watcher.refresh()
        })
        registry.register(GoogleTools.all(api: googleAPI,
                                          notesDocument: { [unowned self] in self.settings.notesDocumentID },
                                          saveNotesDocument: { [weak self] id in
                                              self?.settings.notesDocumentID = id
                                              self?.settings.save()
                                          }))
        // Le portier des connecteurs claude.ai (appelé par Claude Code via --permission-prompt-tool).
        registry.register([ConnectorGate.tool(registry: registry, settings: { [unowned self] in self.settings },
                                              remember: { [weak self] name in
                                                  guard let self, !self.settings.connectorAlways.contains(name) else { return }
                                                  self.settings.connectorAlways.append(name)
                                                  self.settings.save()
                                              },
                                              rememberDev: { [weak self] key in
                                                  guard let self, !self.settings.devAlways.contains(key) else { return }
                                                  self.settings.devAlways.append(key)
                                                  self.settings.save()
                                              })])
        browser.model.searchURL = { [unowned self] in self.settings.searchURL }
        calendar.saveCalendarID = { [weak self] id in
            self?.settings.reminderCalendarID = id
            self?.settings.save()
        }
        watcher.onNotify = { [weak self] in self?.enqueue($0) }
        watcher.start()   // seulement si l'accès à l'agenda est déjà accordé

        // La socket par laquelle le relais MCP (et le mode --selftest) parlent à l'app.
        toolServer = ToolSocketServer { [weak self] request, send in
            await self?.handleSocket(request, send: send)
        }
        toolServer?.start()
    }

    /// Une demande arrive sur la socket.
    func handleSocket(_ request: [String: Any], send: @escaping ([String: Any]) -> Void) async {
        switch request["op"] as? String {
        case "list":
            send(["tools": registry.definitions])
        case "call":
            let name = request["name"] as? String ?? ""
            let result = await registry.call(name, arguments: request["arguments"] as? [String: Any] ?? [:])
            send(["text": result.text, "isError": result.isError])
        case "chat":
            await runSelfTest(messages: request["messages"] as? [String] ?? [],
                              answers: request["answers"] as? [String], send: send)
        case "google-test-cleanup":
            send(await googleTestCleanup())
        case "debug-drop":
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
        case "debug-approve":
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
        case "debug-listen":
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
        case "debug-pose":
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
        case "debug-hit":
            // Test : le point (en points, origine en bas à gauche de la fenêtre) est-il sur Capri ?
            let x = request["x"] as? Double ?? 0, y = request["y"] as? Double ?? 0
            send(["hit": scene.isOpaque(at: CGPoint(x: x, y: y))])
        case "debug-snapshot":
            // Test : enregistre l'image actuelle de la fenêtre de Capri en PNG.
            guard let path = request["path"] as? String, let image = view.texture(from: scene)?.cgImage() else { send(["ok": false]); return }
            let rep = NSBitmapImageRep(cgImage: image)
            let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
            send(["ok": ok, "skin": library.skin.rawValue, "pose": scene.currentPose.rawValue, "clip": scene.currentClip3D ?? "-"])
        case "debug-agents":
            // Avant une relance de Capri : y a-t-il un agent au travail ?
            send(["agents": agentManager.agents.map { "\($0.title) [\($0.light)] \($0.isRunning ? "programme ouvert" : "fermé") \($0.folder)" },
                  "busy": !agentManager.running.isEmpty])
        case "debug-agent-launch":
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
        case "debug-agent":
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
        case "debug-agent-answer":
            guard let id = request["id"] as? String, let agent = agentManager.agent(id: id), let pending = agent.pendingPermission else { send(["ok": false]); return }
            // Le choix est désigné par son numéro (0 = Oui, 1 = la suggestion du CLI…) ou par son texte.
            let choice = (request["index"] as? Int).flatMap { $0 < pending.choices.count ? pending.choices[$0] : nil }
                ?? request["choice"] as? String ?? "Oui"
            agent.answer(pending.id, with: choice, message: request["message"] as? String)
            send(["ok": true, "choice": choice])
        case "debug-agent-send":
            guard let id = request["id"] as? String, let agent = agentManager.agent(id: id), let prompt = request["prompt"] as? String else { send(["ok": false]); return }
            agentManager.send(prompt, to: agent)
            send(["ok": true])
        case "debug-agent-questions":
            // Test : répondre aux questions de Claude ({"answers": {"question": "réponse"}}, ou "skip": true).
            guard let id = request["id"] as? String, let agent = agentManager.agent(id: id),
                  let pending = agent.pendingPermission, pending.kind == .question else { send(["ok": false]); return }
            agent.answerQuestions(pending.id, answers: request["skip"] as? Bool == true ? nil : request["answers"] as? [String: String] ?? [:])
            send(["ok": true])
        case "debug-agent-plan":
            // Test : décider d'un plan (index 0 = modifs auto, 1 = valider chaque modif, 2 = continuer à planifier).
            guard let id = request["id"] as? String, let agent = agentManager.agent(id: id),
                  let pending = agent.pendingPermission, pending.kind == .plan else { send(["ok": false]); return }
            let index = min(max(request["index"] as? Int ?? 0, 0), 2)
            agent.answerPlan(pending.id, choice: AgentGate.planChoices[index], feedback: request["feedback"] as? String)
            send(["ok": true, "choice": AgentGate.planChoices[index]])
        case "debug-agent-copy":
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
        case "debug-agent-stop":
            guard let id = request["id"] as? String, let agent = agentManager.agent(id: id) else { send(["ok": false]); return }
            agent.stop()
            send(["ok": true])
        case "debug-agent-remove":
            guard let id = request["id"] as? String, let agent = agentManager.agent(id: id) else { send(["ok": false]); return }
            sidePanel.remove(agent: agent)
            agentManager.remove(agent)
            send(["ok": true])
        case "debug-side":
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
        case "debug-open-external":
            // Test : ouvrir une session externe dans le panneau, comme un clic dans l'encart.
            guard let id = request["session"] as? String, let session = agentManager.externals.first(where: { $0.sessionID == id }) else {
                send(["ok": false]); return
            }
            openExternal(session)
            send(["ok": sidePanel.isVisible])
        case "debug-side-snapshot":
            send(["ok": sidePanel.snapshot(to: request["path"] as? String ?? "/tmp/capri-side.png"), "info": sidePanel.debugInfo])
        case "debug-open-launcher":
            guard let folder = request["folder"] as? String, let repo = Git.info(for: folder) else { send(["ok": false]); return }
            openLauncher(for: repo)
            send(["ok": sidePanel.isVisible])
        case "debug-side-keys":
            // Test : vraies touches dans le dernier champ du panneau (Entrée = ligne, ⌘↩ = envoyer).
            let agentsBefore = agentManager.agents.count
            let typed = sidePanel.typeForTest()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            send(["typed": typed ?? "(aucun champ)", "agentsBefore": agentsBefore, "agentsAfter": agentManager.agents.count,
                  "tabs": sidePanel.model.tabs.map(\.id)])
        case "debug-side-expand":
            // Test : basculer agrandi / à droite (même chemin que le bouton), ou Échap ("escape": true).
            if request["escape"] as? Bool == true { sidePanel.escapeForTest() } else { sidePanel.toggleExpanded() }
            try? await Task.sleep(nanoseconds: 600_000_000)
            send(["expanded": sidePanel.model.expanded, "visible": sidePanel.isVisible, "frame": NSStringFromRect(sidePanel.frame),
                  "screen": radar.screen.map { NSStringFromRect($0.visibleFrame) } ?? "?", "info": sidePanel.debugInfo])
        case "debug-side-hide":
            sidePanel.hide()
            send(["ok": true])
        case "debug-alert":
            // Test : une fausse alerte d'agenda (rien n'est créé dans ton agenda), par le vrai chemin.
            let minutes = request["minutes"] as? Double ?? 5
            let fake = EventNotification(key: "test-\(UUID().uuidString)", eventID: nil,
                                         title: request["title"] as? String ?? "Test du radar",
                                         start: Date().addingTimeInterval(minutes * 60), location: nil, notes: nil,
                                         isAllDay: false, isCapriReminder: false)
            enqueue(fake)
            send(["ok": true, "radar": radarMode, "alerts": alerts.all.map(\.title)])
        case "debug-alerts":
            // Test : les alertes affichées ou en attente, et le dernier événement de hook reçu.
            send(["alerts": alerts.all.map { ["label": $0.label, "title": $0.title, "text": $0.text] },
                  "lastHook": sessionAlerts.lastEvent, "radar": radarMode, "petVisible": panel.isVisible,
                  "paused": view.isPaused, "hooksInstalled": ClaudeHooks.isInstalled])
        case "debug-dismiss-alerts":
            for alert in alerts.all { alerts.dismiss(alert.id) }
            send(["ok": true])
        case "debug-state":
            send(["state": String(describing: machine.state), "feet": [feet.x, feet.y],
                  "window": NSStringFromRect(panel.frame), "screen": panel.screen?.localizedName ?? "?",
                  "paused": view.isPaused])
        default:
            send(["error": "opération inconnue"])
        }
    }

    /// Le mode --selftest : une conversation à part (invisible), avec tous les pouvoirs,
    /// dont on renvoie le déroulé au Terminal. Capri s'anime quand même à l'écran.
    func runSelfTest(messages: [String], answers: [String]?, send: @escaping ([String: Any]) -> Void) async {
        // Le même type de cerveau que la bulle (Claude ou Ollama), mais une conversation à part.
        let brain: ChatBrain
        if activeBrain is OllamaBrain {
            let local = OllamaBrain { [unowned self] in self.settings }
            local.onModelSwitched = { [weak self] model in self?.setOllamaModel(model) }
            brain = local
        } else {
            let claude = ClaudeBrain { [unowned self] in self.settings }
            claude.isToolRunning = { [weak self] in (self?.registry.activeCalls ?? 0) > 0 }
            brain = claude
        }
        let model = ChatModel { brain }
        model.registry = registry
        // Les demandes d'autorisation reçoivent ces réponses dans l'ordre (sinon : refus).
        model.scriptedAnswers = answers ?? []
        model.onThinking = { [weak self] in self?.machine.startThinking() }
        model.onReplyEnded = { [weak self] in self?.machine.replyEnded() }
        for message in messages {
            let before = model.messages.count
            let start = Date()
            var firstWords: TimeInterval?
            var mood = "aucune"
            model.onMood = { [weak self] m in
                if firstWords == nil { firstWords = Date().timeIntervalSince(start) }
                mood = m.rawValue
                self?.machine.emote(m.pose)
            }
            model.input = message
            model.send()
            await model.task?.value
            let lines = model.messages.dropFirst(before + 1).map { m -> String in
                switch m.role {
                case .capri: return m.text
                case .action: return "  [action] " + m.text
                case .error: return "  [erreur] " + m.text + " — " + (m.detail ?? "")
                case .notice: return "  [question] " + m.text
                case .user: return "» " + m.text
                }
            }
            send(["message": message, "mood": mood, "lines": lines,
                  "firstWords": firstWords ?? -1, "total": Date().timeIntervalSince(start)])
        }
    }

    /// Pour les tests seulement : efface ce qui est marqué « [TEST CAPRI] » côté Google.
    /// Le Carnet n'est supprimé que s'il ne contient QUE des notes de test.
    func googleTestCleanup() async -> [String: Any] {
        var report: [String: Any] = [:]
        do {
            let json = try await googleAPI.request("GET", "\(GoogleTools.tasksBase)?showCompleted=true&showHidden=true&maxResults=100")
            var deleted = 0
            for task in json["items"] as? [[String: Any]] ?? [] where (task["title"] as? String ?? "").contains("[TEST CAPRI]") {
                guard let id = task["id"] as? String else { continue }
                _ = try await googleAPI.request("DELETE", "\(GoogleTools.tasksBase)/\(id)")
                deleted += 1
            }
            report["tâches supprimées"] = deleted
            if let id = settings.notesDocumentID {
                let document = try await googleAPI.request("GET", "https://docs.googleapis.com/v1/documents/\(id)")
                let entries = GoogleFormat.entries(in: GoogleFormat.documentText(document))
                if entries.allSatisfy({ $0.contains("[TEST CAPRI]") }) {
                    _ = try await googleAPI.request("DELETE", "https://www.googleapis.com/drive/v3/files/\(id)")
                    settings.notesDocumentID = nil
                    settings.save()
                    report["carnet"] = "supprimé (\(entries.count) note(s) de test)"
                } else {
                    report["carnet"] = "gardé : il contient de vraies notes"
                }
            }
        } catch {
            report["erreur"] = error.localizedDescription
        }
        return report
    }
}
