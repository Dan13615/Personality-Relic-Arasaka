import AppKit

/// Le menu de Capri, le même au clic droit sur elle et dans la barre des menus.
/// Il est reconstruit à chaque ouverture, pour que les libellés reflètent l'état actuel.
/// Volontairement court : parler, calme/dormir, Réglages… et Quitter. Le reste (cerveau, skin,
/// radar, agenda, Google, voix, autorisations…) est dans la fenêtre de réglages (SettingsWindow.swift).
@MainActor
final class CapriMenu: NSObject, NSMenuDelegate {
    private let controller: PetController
    private var statusItem: NSStatusItem?

    init(controller: PetController) {
        self.controller = controller
    }

    func installStatusItem(icon: NSImage?) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = icon ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Capri")
        item.button?.toolTip = "Capri"
        let menu = NSMenu()
        menu.delegate = self      // → menuNeedsUpdate est appelé juste avant chaque ouverture
        item.menu = menu
        statusItem = item
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        fill(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        fill(menu)
    }

    /// Le menu ne garde que l'essentiel ; tout le reste est dans la fenêtre de réglages.
    private func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        // Discuter, avec le raccourci global affiché à droite (⌃⌥C).
        let chat = item(controller.chat.isOpen ? "Fermer la discussion" : "Discuter", #selector(toggleChat), key: "c")
        chat.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(chat)
        menu.addItem(item("Nouvelle conversation", #selector(newConversation)))
        menu.addItem(.separator())

        // Bascule entre les deux modes : Capri HUB (bandeau radar en haut, avatar caché) et l'avatar.
        let hub = item("Capri HUB", #selector(toggleHub))
        hub.state = controller.radarMode ? .on : .off
        hub.toolTip = "Coché : le bandeau HUB en haut de l'écran (avatar caché). Décoché : Capri se balade sur le bureau."
        menu.addItem(hub)
        menu.addItem(.separator())

        menu.addItem(item(controller.machine.isCalm ? "Reprendre" : "Rester tranquille", #selector(toggleCalm)))
        menu.addItem(item(controller.machine.state == .sleeping ? "Réveiller" : "Dormir", #selector(toggleSleep)))
        menu.addItem(.separator())

        menu.addItem(item("Réglages…", #selector(openSettings), key: ","))
        menu.addItem(item("Quitter Capri", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func toggleChat() { controller.toggleChat() }
    @objc private func newConversation() { controller.newConversation() }
    @objc private func toggleHub() { controller.toggleRadar() }
    @objc private func toggleCalm() { controller.toggleCalm() }
    @objc private func toggleSleep() { controller.toggleSleep() }
    @objc private func openSettings() { controller.showSettings() }
    @objc private func quit() { NSApp.terminate(nil) }
}
