import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

let log = Logger(subsystem: "com.dan13615.capri", category: "pet")

/// Le chef d'orchestre : il relie la machine à états (le « cerveau »), la scène (l'affichage)
/// et la fenêtre (la position à l'écran). Il gère aussi les déplacements et la souris.
///
/// Le fichier était devenu très long : il est découpé en « extensions » rangées par thème
/// (PetController+Movement.swift, +Mouse, +Chat, +Powers, +CalendarNotifications, +Radar,
/// +Agents, +System). Une extension ajoute des fonctions à la même classe depuis un autre fichier.
/// Deux règles de Swift expliquent la forme du code :
/// - une extension ne peut pas déclarer de propriétés stockées : elles restent toutes ici ;
/// - `private` veut dire « visible dans ce fichier seulement » : les membres partagés entre
///   les morceaux sont donc sans mot-clé (visibles dans tout le module Capri).
@MainActor
final class PetController: NSObject, @preconcurrency SKSceneDelegate {
    // (@preconcurrency : SpriteKit appelle `update` sur le fil principal, mais son protocole ne le déclare pas.)
    let machine = BehaviorMachine()
    let library: SpriteLibrary
    let panel = PetPanel()
    let view: PetView
    let scene: PetScene
    let mouseWatcher: MouseWatcher
    let idleWatcher = IdleWatcher()

    // MARK: Discussion (étape 2)
    var settings = CapriSettings.load()
    lazy var claudeBrain = ClaudeBrain { [unowned self] in self.settings }
    /// Les modèles Claude de ton compte, d'après ton programme `claude` (rafraîchis au démarrage).
    var claudeModels: [ClaudeModelInfo] = ClaudeCatalog.cached()
    lazy var ollamaBrain: OllamaBrain = {
        let brain = OllamaBrain { [unowned self] in self.settings }
        // Modèle absent et un seul installé : on retient ce choix.
        brain.onModelSwitched = { [weak self] model in self?.setOllamaModel(model) }
        return brain
    }()
    /// Modèles Ollama installés, ou `nil` si Ollama ne répond pas (pas installé ou pas lancé).
    var ollamaModels: [String]?
    private(set) lazy var chat = ChatWindowController(model: ChatModel { [unowned self] in self.activeBrain },
                                                      brainName: { [unowned self] in self.activeBrain.displayName })
    let speech = SpeechBubbleController()
    var hotKey: HotKey?
    /// Le raccourci « maintenir pour parler » (voir PetController+Chat.swift).
    var talkHotKey: HotKey?
    /// Le moment de la journée (voir AvatarMood.swift) et ce qu'on a changé pour lui.
    var dayPhase: DayPhase = .day
    var calmBeforeMeeting: Bool?
    var putToSleepForNight = false
    var lastRhythmCheck = Date.distantPast
    /// Le raccourci « texte sélectionné » (voir Chat/SelectionAssist.swift).
    var selectionHotKey: HotKey?

    // MARK: Pouvoirs (étape 3)
    let registry = ToolRegistry()
    private(set) lazy var calendar = CalendarService { [unowned self] in self.settings }
    lazy var watcher = EventWatcher(calendar: calendar)
    let browser = BrowserWindowController()
    let googleAuth = GoogleAuth()
    lazy var googleAPI = GoogleAPI(auth: googleAuth)
    /// Vrai pendant la connexion à Google (le menu l'affiche).
    var isConnectingGoogle = false
    var toolServer: ToolSocketServer?
    let notificationWindow = NotificationWindowController()
    var notificationQueue: [EventNotification] = []
    var currentNotification: EventNotification?
    /// Vrai quand elle redescend après une notification : pas de « Aïe, bobo… » à l'atterrissage.
    var silentLanding = false

    // MARK: Tour de contrôle (radar)
    /// Le hub rassemble fenêtres VS Code, verrous IDE et état git ; le radar l'affiche en haut des écrans.
    let hub = Hub()
    private(set) lazy var radar = RadarStripController(hub: hub, agents: agentManager)
    /// Les agents lancés depuis le radar (et les sessions Claude externes).
    private(set) lazy var agentManager = AgentManager { [unowned self] in self.settings }
    /// Le panneau des discussions, collé au bord droit de l'écran du bandeau.
    let sidePanel = SidePanelController()
    /// Le panneau des projets, à gauche (Hub/ProjectsPanel.swift).
    let projectsPanel = ProjectsPanelController()
    /// ⌃⌥P : ouvrir / fermer le panneau des projets.
    var projectsHotKey: HotKey?
    var sidePanelSubscription: AnyCancellable?
    /// Les alertes qui descendent du bandeau (agenda, réponses, sessions Claude).
    let alerts = RadarAlertController()
    lazy var sessionAlerts = ClaudeSessionAlerts(hub: hub, alerts: alerts)
    var hookServer: HookSocketServer?
    /// L'écran où la bulle a été ouverte en mode radar.
    var chatScreenID: CGDirectDisplayID?
    /// Mode radar : l'avatar est caché, le bandeau et ses alertes le remplacent.
    var radarMode: Bool { settings.radar }

    /// Fournit le menu (clic droit). C'est `CapriMenu` qui le construit.
    var menuProvider: (() -> NSMenu)?

    var size: PetSize = .saved

    // MARK: Position
    /// Les pieds de Capri, en coordonnées écran (origine en bas à gauche de l'écran principal).
    /// Tout le reste (la fenêtre, le sol…) est calculé à partir de ce point.
    var feet = CGPoint.zero
    var screen: NSScreen
    var facingRight = true
    var velocity = CGVector.zero
    var floatTargetX: CGFloat?
    var lastFrameTime: TimeInterval?
    /// Tests (debug-pose avec "hold") : jusqu'à quand la machine à états reste figée.
    var debugHoldUntil: TimeInterval = 0

    // MARK: Souris
    var isMouseDown = false
    var isDragging = false
    var pressPoint = CGPoint.zero
    var grabOffset = CGVector.zero
    var dragSamples: [(time: TimeInterval, point: CGPoint)] = []

    /// La fenêtre de réglages (créée au premier affichage).
    lazy var settingsWindow = SettingsWindowController(controller: self)

    // MARK: Rendu
    /// Un déplacement de fenêtre est déjà prévu pour ce tour de boucle (voir PetController+Movement.swift).
    var windowMovePending = false
    var sleepRenderingPaused = false
    var isOccluded = false

    init(library: SpriteLibrary) {
        self.library = library
        self.scene = PetScene(library: library)
        self.view = PetView(frame: .zero)
        self.mouseWatcher = MouseWatcher(window: panel)
        self.screen = NSScreen.main ?? NSScreen.screens[0]
        super.init()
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

    // MARK: - Réglages (fenêtre et petits réglages qu'elle modifie)

    func showSettings(tab: SettingsTab = .claude) { settingsWindow.show(tab: tab) }

    func setProjectsFolders(root: String? = nil, workspaces: String? = nil) {
        if let root, !root.isEmpty { settings.projectsRoot = root }
        if let workspaces, !workspaces.isEmpty { settings.workspacesDirectory = workspaces }
        settings.save()
        if projectsPanel.isVisible { projectsPanel.model.refresh() }
    }

    func setAllCIAlerts(_ on: Bool, repo: String) {
        settings.ciAllAlertsRepos.removeAll { $0 == repo }
        if on { settings.ciAllAlertsRepos.append(repo) }
        settings.save()
    }

    func setDevPowers(_ on: Bool) {
        settings.devPowers = on
        settings.save()
    }

    func setNotifyMinutes(_ minutes: Int) {
        settings.notifyMinutesBefore = minutes
        settings.save()
        watcher.refresh()   // les prochains rappels sont recalculés
    }

    func setNotifyAllDay(_ on: Bool) {
        settings.notifyAllDayEvents = on
        settings.save()
        watcher.refresh()
    }

    func setVoiceEnabled(_ on: Bool) {
        settings.voiceEnabled = on
        settings.save()
        chat.model.voiceOn = on
    }

    // MARK: - L'avatar réagit au HUB et suit la journée (AvatarMood.swift)

    /// Une réaction (agent fini, erreur, question) — seulement si on la voit, et pas en réunion.
    func react(_ reaction: AvatarReaction, title: String) {
        guard settings.hubReactions,
              AvatarReaction.shouldShow(avatarVisible: !radarMode && panel.isVisible, sleeping: machine.state == .sleeping,
                                        chatOpen: chat.isOpen, discreet: dayPhase == .meeting) else { return }
        machine.emote(reaction.pose)
        machine.replyEnded()   // elle garde la pose quelques secondes, puis reprend sa vie
        if reaction == .agentFinished { scene.bounceWithHearts() }
        speech.say(reaction.line(title: title), above: spriteRect, on: screen, duration: 4)
    }

    /// Toutes les 30 s : nuit → elle s'endort ; matin → elle se réveille (si c'est nous qui l'avions
    /// endormie) ; réunion en cours → elle reste tranquille, puis reprend comme avant.
    func checkDayRhythm(now: Date = Date()) {
        guard now.timeIntervalSince(lastRhythmCheck) >= 30 else { return }
        lastRhythmCheck = now
        let minutes = Calendar.current.component(.hour, from: now) * 60 + Calendar.current.component(.minute, from: now)
        let inMeeting = calendar.hasAccess && calendar.events(from: now.addingTimeInterval(-1), to: now.addingTimeInterval(1))
            .contains { !$0.isAllDay && $0.startDate <= now && $0.endDate > now }
        let phase = settings.dayRhythm
            ? DayPhase.at(minutes: minutes, nightStart: settings.nightStart, nightEnd: settings.nightEnd, inMeeting: inMeeting) : .day
        guard phase != dayPhase else { return }
        let previous = dayPhase
        dayPhase = phase
        log.notice("Rythme : \(String(describing: previous), privacy: .public) → \(String(describing: phase), privacy: .public)")
        if previous == .meeting, let calm = calmBeforeMeeting {
            machine.setCalm(calm)
            calmBeforeMeeting = nil
        }
        if previous == .night, putToSleepForNight {
            putToSleepForNight = false
            if machine.state == .sleeping { machine.wakeUp() }
        }
        switch phase {
        case .night:
            if machine.state != .sleeping { machine.sleepNow(); putToSleepForNight = true }
        case .meeting:
            calmBeforeMeeting = machine.isCalm
            machine.setCalm(true)
        case .day:
            break
        }
    }

    func setAvatarRhythm(reactions: Bool? = nil, rhythm: Bool? = nil, nightStart: Int? = nil, nightEnd: Int? = nil) {
        if let reactions { settings.hubReactions = reactions }
        if let rhythm { settings.dayRhythm = rhythm }
        if let nightStart { settings.nightStart = nightStart }
        if let nightEnd { settings.nightEnd = nightEnd }
        settings.save()
        lastRhythmCheck = .distantPast
        checkDayRhythm()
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

}
