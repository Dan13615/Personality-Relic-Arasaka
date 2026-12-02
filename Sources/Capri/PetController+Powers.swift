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
        registry.register(MemoryTools.all())   // « retiens que… » (Chat/Memory.swift)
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
    /// Une requête arrive sur le socket local (outils MCP de Capri, ou commandes de test).
    /// On regarde son « op » et on appelle la petite fonction correspondante dans la table
    /// `socketCommands` (voir PetController+SocketCommands.swift).
    func handleSocket(_ request: [String: Any], send: @escaping ([String: Any]) -> Void) async {
        guard let op = request["op"] as? String, let command = Self.socketCommands[op] else {
            send(["error": "opération inconnue"])
            return
        }
        await command(self, request, send)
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
