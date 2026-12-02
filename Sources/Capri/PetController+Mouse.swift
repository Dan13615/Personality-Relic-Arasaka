import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Souris : clic, glisser-lancer, caresses, secousses et menu contextuel.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Souris

    func isOverCapri(_ screenPoint: NSPoint) -> Bool {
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
    func handleClick() {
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


    // MARK: - Petites répliques

    /// Affiche une réplique « maison » au-dessus d'elle (pas pendant une discussion).
    func say(_ event: LocalLines.Event) {
        guard !chat.isOpen, !radarMode else { return }
        speech.say(LocalLines.random(for: event), above: spriteRect, on: screen)
    }

    func pet() {
        let before = machine.state
        machine.pet()
        if machine.state == .reacting(.love) && before != .reacting(.love) { say(.petted) }
    }

    func userCameBack() {
        guard machine.state == .sleeping, !machine.isForcedSleep else { return }
        machine.userBecameActive()
        say(.wokeUp)
    }

    /// Secouée = au moins 2 changements de direction rapides dans la dernière demi-seconde.
    func isShaking() -> Bool {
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
    func releaseVelocity() -> CGVector {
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
}
