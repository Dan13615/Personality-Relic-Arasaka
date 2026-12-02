import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

let log = Logger(subsystem: "com.dan13615.capri", category: "pet")

/// Le chef d'orchestre : il relie la machine à états (le « cerveau »), la scène (l'affichage)
/// et la fenêtre (la position à l'écran). Il gère aussi les déplacements et la souris.
@MainActor
final class PetController: NSObject, @preconcurrency SKSceneDelegate {
    // (@preconcurrency : SpriteKit appelle `update` sur le fil principal, mais son protocole ne le déclare pas.)
    let machine = BehaviorMachine()
    private let library: SpriteLibrary
    private let panel = PetPanel()
    private let view: PetView
    private let scene: PetScene
    private let mouseWatcher: MouseWatcher
    private let idleWatcher = IdleWatcher()

    // MARK: Discussion (étape 2)
    private(set) var settings = CapriSettings.load()
    private lazy var claudeBrain = ClaudeBrain { [unowned self] in self.settings }
    /// Les modèles Claude de ton compte, d'après ton programme `claude` (rafraîchis au démarrage).
    private(set) var claudeModels: [ClaudeModelInfo] = ClaudeCatalog.cached()
    private lazy var ollamaBrain: OllamaBrain = {
        let brain = OllamaBrain { [unowned self] in self.settings }
        // Modèle absent et un seul installé : on retient ce choix.
        brain.onModelSwitched = { [weak self] model in self?.setOllamaModel(model) }
        return brain
    }()
    /// Modèles Ollama installés, ou `nil` si Ollama ne répond pas (pas installé ou pas lancé).
    private(set) var ollamaModels: [String]?
    private(set) lazy var chat = ChatWindowController(model: ChatModel { [unowned self] in self.activeBrain },
                                                      brainName: { [unowned self] in self.activeBrain.displayName })
    private let speech = SpeechBubbleController()
    private var hotKey: HotKey?

    // MARK: Pouvoirs (étape 3)
    let registry = ToolRegistry()
    private(set) lazy var calendar = CalendarService { [unowned self] in self.settings }
    private lazy var watcher = EventWatcher(calendar: calendar)
    let browser = BrowserWindowController()
    let googleAuth = GoogleAuth()
    private lazy var googleAPI = GoogleAPI(auth: googleAuth)
    /// Vrai pendant la connexion à Google (le menu l'affiche).
    private(set) var isConnectingGoogle = false
    private var toolServer: ToolSocketServer?
    private let notificationWindow = NotificationWindowController()
    private var notificationQueue: [EventNotification] = []
    private var currentNotification: EventNotification?
    /// Vrai quand elle redescend après une notification : pas de « Aïe, bobo… » à l'atterrissage.
    private var silentLanding = false

    // MARK: Tour de contrôle (radar)
    /// Le hub rassemble fenêtres VS Code, verrous IDE et état git ; le radar l'affiche en haut des écrans.
    let hub = Hub()
    private(set) lazy var radar = RadarStripController(hub: hub, agents: agentManager)
    /// Les agents lancés depuis le radar (et les sessions Claude externes).
    private(set) lazy var agentManager = AgentManager { [unowned self] in self.settings }
    /// Le panneau des discussions, collé au bord droit de l'écran du bandeau.
    let sidePanel = SidePanelController()
    private var sidePanelSubscription: AnyCancellable?
    /// Les alertes qui descendent du bandeau (agenda, réponses, sessions Claude).
    let alerts = RadarAlertController()
    private lazy var sessionAlerts = ClaudeSessionAlerts(hub: hub, alerts: alerts)
    private var hookServer: HookSocketServer?
    /// L'écran où la bulle a été ouverte en mode radar.
    private var chatScreenID: CGDirectDisplayID?
    /// Mode radar : l'avatar est caché, le bandeau et ses alertes le remplacent.
    var radarMode: Bool { settings.radar }

    /// Fournit le menu (clic droit). C'est `CapriMenu` qui le construit.
    var menuProvider: (() -> NSMenu)?

    private(set) var size: PetSize = .saved

    // MARK: Position
    /// Les pieds de Capri, en coordonnées écran (origine en bas à gauche de l'écran principal).
    /// Tout le reste (la fenêtre, le sol…) est calculé à partir de ce point.
    private var feet = CGPoint.zero
    private var screen: NSScreen
    private var facingRight = true
    private var velocity = CGVector.zero
    private var floatTargetX: CGFloat?
    private var lastFrameTime: TimeInterval?
    /// Tests (debug-pose avec "hold") : jusqu'à quand la machine à états reste figée.
    private var debugHoldUntil: TimeInterval = 0

    // MARK: Souris
    private var isMouseDown = false
    private var isDragging = false
    private var pressPoint = CGPoint.zero
    private var grabOffset = CGVector.zero
    private var dragSamples: [(time: TimeInterval, point: CGPoint)] = []

    // MARK: Rendu
    private var sleepRenderingPaused = false
    private var isOccluded = false

    init(library: SpriteLibrary) {
        self.library = library
        self.scene = PetScene(library: library)
        self.view = PetView(frame: .zero)
        self.mouseWatcher = MouseWatcher(window: panel)
        self.screen = NSScreen.main ?? NSScreen.screens[0]
        super.init()
    }

    // MARK: - Géométrie

    /// Taille du sprite en points : la hauteur vient du menu « Taille », la largeur du format du canevas.
    private var spriteSize: CGSize {
        CGSize(width: size.height * library.canvasAspect, height: size.height)
    }

    /// La fenêtre est un peu plus grande que le sprite, pour que les effets (sauts, cœurs, glitch) y tiennent.
    /// Son bord bas est pile au niveau des pieds : ce qui descend plus bas (peek) n'est pas dessiné.
    private var windowSize: CGSize {
        CGSize(width: (spriteSize.width * 1.5).rounded(), height: (spriteSize.height * 1.35).rounded())
    }

    /// Le sol : le bas de la zone utile de l'écran, juste au-dessus du Dock.
    private var ground: CGFloat { screen.visibleFrame.minY }

    /// Les positions x possibles sur l'écran actuel, sans dépasser des bords.
    private var xRange: ClosedRange<CGFloat> {
        let half = spriteSize.width * 0.4
        let area = screen.visibleFrame
        return (area.minX + half)...(area.maxX - half)
    }

    private func x(forFraction fraction: Double) -> CGFloat {
        xRange.lowerBound + CGFloat(fraction) * (xRange.upperBound - xRange.lowerBound)
    }

    /// Demande à déplacer la fenêtre là où sont ses pieds.
    ///
    /// Le déplacement réel est fait juste APRÈS, au prochain tour de la boucle principale, jamais
    /// pendant que SpriteKit calcule une image. Bug du 9 novembre : déplacer la fenêtre depuis la boucle
    /// d'animation vers un écran d'une autre densité (Retina ×2 ↔ écran externe ×1) faisait redessiner
    /// SpriteKit « tout de suite », alors qu'il était déjà en train de dessiner : il s'attendait lui-même
    /// pour toujours, et Capri gelait dès qu'elle passait sur l'autre écran.
    private func moveWindow() {
        guard !windowMovePending else { return }   // plusieurs demandes dans la même image = un seul déplacement
        windowMovePending = true
        DispatchQueue.main.async { [weak self] in self?.applyWindowPosition() }
    }
    private var windowMovePending = false

    private func applyWindowPosition() {
        windowMovePending = false
        let origin = CGPoint(x: (feet.x - windowSize.width / 2).rounded(), y: feet.y.rounded())
        let previousScreen = panel.screen
        panel.setFrameOrigin(origin)
        if let now = panel.screen, now != previousScreen {
            log.notice("Fenêtre passée sur l'écran \(now.localizedName, privacy: .public) (×\(now.backingScaleFactor), \(now.maximumFramesPerSecond) Hz)")
        }
        // Les bulles suivent Capri quand elle bouge (par exemple quand on la traîne).
        if chat.isOpen, !radarMode { chat.place(near: spriteRect, on: screen) }
        speech.follow(sprite: spriteRect, on: screen)
        notificationWindow.follow(sprite: spriteRect, on: screen)
    }

    /// Le rectangle du sprite à l'écran : sert à placer les bulles.
    private var spriteRect: CGRect {
        CGRect(x: feet.x - spriteSize.width / 2, y: feet.y, width: spriteSize.width, height: spriteSize.height)
    }

    private func applySize() {
        panel.setContentSize(windowSize)
        scene.layout(spriteSize: spriteSize, feet: CGPoint(x: windowSize.width / 2, y: 0))
        moveWindow()
    }

    /// L'écran sous un point, ou le plus proche si le point tombe entre deux écrans.
    private func screenFor(_ point: CGPoint) -> NSScreen {
        if let hit = NSScreen.screens.first(where: { $0.frame.contains(point) }) { return hit }
        return NSScreen.screens.min { distance(point, $0.frame) < distance(point, $1.frame) } ?? screen
    }

    private func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }

    // MARK: - Démarrage

    func start() {
        view.allowsTransparency = true
        view.controller = self
        view.ignoresSiblingOrder = true
        scene.delegate = self
        feet = CGPoint(x: CGFloat.random(in: xRange), y: ground)
        applySize()                  // la fenêtre a sa taille avant de recevoir la vue
        panel.contentView = view
        view.presentScene(scene)
        panel.orderFrontRegardless()

        machine.onStateChange = { [weak self] state in self?.enter(state) }

        mouseWatcher.isOverCapri = { [weak self] point in self?.isOverCapri(point) ?? false }
        mouseWatcher.isMouseHeld = { [weak self] in self?.isMouseDown ?? false }
        mouseWatcher.onPet = { [weak self] in self?.pet() }
        mouseWatcher.start()

        idleWatcher.onIdle = { [weak self] in self?.machine.userBecameIdle() }
        idleWatcher.onActive = { [weak self] in self?.userCameBack() }
        idleWatcher.start()

        observeSystem()
        startHeartbeat()
        setUpChat()
        setUpPowers()
        machine.start()
        setUpRadar()
        log.notice("Capri démarrée (taille \(self.size.rawValue, privacy: .public))")
    }

    // MARK: - Entrée dans un état

    /// Traduit chaque état de la machine en pose + animation.
    private func enter(_ state: PetState) {
        log.info("État : \(String(describing: state), privacy: .public)")
        if state != .sleeping { sleepRenderingPaused = false }
        scene.resetEffects()
        floatTargetX = nil

        switch state {
        case .appearing:
            scene.show(.sitCurious, facingRight: facingRight, glitch: false)
            scene.play(.still)
            scene.glitchIn { [weak self] in self?.machine.activityFinished() }

        case .floating(let fraction):
            // On limite la distance pour que la balade reste courte.
            let target = min(max(x(forFraction: fraction), feet.x - 600), feet.x + 600)
            floatTargetX = target
            facingRight = target >= feet.x
            scene.show(.float, facingRight: facingRight)
            scene.play(.bob)

        case .sitting(let pose):
            scene.show(pose, facingRight: facingRight)
            scene.play(.sway)

        case .lounging:
            scene.show(.lounge, facingRight: facingRight)
            scene.play(.still)

        case .playing:
            scene.show(.juggle, facingRight: facingRight)
            scene.play(.hops)

        case .hacking:
            scene.show(.hacking, facingRight: facingRight)
            scene.play(.typing)

        case .handstand:
            scene.show(.handstand, facingRight: facingRight)
            scene.play(.wobble)

        case .peeking(let fraction):
            // Elle disparaît en glitch, puis ressort du bas de l'écran un peu plus loin.
            let duration = (machine.stateEndsAt ?? 0) - ProcessInfo.processInfo.systemUptime
            scene.glitchOut { [weak self] in
                guard let self else { return }
                self.feet.x = self.x(forFraction: fraction)
                self.moveWindow()
                self.scene.resetEffects()
                self.scene.show(.peek, facingRight: self.facingRight, glitch: false)
                self.scene.play(.still)
                self.scene.peek(totalDuration: duration)
            }

        case .teleporting(let fraction):
            scene.glitchOut { [weak self] in
                guard let self else { return }
                self.feet.x = self.x(forFraction: fraction)
                self.facingRight = .random()
                self.moveWindow()
                self.scene.resetEffects()
                self.scene.setFacing(right: self.facingRight)
                self.scene.glitchIn { [weak self] in self?.machine.activityFinished() }
            }

        case .sleeping:
            scene.show(.sleepy, facingRight: facingRight)
            scene.play(.sleep)
            // Une fois endormie, on met l'affichage en pause : zéro image calculée, zéro CPU.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.machine.state == .sleeping else { return }
                self.sleepRenderingPaused = true
                self.updateRendering()
            }

        case .reacting(let pose):
            scene.show(pose, facingRight: facingRight)
            switch pose {
            case .confused:
                scene.play(.still)
                scene.hop()
            case .struggle:
                scene.play(.shake)
            case .love:
                scene.play(.still)
                scene.bounceWithHearts()
            default:
                scene.play(.sway)
            }

        case .dragged(let shaking):
            scene.show(shaking ? .struggle : .pull, facingRight: facingRight)
            scene.play(shaking ? .shake : .dangle)
            if shaking { say(.shaken) }

        case .falling:
            scene.play(.dangle)

        case .chatting:
            scene.show(.sitCurious, facingRight: facingRight)
            scene.play(.sway)

        case .thinking:
            scene.show(.hacking, facingRight: facingRight)
            scene.play(.typing)

        case .emoting(let pose):
            scene.show(pose, facingRight: facingRight)
            scene.play(ambient(for: pose))
            if pose == .love { scene.emitHearts(count: 5) }

        case .notifying:
            // Téléportation glitch en haut à gauche de l'écran principal, puis la bulle.
            scene.glitchOut { [weak self] in
                guard let self else { return }
                self.screen = NSScreen.screens.first ?? self.screen
                self.feet = self.cornerFeet
                self.facingRight = true
                self.moveWindow()
                self.scene.resetEffects()
                self.scene.show(.sitCurious, facingRight: true, glitch: false)
                self.scene.play(.sway)
                self.scene.glitchIn { [weak self] in self?.showNotificationBubble() }
            }
        }
        // Skin 3D : « en déplacement » seulement pendant un vol vers une autre position. Réglé APRÈS le
        // changement de pose : en quittant un vol, le modèle passe directement au clip de la nouvelle pose.
        if case .floating = state { scene.isTraveling = true } else { scene.isTraveling = false }
        updateRendering()
    }

    /// L'animation d'ambiance qui va avec une pose (pour les poses d'humeur).
    private func ambient(for pose: Pose) -> Ambient {
        switch pose {
        case .juggle: return .hops
        case .struggle: return .shake
        case .sleepy: return .sleep
        case .hacking: return .typing
        case .float: return .bob
        case .handstand: return .wobble
        case .lounge, .confused, .love, .peek: return .still
        case .sitSwing, .sitCurious, .pull: return .sway
        }
    }

    // MARK: - Boucle d'animation

    /// Appelé par SpriteKit avant chaque image.
    func update(_ currentTime: TimeInterval, for scene: SKScene) {
        // Temps écoulé depuis l'image précédente (plafonné, au cas où l'affichage était en pause).
        let dt = min(currentTime - (lastFrameTime ?? currentTime), 1.0 / 15.0)
        lastFrameTime = currentTime
        // Skin 3D : sa bouche bouge quand du texte de sa réponse vient d'arriver (moins de 0,4 s), ou quand
        // elle parle à voix haute. Pas pendant qu'elle attend ton clic sur une autorisation, ni pendant un outil.
        let textJustArrived = ProcessInfo.processInfo.systemUptime - chat.model.lastTextAt < 0.4
        self.scene.setTalking(textJustArrived || chat.model.speaker?.isSpeaking == true)
        self.scene.renderModel3D()   // skin 3D : une nouvelle image du modèle (ne fait rien en 2D)
        if debugHoldUntil > 0 {
            // Test en cours (debug-pose avec "hold") : on fige ses décisions jusqu'à la fin de la pause…
            if CACurrentMediaTime() < debugHoldUntil { return }
            debugHoldUntil = 0
            // …puis, si elle dormait, on la remet vraiment en sommeil (pose, ambiance et affichage en pause).
            if machine.state == .sleeping { enter(.sleeping) }
        }
        machine.update()

        switch machine.state {
        case .floating: stepFloat(dt)
        case .falling: stepFall(dt)
        default: break
        }
    }

    /// Lévitation : avance doucement vers la cible, ralentit à l'arrivée.
    private func stepFloat(_ dt: TimeInterval) {
        guard let target = floatTargetX else { return }
        let dx = target - feet.x
        let speed = min(60, abs(dx) * 1.5 + 12)
        let step = speed * CGFloat(dt)
        if abs(dx) <= step {
            feet.x = target
            moveWindow()
            floatTargetX = nil
            machine.activityFinished()
        } else {
            feet.x += dx > 0 ? step : -step
            moveWindow()
        }
    }

    /// Chute : gravité simple, puis écrasement à l'atterrissage.
    private func stepFall(_ dt: TimeInterval) {
        let t = CGFloat(dt)
        velocity.dy -= 2600 * t
        velocity.dx *= pow(0.2, t)    // frottement de l'air
        feet.x += velocity.dx * t
        feet.y += velocity.dy * t
        screen = screenFor(feet)      // si on l'a lâchée sur un autre écran, c'est son sol qui compte
        feet.x = min(max(feet.x, xRange.lowerBound), xRange.upperBound)

        if feet.y <= ground {
            feet.y = ground
            velocity = .zero
            moveWindow()
            machine.landed()          // nouvel état d'abord (il remet les effets à zéro)…
            scene.landingSquash()     // …puis l'écrasement par-dessus
            if silentLanding { silentLanding = false } else { say(.dropped) }
            presentNextNotification() // une notification attendait peut-être la fin du glisser
        } else {
            moveWindow()
        }
    }

    // MARK: - Rendu

    /// Images par seconde selon l'activité : beaucoup quand ça bouge vite, peu quand elle est calme.
    private func updateRendering() {
        let fps: Int
        switch machine.state {
        case .dragged, .falling, .teleporting, .appearing, .reacting, .notifying: fps = 60
        case .floating, .playing, .peeking, .emoting: fps = 30
        case .hacking, .thinking: fps = 20      // les petits rebonds de frappe sont rapides
        default: fps = 12            // assise, accoudée… : la respiration n'a pas besoin de plus
        }
        view.preferredFramesPerSecond = fps
        let paused = sleepRenderingPaused || isOccluded || radarMode
        if view.isPaused != paused {
            view.isPaused = paused
            lastFrameTime = nil
        }
    }

    // MARK: - Souris

    private func isOverCapri(_ screenPoint: NSPoint) -> Bool {
        guard !radarMode else { return false }   // cachée : elle ne capte plus la souris
        let point = CGPoint(x: screenPoint.x - panel.frame.minX, y: screenPoint.y - panel.frame.minY)
        return scene.isOpaque(at: point)
    }

    func mouseDown() {
        isMouseDown = true
        isDragging = false
        pressPoint = NSEvent.mouseLocation
        grabOffset = CGVector(dx: pressPoint.x - feet.x, dy: pressPoint.y - feet.y)
        dragSamples = []
    }

    func mouseDragged() {
        let mouse = NSEvent.mouseLocation
        if !isDragging {
            // Quelques points de marge : un clic un peu tremblant reste un clic.
            guard hypot(mouse.x - pressPoint.x, mouse.y - pressPoint.y) > 4 else { return }
            isDragging = true
            // Attrapée pendant une notification : on la range, elle reviendra après l'atterrissage.
            if let pending = currentNotification {
                notificationWindow.hide()
                currentNotification = nil
                notificationQueue.insert(pending, at: 0)
            }
            machine.dragBegan()
        }
        feet = CGPoint(x: mouse.x - grabOffset.dx, y: mouse.y - grabOffset.dy)
        moveWindow()

        let now = ProcessInfo.processInfo.systemUptime
        dragSamples.append((now, mouse))
        dragSamples.removeAll { now - $0.time > 0.5 }
        machine.dragShaking(isShaking())
    }

    func mouseUp() {
        isMouseDown = false
        if isDragging {
            isDragging = false
            velocity = releaseVelocity()
            screen = screenFor(feet)
            machine.dragEnded()
        } else {
            handleClick()
        }
    }

    /// LE point d'entrée d'un clic simple sur Capri : il ouvre ou ferme la discussion.
    private func handleClick() {
        // Pendant une notification, un clic sur elle vaut « OK » (avant, il était ignoré : elle pouvait rester bloquée).
        if machine.state == .notifying {
            dismissNotification(reason: "clic sur Capri")
            return
        }
        // Easter egg : 3 clics rapides, elle se débat (et la bulle ne bouge pas).
        if machine.registerClick() { return }
        toggleChat()
        scene.hop()   // petite réaction, après le changement d'état (qui remet les effets à zéro)
    }

    // MARK: - Discussion

    private func setUpChat() {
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
        refreshOllama()
        refreshClaudeModels()
    }

    /// Lui parler : reconnaissance vocale locale, bouton 🎙 de la bulle et raccourci ⌃⌥V maintenu.
    private func setUpListening() {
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
    private var talkHotKey: HotKey?

    private func installSpeechModel() {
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

    // MARK: - Pouvoirs

    private func setUpPowers() {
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
    private func handleSocket(_ request: [String: Any], send: @escaping ([String: Any]) -> Void) async {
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
    private func runSelfTest(messages: [String], answers: [String]?, send: @escaping ([String: Any]) -> Void) async {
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
    private func googleTestCleanup() async -> [String: Any] {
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

    // MARK: - Notifications d'agenda

    /// La position de ses pieds en haut à gauche de l'écran principal, juste sous la barre des menus.
    private var cornerFeet: CGPoint {
        let area = (NSScreen.screens.first ?? screen).visibleFrame
        return CGPoint(x: area.minX + spriteSize.width * 0.4 + 8, y: area.maxY - spriteSize.height)
    }

    private func enqueue(_ notification: EventNotification) {
        if !settings.notificationSound.isEmpty { NSSound(named: settings.notificationSound)?.play() }
        log.notice("Notification : \(notification.title, privacy: .public)")
        // Discussion ouverte : on prévient dans la discussion, sans partir se téléporter.
        if chat.isOpen {
            chat.model.appendNotice("🔔 " + LocalLines.notification(notification), buttons: [
                ChatButton(title: "Ouvrir") { [weak self] in self?.openEvent(notification) },
                ChatButton(title: "Dans 5 min") { [weak self] in self?.snooze(notification) },
            ])
            return
        }
        if radarMode { showCalendarAlert(notification); return }
        notificationQueue.append(notification)
        presentNextNotification()
    }

    /// Présente la notification suivante, une à la fois.
    private func presentNextNotification() {
        // On oublie les notifications périmées (événement commencé depuis plus de 15 min, par exemple pendant la nuit).
        notificationQueue.removeAll { Date().timeIntervalSince($0.start) > 15 * 60 }
        guard currentNotification == nil, !isDragging, !notificationQueue.isEmpty else { return }
        if case .falling = machine.state { return }   // on attend l'atterrissage
        currentNotification = notificationQueue.removeFirst()
        speech.hide()
        if machine.state == .notifying {
            showNotificationBubble()   // déjà en haut à gauche
        } else {
            machine.notify()           // téléportation, puis la bulle (voir enter(.notifying))
        }
    }

    private func showNotificationBubble() {
        guard let notification = currentNotification else { return }
        let time = notification.isAllDay ? "aujourd'hui" : "à " + CalendarService.french(notification.start, withDay: false)
        notificationWindow.show(text: LocalLines.notification(notification), time: time, buttons: [
            ChatButton(title: "OK", isPrimary: true) { [weak self] in self?.dismissNotification(reason: "OK") },
            ChatButton(title: "Dans 5 min") { [weak self] in
                self?.snooze(notification)
                self?.dismissNotification(reason: "dans 5 min")
            },
            ChatButton(title: "Ouvrir") { [weak self] in
                self?.openEvent(notification)
                self?.dismissNotification(reason: "ouvrir")
            },
        ], near: spriteRect, on: screen)
        // Sans réponse au bout de 10 minutes (tu n'es pas là), elle range la bulle et reprend sa vie.
        let key = notification.key
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            guard let self, self.currentNotification?.key == key else { return }
            self.dismissNotification(reason: "sans réponse depuis 10 min")
        }
    }

    private func dismissNotification(reason: String) {
        guard currentNotification != nil || machine.state == .notifying else { return }
        log.notice("Notification fermée : \(self.currentNotification?.title ?? "?", privacy: .public) (\(reason, privacy: .public))")
        notificationWindow.hide()
        currentNotification = nil
        if notificationQueue.isEmpty {
            velocity = .zero
            silentLanding = true
            machine.notificationDone()   // elle redescend en tombant
        } else {
            presentNextNotification()
        }
    }

    private func snooze(_ notification: EventNotification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in self?.enqueue(notification) }
    }

    /// « Ouvrir » : le lien de visio s'il y en a un, sinon l'événement dans Calendrier.
    private func openEvent(_ notification: EventNotification) {
        if let link = notification.meetingLink {
            NSWorkspace.shared.open(link)
        } else if let id = notification.eventID?.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let url = URL(string: "ical://ekevent/\(id)?method=show&options=more") {
            NSWorkspace.shared.open(url)
        } else if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Menu « Connecter Google… » : ouvre la page de consentement dans le navigateur habituel.
    func connectGoogle() {
        guard !isConnectingGoogle else { return }
        isConnectingGoogle = true
        Task { @MainActor in
            defer { isConnectingGoogle = false }
            do {
                try await googleAuth.connect()
                speech.say("Okie-dokie, je suis branchée sur ton Google ! Mon carnet et ta liste de tâches sont à moi. Enfin, à nous.",
                           above: spriteRect, on: screen, duration: 5)
            } catch {
                speech.say("Raté pour Google : \(error.localizedDescription)", above: spriteRect, on: screen, duration: 7)
                log.error("Connexion Google : \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func disconnectGoogle() {
        googleAuth.disconnect()
    }

    /// Menu « Autorisations… » : retire un outil autorisé « toujours ».
    func revokeConnector(_ name: String) {
        settings.connectorAlways.removeAll { $0 == name }
        settings.devAlways.removeAll { $0 == name }
        settings.save()
    }

    /// Menu « Agenda des rappels » : demande l'accès si besoin.
    func requestCalendarAccess() {
        Task { @MainActor in
            if await calendar.ensureAccess() { watcher.start() }
        }
    }

    // MARK: - Petites répliques

    /// Affiche une réplique « maison » au-dessus d'elle (pas pendant une discussion).
    private func say(_ event: LocalLines.Event) {
        guard !chat.isOpen, !radarMode else { return }
        speech.say(LocalLines.random(for: event), above: spriteRect, on: screen)
    }

    private func pet() {
        let before = machine.state
        machine.pet()
        if machine.state == .reacting(.love) && before != .reacting(.love) { say(.petted) }
    }

    private func userCameBack() {
        guard machine.state == .sleeping, !machine.isForcedSleep else { return }
        machine.userBecameActive()
        say(.wokeUp)
    }

    /// Secouée = au moins 2 changements de direction rapides dans la dernière demi-seconde.
    private func isShaking() -> Bool {
        var reversals = 0
        var lastDirection: CGFloat = 0
        for (a, b) in zip(dragSamples, dragSamples.dropFirst()) {
            let dt = b.time - a.time
            guard dt > 0 else { continue }
            let vx = (b.point.x - a.point.x) / CGFloat(dt)
            guard abs(vx) > 900 else { continue }
            let direction: CGFloat = vx > 0 ? 1 : -1
            if lastDirection != 0 && direction != lastDirection { reversals += 1 }
            lastDirection = direction
        }
        return reversals >= 2
    }

    /// Vitesse de la souris au moment du lâcher (adoucie), pour un petit élan.
    private func releaseVelocity() -> CGVector {
        let now = ProcessInfo.processInfo.systemUptime
        let recent = dragSamples.filter { now - $0.time < 0.1 }
        guard let first = recent.first, let last = recent.last, last.time > first.time else { return .zero }
        let dt = CGFloat(last.time - first.time)
        let vx = (last.point.x - first.point.x) / dt * 0.4
        let vy = (last.point.y - first.point.y) / dt * 0.4
        return CGVector(dx: vx, dy: min(max(vy, -400), 600))
    }

    func showContextMenu(with event: NSEvent, in view: NSView) {
        guard let menu = menuProvider?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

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

    private func setUpRadar() {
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
            send: { [weak self] agent, text in
                guard let self else { return }
                if agent.isExternal {
                    // « Continuer ici » : une copie de la session, dans un nouvel onglet.
                    if let copy = self.agentManager.continueHere(agent, prompt: text) { self.sidePanel.open(copy) }
                } else {
                    self.agentManager.send(text, to: agent)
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
    private func applyRadarMode() {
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

    private func applyClaudeHooks() {
        if settings.claudeHooks {
            if hookServer == nil {
                let server = HookSocketServer { [weak self] event, ppid in
                    guard let self else { return }
                    // Les sessions lancées par Capri ont leur propre alerte : on ignore leurs hooks.
                    let session = event["session_id"] as? String ?? ""
                    if self.agentManager.owns(sessionID: session) { return }
                    self.agentManager.hookEvent(name: event["hook_event_name"] as? String ?? "", sessionID: session)
                    self.sessionAlerts.handle(event, ppid: ppid)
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
    private func radarLayoutChanged() {
        if radarMode, chat.isOpen, let (point, target) = radarChatAnchor(chatScreenID) { chat.place(below: point, on: target) }
        sidePanel.relayout()
        alerts.relayout()
    }

    /// Où accrocher la bulle sur un écran : sous le bandeau, sinon en haut au centre.
    private func radarChatAnchor(_ id: CGDirectDisplayID?) -> (CGPoint, NSScreen)? {
        let target = id.flatMap { id in NSScreen.screens.first { $0.displayID == id } } ?? NSScreen.withMouse
        guard let target else { return nil }
        if let point = radar.anchor(for: nil), let stripScreen = radar.screen { return (point, stripScreen) }
        return (CGPoint(x: target.frame.midX, y: target.visibleFrame.maxY - 4), target)
    }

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
    private func launch(_ draft: LauncherModel) {
        settings.agentOptions = draft.options
        settings.save()
        if let agent = agentManager.launch(folder: draft.folder, repo: draft.repo, options: draft.options, prompt: draft.prompt) {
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
    private func openExternal(_ session: ExternalSession) {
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

    private func openInVSCode(_ folder: String) {
        if let window = hub.window(containing: folder) { hub.windowWatcher.raise(window); return }
        guard let vscode = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode") else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: folder)], withApplicationAt: vscode, configuration: NSWorkspace.OpenConfiguration())
    }

    /// « Continuer dans le terminal » : un petit fichier .command que Terminal ouvre et exécute
    /// (pas d'AppleScript : aucune autorisation « Automatisation » à demander).
    private func continueInTerminal(_ agent: AgentRunner) {
        guard let session = agent.sessionID else { return }
        agentManager.withClaude { [weak self] claude in self?.openTerminal(for: agent, session: session, claude: claude) }
    }

    private func openTerminal(for agent: AgentRunner, session: String, claude: URL) {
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

    private func agentScreen(_ agent: AgentRunner) -> NSScreen {
        hub.window(containing: agent.folder).flatMap { hub.screen(of: $0) } ?? NSScreen.withMouse ?? screen
    }

    private func agentTurnEnded(_ agent: AgentRunner) {
        alerts.dismiss(key: "agent-perm:" + agent.id.uuidString)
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

    private func agentNeedsPermission(_ agent: AgentRunner) {
        guard !agent.isViewed, let pending = agent.pendingPermission else { return }
        alerts.push(RadarAlert(key: "agent-perm:" + agent.id.uuidString, label: "agent",
                               title: (pending.kind == .question ? "Claude a une question · " : pending.kind == .plan ? "Claude propose un plan · " : "Claude attend ta permission · ") + agent.title,
                               text: pending.text + (pending.detail.isEmpty ? "" : "\n" + ClaudeSessionAlerts.excerpt(pending.detail, limit: 160)),
                               time: ClaudeSessionAlerts.clock(),
                               actions: [RadarAlert.Action(title: "Ouvrir", isPrimary: true) { [weak self] in
                                   self?.openProgress(agent)
                               }], autoClose: nil), on: agentScreen(agent))
    }

    /// Agenda en mode radar : une alerte sous le bandeau de l'écran de la souris (mêmes boutons).
    private func showCalendarAlert(_ notification: EventNotification) {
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
    private func replyEndedWhileClosed() {
        guard radarMode, !chat.isOpen,
              let last = chat.model.messages.last(where: { $0.role == .capri }), !last.text.isEmpty else { return }
        alerts.push(RadarAlert(key: "reply:" + last.id.uuidString, label: "réponse", title: "Capri a répondu",
                               text: ClaudeSessionAlerts.excerpt(last.text, limit: 220), time: ClaudeSessionAlerts.clock(),
                               actions: [RadarAlert.Action(title: "Ouvrir", isPrimary: true) { [weak self] in
                                   if self?.chat.isOpen == false { self?.toggleChat() }
                               }]), on: NSScreen.withMouse ?? screen)
    }

    func toggleCalm() {
        machine.setCalm(!machine.isCalm)
    }

    func toggleSleep() {
        if machine.state == .sleeping {
            machine.wakeUp()
            say(.wokeUp)
        } else {
            machine.sleepNow()
        }
    }

    var skin: Skin { library.skin }

    /// Menu « Skin » : change l'apparence sans redémarrer.
    func setSkin(_ skin: Skin) {
        guard skin != library.skin else { return }
        Skin.saved = skin
        library.load(skin)
        scene.reloadTextures()
        applySize()   // le format du canevas change d'un skin à l'autre
        log.notice("Skin : \(skin.rawValue, privacy: .public)")
    }

    func setSize(_ newSize: PetSize) {
        size = newSize
        PetSize.saved = newSize
        applySize()
        if chat.isOpen, !radarMode { chat.place(near: spriteRect, on: screen) }
    }

    // MARK: - Événements système

    private func observeSystem() {
        let center = NotificationCenter.default
        // Écran branché/débranché, résolution ou Dock modifiés : on recale Capri sur son sol.
        center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        // Fenêtre invisible (écran verrouillé…) : on arrête de dessiner.
        center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isOccluded = !self.panel.occlusionState.contains(.visible)
                log.notice("Fenêtre \(self.isOccluded ? "cachée" : "visible", privacy: .public) (état : \(String(describing: self.machine.state), privacy: .public))")
                self.updateRendering()
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isOccluded = true; self?.updateRendering() }
        }
        workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                log.notice("Écrans réveillés")
                self?.isOccluded = false
                self?.updateRendering()
                self?.ensureOnScreen(reason: "réveil")
            }
        }
    }

    private func screensChanged() {
        log.notice("Écrans modifiés : \(NSScreen.screens.map { "\($0.localizedName) \(NSStringFromRect($0.frame)) ×\($0.backingScaleFactor) \($0.maximumFramesPerSecond) Hz" }.joined(separator: " | "), privacy: .public)")
        ensureOnScreen(reason: "écrans modifiés")
        // Au réveil, macOS réarrange parfois les écrans en plusieurs fois : on revérifie un peu plus tard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.ensureOnScreen(reason: "écrans modifiés (+2 s)") }
    }

    /// Remet Capri sur un écran qui existe, les pieds au sol (ou dans son coin si elle notifie).
    ///
    /// Bug du 9 novembre : après une nuit écran externe branché puis un réveil avec un autre
    /// agencement, elle était restée à cheval entre deux écrans, presque invisible. macOS considérait
    /// alors sa fenêtre comme cachée, l'affichage était en pause… et elle ne bougeait plus jamais.
    private func ensureOnScreen(reason: String) {
        guard !isDragging else { return }
        if case .falling = machine.state { return }
        let before = feet
        // L'écran sous ses pieds (ou le plus proche), en reprenant les objets NSScreen à jour.
        screen = screenFor(CGPoint(x: feet.x, y: feet.y + 1))
        if machine.state == .notifying {
            screen = NSScreen.screens.first ?? screen
            feet = cornerFeet
        } else {
            feet.x = min(max(feet.x, xRange.lowerBound), xRange.upperBound)
            feet.y = ground
        }
        moveWindow()
        if hypot(feet.x - before.x, feet.y - before.y) > 1 {
            log.notice("Repositionnée (\(reason, privacy: .public)) : \(NSStringFromPoint(before), privacy: .public) → \(NSStringFromPoint(self.feet), privacy: .public) sur \(self.screen.localizedName, privacy: .public)")
        }
    }

    /// Ses pieds sont-ils bien sur un écran existant, au bon endroit ?
    private var isWellPlaced: Bool {
        guard NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: feet.x, y: feet.y + 1)) }) else { return false }
        if machine.state == .notifying { return true }
        return abs(feet.y - screenFor(CGPoint(x: feet.x, y: feet.y + 1)).visibleFrame.minY) < 2
    }

    /// Battement de cœur, toutes les 2 secondes, indépendant de l'affichage :
    /// - le « cerveau » continue d'avancer même si l'affichage est en pause (fenêtre cachée) ;
    /// - si elle n'est plus sur un écran valide, on la remet en place.
    private func startHeartbeat() {
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.view.isPaused && !self.sleepRenderingPaused && !self.radarMode {
                    // Affichage en pause alors qu'elle ne dort pas (fenêtre cachée ou hors de tout écran) :
                    // la boucle d'animation ne tourne plus, donc on fait avancer les choses ici.
                    self.machine.update()
                    if case .falling = self.machine.state, !self.isDragging {
                        // Une chute dépend de l'animation : on la fait atterrir directement au sol.
                        self.screen = self.screenFor(self.feet)
                        self.feet.x = min(max(self.feet.x, self.xRange.lowerBound), self.xRange.upperBound)
                        self.feet.y = self.ground
                        self.velocity = .zero
                        self.moveWindow()
                        log.notice("Chute terminée par le battement de cœur (affichage en pause)")
                        self.machine.landed()
                        self.presentNextNotification()
                        return
                    }
                }
                switch self.machine.state {
                case .falling, .dragged, .floating, .teleporting, .appearing, .peeking: break   // en mouvement : on ne s'en mêle pas
                default:
                    if !self.isDragging && !self.isWellPlaced { self.ensureOnScreen(reason: "battement de cœur") }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
}
