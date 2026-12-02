import AppKit

/// Transforme les événements des hooks de Claude Code en alertes sous le radar :
/// - Stop (la session a fini de répondre) → « Claude a fini · repo (branche) » ;
/// - Notification de type permission_prompt → « Claude attend ta permission · repo ».
///
/// L'alerte s'affiche sur l'écran de la fenêtre VS Code de la session, sinon sur celui de la
/// souris. Si tu regardes déjà cette fenêtre (VS Code devant, cette fenêtre active), rien.
@MainActor
final class ClaudeSessionAlerts {
    private let hub: Hub
    private let alerts: RadarAlertController
    /// Le dernier événement reçu (pour les tests : `{"op":"debug-alerts"}`).
    private(set) var lastEvent: [String: String] = [:]

    init(hub: Hub, alerts: RadarAlertController) {
        self.hub = hub
        self.alerts = alerts
    }

    func handle(_ event: [String: Any], ppid: Int32) {
        let name = event["hook_event_name"] as? String ?? ""
        let cwd = event["cwd"] as? String ?? ""
        let session = event["session_id"] as? String ?? ""
        let host = ProcessTree.hostApplication(of: ppid)
        lastEvent = ["event": name, "cwd": cwd, "host": host?.localizedName ?? "?", "session": session]
        log.notice("Hook \(name, privacy: .public) de \(host?.localizedName ?? "?", privacy: .public) dans \(cwd, privacy: .public)")

        let kind: Kind
        switch name {
        case "Stop":
            kind = .finished(Self.excerpt(event["last_assistant_message"] as? String ?? ""))
        case "Notification" where event["notification_type"] as? String == "permission_prompt":
            kind = .permission(event["message"] as? String ?? "")
        default:
            return
        }

        // Quelle fenêtre VS Code ? Celle qui contient le dossier de la session (si l'hôte est VS Code,
        // ou inconnu). Pour un terminal ou l'app Claude, le bouton « Ouvrir » active simplement l'app.
        let isVSCode = host.map { WindowWatcher.bundleIDs.contains($0.bundleIdentifier ?? "") } ?? true
        let window = isVSCode ? hub.window(containing: cwd) : nil
        if let window, window.isFocused,
           let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == window.pid {
            lastEvent["skipped"] = "fenêtre déjà devant"
            return   // tu es déjà dessus
        }
        let screen = window.flatMap { hub.screen(of: $0) } ?? NSScreen.withMouse
        lastEvent["screen"] = screen?.localizedName ?? "?"

        // git (branche) en arrière-plan, puis l'alerte sur le fil principal.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let repo = cwd.isEmpty ? nil : Git.info(for: cwd)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.show(kind, cwd: cwd, repo: repo, session: session, window: window, host: host, on: screen)
                }
            }
        }
    }

    enum Kind {
        case finished(String)
        case permission(String)
    }

    private func show(_ kind: Kind, cwd: String, repo: GitRepoInfo?, session: String, window: VSCodeWindow?,
                      host: NSRunningApplication?, on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.screens.first else { return }
        let place = repo.map { "\($0.name) (\($0.branchLabel))" } ?? ((cwd as NSString).lastPathComponent.isEmpty ? "?" : (cwd as NSString).lastPathComponent)
        let open = RadarAlert.Action(title: "Ouvrir", isPrimary: true) { [weak self] in
            if let window { self?.hub.windowWatcher.raise(window) } else { host?.activate() }
        }
        let time = Self.clock()
        let alert: RadarAlert
        switch kind {
        case .finished(let text):
            // Une permission en attente pour cette session est forcément réglée : on la retire.
            alerts.dismiss(key: "perm:" + session)
            alert = RadarAlert(key: "stop:" + session + ":" + time, label: "claude", title: "Claude a fini · \(place)", text: text, time: time,
                               actions: [open, RadarAlert.Action(title: "OK") {}], autoClose: 900)
        case .permission(let message):
            alert = RadarAlert(key: "perm:" + session, label: "claude", title: "Claude attend ta permission · \(place)",
                               text: Self.excerpt(message), time: time, actions: [open], autoClose: nil)
        }
        if let host { lastEvent["host"] = host.localizedName ?? "?" }
        lastEvent["alert"] = alert.title
        alerts.push(alert, on: screen)
    }

    /// Les ~200 premiers caractères, sur une seule ligne d'idée (sans les blocs de code).
    static func excerpt(_ text: String, limit: Int = 200) -> String {
        let flat = text.replacingOccurrences(of: "```", with: "")
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    static func clock() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: Date())
    }
}
