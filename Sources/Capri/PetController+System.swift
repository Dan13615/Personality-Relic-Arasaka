import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Événements système : écrans branchés/débranchés, veille, espaces, et le « battement de cœur » qui la remet en place.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Événements système

    func observeSystem() {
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

    func screensChanged() {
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
    func ensureOnScreen(reason: String) {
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
    var isWellPlaced: Bool {
        guard NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: feet.x, y: feet.y + 1)) }) else { return false }
        if machine.state == .notifying { return true }
        return abs(feet.y - screenFor(CGPoint(x: feet.x, y: feet.y + 1)).visibleFrame.minY) < 2
    }

    /// Battement de cœur, toutes les 2 secondes, indépendant de l'affichage :
    /// - le « cerveau » continue d'avancer même si l'affichage est en pause (fenêtre cachée) ;
    /// - si elle n'est plus sur un écran valide, on la remet en place.
    func startHeartbeat() {
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.checkBriefing()   // le briefing du matin, s'il est dû (Chat/Briefing.swift)
                self.checkDayRhythm()  // nuit, réunions (AvatarMood.swift)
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
