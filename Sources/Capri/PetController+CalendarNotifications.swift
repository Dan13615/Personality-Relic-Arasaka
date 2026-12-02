import AppKit
import Combine
import AVFoundation
import Carbon.HIToolbox   // codes des touches pour le raccourci ⌃⌥V
import SpriteKit
import os

// Notifications d'agenda : file d'attente des rappels, bulle de notification, report, et connexions Google/agenda.
// (Morceau de PetController : voir PetController.swift pour les propriétés et le démarrage.)
extension PetController {
    // MARK: - Notifications d'agenda

    /// La position de ses pieds en haut à gauche de l'écran principal, juste sous la barre des menus.
    var cornerFeet: CGPoint {
        let area = (NSScreen.screens.first ?? screen).visibleFrame
        return CGPoint(x: area.minX + spriteSize.width * 0.4 + 8, y: area.maxY - spriteSize.height)
    }

    func enqueue(_ notification: EventNotification) {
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
    func presentNextNotification() {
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

    func showNotificationBubble() {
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

    func dismissNotification(reason: String) {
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

    func snooze(_ notification: EventNotification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in self?.enqueue(notification) }
    }

    /// « Ouvrir » : le lien de visio s'il y en a un, sinon l'événement dans Calendrier.
    func openEvent(_ notification: EventNotification) {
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
}
