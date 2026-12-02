import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// La bulle de discussion : ouverture, voix (entendre/parler), cerveau choisi (Claude ou Ollama) et ses réglages.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Discussion

    func setUpChat() {
        chat.model.onThinking = { [weak self] in self?.machine.startThinking() }
        chat.model.onMood = { [weak self] mood in self?.machine.emote(mood.pose) }
        chat.model.onReplyEnded = { [weak self] in
            self?.machine.replyEnded()
            self?.replyEndedWhileClosed()
        }
        // Mode radar : une carte d'autorisation attend ta réponse → la bulle s'ouvre sous le bandeau.
        chat.model.onNeedsAnswer = { [weak self] in
            guard let self, self.radarMode, !self.chat.isOpen else { return }
            self.toggleChat()
        }
        chat.model.registry = registry
        // Sa voix : la synthèse vocale, branchée sur la vraie bulle seulement.
        let speaker = SpeechOut()
        speaker.voiceID = { [unowned self] in self.settings.voiceID }
        chat.model.speaker = speaker
        chat.model.voiceOn = settings.voiceEnabled
        chat.model.onVoiceToggled = { [weak self] on in
            self?.settings.voiceEnabled = on
            self?.settings.save()
        }
        setUpListening()
        claudeBrain.isToolRunning = { [weak self] in (self?.registry.activeCalls ?? 0) > 0 }
        chat.onClose = { [weak self] in self?.machine.chatClosed() }
        hotKey = HotKey { [weak self] in self?.toggleChat() }
        installSelectionShortcut()
        refreshOllama()
        refreshClaudeModels()
    }

    /// Lui parler : reconnaissance vocale locale, bouton 🎙 de la bulle et raccourci ⌃⌥V maintenu.
    func setUpListening() {
        let listener = SpeechIn()
        chat.model.listener = listener
        listener.onListeningChanged = { [weak self] listening in
            self?.chat.model.isListening = listening
            if listening { self?.chat.model.speaker?.stop() }   // il parle : elle se tait, et on n'écoute pas sa voix
        }
        listener.onTranscript = { [weak self] text in self?.chat.model.input = text }
        listener.onFinished = { [weak self] text in
            self?.chat.model.input = text
            self?.chat.model.send()
        }
        listener.onProblem = { [weak self] problem in
            guard let self else { return }
            switch problem {
            case .modelMissing:
                self.chat.model.appendNotice(
                    "🎙 Pour m'écouter, il me faut le modèle de reconnaissance française. Il tourne entièrement sur ton Mac : aucun son ne sort. Téléchargement unique (quelques centaines de Mo).",
                    buttons: [ChatButton(title: "Télécharger le modèle français", isPrimary: true) { [weak self] in self?.installSpeechModel() }])
            case .micDenied:
                self.chat.model.appendNotice("🎙 Le micro est refusé. Autorise Capri dans Réglages Système → Confidentialité et sécurité → Micro.", buttons: [])
            case .unclear:
                self.chat.model.appendNotice("🎙 J'entends du son, mais pas de mots. Parle un peu plus fort ou plus près du Mac, ou monte le volume d'entrée : Réglages Système → Son → Entrée (vers 75 %).", buttons: [])
            case .failed(let detail):
                self.chat.model.appendNotice("🎙 Bzzt, je n'ai pas pu écouter : \(detail)", buttons: [])
            }
        }
        // Maintenir ⌃⌥V : ouvre la bulle si besoin et écoute ; relâcher envoie.
        talkHotKey = HotKey(keyCode: kVK_ANSI_V, modifiers: controlKey | optionKey, name: HotKey.talkDisplayName,
                            onPress: { [weak self] in
                                guard let self else { return }
                                if !self.chat.isOpen { self.toggleChat() }
                                if !listener.isListening { self.chat.model.toggleListening() }
                            },
                            onRelease: { listener.stop(send: true) })
    }

    func installSpeechModel() {
        chat.model.appendNotice("⏳ Téléchargement du modèle français…", buttons: [])
        Task { @MainActor in
            do {
                try await SpeechIn.installModel()
                chat.model.appendNotice("✅ Modèle installé ! Clique sur 🎙 (ou maintiens \(HotKey.talkDisplayName)) et parle-moi.", buttons: [])
            } catch {
                chat.model.appendNotice("⚠ Téléchargement impossible : \(error.localizedDescription)", buttons: [])
            }
        }
    }

    func toggleChat() { toggleChat(on: nil) }

    /// `screenID` : l'écran dont on a cliqué la pastille « Capri » (mode radar).
    func toggleChat(on screenID: CGDirectDisplayID?) {
        if chat.isOpen {
            chat.close()
            alerts.relayout()
        } else {
            speech.hide()
            machine.chatOpened()
            if radarMode, let (point, target) = radarChatAnchor(screenID) {
                chat.open(below: point, on: target)
                chatScreenID = target.displayID
                // La réponse est sous tes yeux : plus besoin de l'alerte « Capri a répondu ».
                for alert in alerts.all where alert.label == "réponse" { alerts.dismiss(alert.id) }
                alerts.relayout()
            } else {
                chat.open(near: spriteRect, on: screen)
            }
            // Cerveau local : on charge le modèle en mémoire dès l'ouverture, pour gagner du temps.
            if activeBrain is OllamaBrain, !settings.ollamaModel.isEmpty { OllamaBrain.preload(settings.ollamaModel) }
        }
    }

    func newConversation() {
        chat.model.newConversation()
    }

    /// Le cerveau utilisé : Ollama seulement s'il est choisi ET disponible, sinon Claude.
    var activeBrain: ChatBrain {
        // (Ollama doit répondre ET avoir au moins un modèle téléchargé.)
        settings.brain == "ollama" && !(ollamaModels ?? []).isEmpty ? ollamaBrain : claudeBrain
    }

    /// Menu « Modèle Claude » : s'applique dès le prochain message.
    /// Si l'effort choisi n'existe pas pour ce modèle, on revient à l'effort par défaut.
    func setClaudeModel(_ model: String) {
        settings.claudeModel = model
        let efforts = claudeModels.first { $0.value == model }?.efforts ?? []
        if !efforts.contains(settings.claudeEffort) { settings.claudeEffort = "" }
        settings.save()
        log.notice("Modèle Claude : \(model, privacy: .public)")
    }

    /// Menu « Voix » ("" = automatique).
    func setVoice(_ id: String) {
        settings.voiceID = id
        settings.save()
    }

    /// Menu « Effort » ("" = par défaut).
    func setClaudeEffort(_ effort: String) {
        settings.claudeEffort = effort
        settings.save()
    }

    /// Redemande la liste des modèles à `claude` (en arrière-plan).
    func refreshClaudeModels() {
        Task { @MainActor in
            if let models = await ClaudeCatalog.refresh(settings: settings), !models.isEmpty { claudeModels = models }
        }
    }

    /// Menu « Modèle Ollama » : s'applique dès le prochain message.
    func setOllamaModel(_ model: String) {
        settings.ollamaModel = model
        settings.save()
        log.notice("Modèle Ollama : \(model, privacy: .public)")
    }

    func setBrain(_ name: String) {
        settings.brain = name
        settings.save()
        chat.rebuildContent()
    }

    /// Vérifie en arrière-plan si Ollama tourne (pour le menu « Cerveau »).
    func refreshOllama() {
        Task { @MainActor in
            ollamaModels = await OllamaBrain.installedModels()
        }
    }

    /// Ouvre Persona/capri.md dans TextEdit.
    func editPersona() {
        guard let url = Persona.fileURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        if let textEdit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: configuration)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Texte sélectionné → Explique / Traduis / Corrige

    /// (Ré)installe le raccourci choisi dans les Réglages. Faux si macOS le refuse (déjà pris).
    @discardableResult
    func installSelectionShortcut() -> Bool {
        selectionHotKey?.unregister()
        selectionHotKey = nil
        let choice = SelectionShortcut(rawValue: settings.selectionShortcut) ?? .none
        guard let keyCode = choice.keyCode else { return true }
        let key = HotKey(keyCode: keyCode, modifiers: controlKey | optionKey, name: choice.label) { [weak self] in
            Task { @MainActor in await self?.assistSelection() }
        }
        selectionHotKey = key
        return key.isRegistered
    }

    func setSelectionShortcut(_ raw: String) {
        settings.selectionShortcut = raw
        settings.save()
        installSelectionShortcut()
    }

    /// Le raccourci a été pressé : on lit la sélection (maintenant seulement), puis la bulle propose les actions.
    func assistSelection() async {
        guard let text = await SelectionAssist.readSelection()?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            if !chat.isOpen { toggleChat() }
            chat.model.appendNotice("✂︎ Aucun texte sélectionné (ou Capri n'a pas l'autorisation d'Accessibilité, voir Réglages → Autorisations).", buttons: [])
            return
        }
        if !chat.isOpen { toggleChat() }
        let preview = text.count > 280 ? String(text.prefix(280)) + "…" : text
        let buttons = SelectionAssist.actions.enumerated().map { index, action in
            ChatButton(title: action.title, isPrimary: index == 0) { [weak self] in
                guard let self else { return }
                self.chat.model.input = SelectionAssist.prompt(instruction: action.instruction, text: text)
                self.chat.model.send()
            }
        }
        chat.model.appendNotice("✂︎ Texte sélectionné :\n« \(preview) »", buttons: buttons)
    }

    // MARK: Briefing du matin (voir Chat/Briefing.swift)

    /// Appelé régulièrement (battement de cœur) : lance le briefing s'il est dû et que tu es là.
    func checkBriefing() {
        let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0) ?? .mouseMoved)
        guard idleSeconds < 120, Briefing.isDue(settings: settings, lastDay: Briefing.lastDay) else { return }
        runBriefing()
    }

    func runBriefing() {
        let sessions = agentManager.agents.filter { $0.isRunning || $0.light == .working || $0.light == .waiting }
            .map { "\($0.title) (\($0.repo?.name ?? ($0.folder as NSString).lastPathComponent)) — \($0.light == .waiting ? "attend ta réponse" : "au travail")" }
            + agentManager.externals.filter { $0.status == "busy" || $0.status == "waiting" }.map { "\($0.name) — session \($0.kind)" }
        let prompt = Briefing.prompt(events: Briefing.todayEvents(calendar), sessions: sessions, includeMail: settings.briefingMail)
        if !chat.isOpen { toggleChat() }
        guard !chat.model.isAnswering else { return }   // elle répond déjà : on réessaiera au prochain tour
        Briefing.markDone()
        chat.model.input = prompt
        chat.model.send(display: "☀️ Briefing du matin")
        log.notice("Briefing du matin lancé")
    }

    func setBriefing(enabled: Bool? = nil, minutes: Int? = nil, mail: Bool? = nil) {
        if let enabled { settings.briefingEnabled = enabled }
        if let minutes { settings.briefingMinutes = min(max(minutes, 0), 24 * 60 - 1) }
        if let mail { settings.briefingMail = mail }
        settings.save()
    }
}
