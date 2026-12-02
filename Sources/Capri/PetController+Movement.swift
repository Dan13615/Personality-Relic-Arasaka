import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Déplacement et rendu : géométrie de la fenêtre, entrée dans chaque état, boucle d'animation (marche, flottement, chute) et cadence d'affichage.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Géométrie

    /// Taille du sprite en points : la hauteur vient du menu « Taille », la largeur du format du canevas.
    var spriteSize: CGSize {
        CGSize(width: size.height * library.canvasAspect, height: size.height)
    }

    /// La fenêtre est un peu plus grande que le sprite, pour que les effets (sauts, cœurs, glitch) y tiennent.
    /// Son bord bas est pile au niveau des pieds : ce qui descend plus bas (peek) n'est pas dessiné.
    var windowSize: CGSize {
        CGSize(width: (spriteSize.width * 1.5).rounded(), height: (spriteSize.height * 1.35).rounded())
    }

    /// Le sol : le bas de la zone utile de l'écran, juste au-dessus du Dock.
    var ground: CGFloat { screen.visibleFrame.minY }

    /// Les positions x possibles sur l'écran actuel, sans dépasser des bords.
    var xRange: ClosedRange<CGFloat> {
        let half = spriteSize.width * 0.4
        let area = screen.visibleFrame
        return (area.minX + half)...(area.maxX - half)
    }

    func x(forFraction fraction: Double) -> CGFloat {
        xRange.lowerBound + CGFloat(fraction) * (xRange.upperBound - xRange.lowerBound)
    }

    /// Demande à déplacer la fenêtre là où sont ses pieds.
    ///
    /// Le déplacement réel est fait juste APRÈS, au prochain tour de la boucle principale, jamais
    /// pendant que SpriteKit calcule une image. Bug du 9 novembre : déplacer la fenêtre depuis la boucle
    /// d'animation vers un écran d'une autre densité (Retina ×2 ↔ écran externe ×1) faisait redessiner
    /// SpriteKit « tout de suite », alors qu'il était déjà en train de dessiner : il s'attendait lui-même
    /// pour toujours, et Capri gelait dès qu'elle passait sur l'autre écran.
    func moveWindow() {
        guard !windowMovePending else { return }   // plusieurs demandes dans la même image = un seul déplacement
        windowMovePending = true
        DispatchQueue.main.async { [weak self] in self?.applyWindowPosition() }
    }

    func applyWindowPosition() {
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
    var spriteRect: CGRect {
        CGRect(x: feet.x - spriteSize.width / 2, y: feet.y, width: spriteSize.width, height: spriteSize.height)
    }

    func applySize() {
        panel.setContentSize(windowSize)
        scene.layout(spriteSize: spriteSize, feet: CGPoint(x: windowSize.width / 2, y: 0))
        moveWindow()
    }

    /// L'écran sous un point, ou le plus proche si le point tombe entre deux écrans.
    func screenFor(_ point: CGPoint) -> NSScreen {
        if let hit = NSScreen.screens.first(where: { $0.frame.contains(point) }) { return hit }
        return NSScreen.screens.min { distance(point, $0.frame) < distance(point, $1.frame) } ?? screen
    }

    func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy)
    }


    // MARK: - Entrée dans un état

    /// Traduit chaque état de la machine en pose + animation.
    func enter(_ state: PetState) {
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
    func ambient(for pose: Pose) -> Ambient {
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
    func stepFloat(_ dt: TimeInterval) {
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
    func stepFall(_ dt: TimeInterval) {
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
    func updateRendering() {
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
}
