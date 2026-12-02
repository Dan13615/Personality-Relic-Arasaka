import AppKit
import JavaScriptCore   // le moteur JavaScript de macOS : JSON.parse/stringify gardent l'ordre des clés

/// « Suivre mes sessions Claude » : des hooks de Claude Code qui préviennent Capri quand une
/// session (VS Code, Terminal, arrière-plan…) a fini de répondre ou attend une permission.
///
/// Les hooks sont des commandes que `claude` lance à certains moments (fin de tour = Stop,
/// notification = Notification), avec un JSON sur l'entrée standard. On les déclare dans
/// ~/.claude/settings.json. Ils appellent un petit script autonome (pas le binaire de Capri :
/// une recompilation, même depuis une autre branche, ne doit jamais casser tes sessions ni
/// lancer Capri), qui transmet le JSON à l'app par une socket Unix… et ne fait rien si Capri
/// est fermée. `"async": true` : `claude` n'attend même pas le script.
enum ClaudeHooks {
    /// Les événements suivis.
    static let events = ["Stop", "Notification"]
    /// Ce qui permet de reconnaître NOS entrées (et de retirer exactement elles, rien d'autre).
    static let marker = "Capri/claude-hook.sh"

    static var settingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }
    static var backupURL: URL { settingsURL.deletingLastPathComponent().appendingPathComponent("settings.json.bak-capri") }
    static var scriptURL: URL { CapriSettings.supportDirectory.appendingPathComponent("claude-hook.sh") }
    static var socketPath: String { CapriSettings.supportDirectory.appendingPathComponent("hooks.sock").path }

    /// La commande écrite dans settings.json (entre guillemets : le chemin contient un espace).
    static var command: String { "\"\(scriptURL.path)\"" }

    /// Le script relais. Il ajoute le pid de son parent (le programme `claude`) : Capri remonte
    /// ainsi jusqu'à l'app qui l'héberge (VS Code, Terminal, Claude…) pour le bouton « Ouvrir ».
    static let script = #"""
    #!/bin/sh
    # Capri : relais des hooks de Claude Code (installé par Capri, menu « Suivre mes sessions Claude »).
    # Transmet l'événement (le JSON reçu sur l'entrée standard) à Capri.app par sa socket.
    # Toujours silencieux, toujours « exit 0 » : si Capri est fermée, il ne se passe rien.
    SOCK="$HOME/Library/Application Support/Capri/hooks.sock"
    if [ ! -S "$SOCK" ]; then cat >/dev/null 2>&1; exit 0; fi
    { printf '{"ppid":%s,"event":' "${PPID:-0}"; tr -d '\n\r'; printf '}\n'; } | /usr/bin/nc -U -w 1 "$SOCK" >/dev/null 2>&1
    exit 0

    """#

    enum HookError: LocalizedError {
        case unreadable, javascript(String)
        var errorDescription: String? {
            switch self {
            case .unreadable: return "~/.claude/settings.json illisible (JSON invalide ?) : je n'y touche pas."
            case .javascript(let message): return "Fusion impossible : \(message)"
            }
        }
    }

    /// Nos hooks sont-ils dans settings.json ?
    static var isInstalled: Bool {
        guard let text = try? String(contentsOf: settingsURL, encoding: .utf8) else { return false }
        return text.contains(marker)
    }

    /// Écrit le script, sauvegarde settings.json (une fois), puis ajoute nos hooks.
    static func install() throws {
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        chmod(scriptURL.path, 0o755)
        let text = (try? String(contentsOf: settingsURL, encoding: .utf8)) ?? ""
        if !text.isEmpty, !FileManager.default.fileExists(atPath: backupURL.path) {
            try FileManager.default.copyItem(at: settingsURL, to: backupURL)
        }
        let merged = try merge(text, install: true)
        if merged != text { try merged.write(to: settingsURL, atomically: true, encoding: .utf8) }
    }

    /// Retire exactement nos entrées (celles dont la commande contient `marker`).
    static func uninstall() throws {
        guard let text = try? String(contentsOf: settingsURL, encoding: .utf8), text.contains(marker) else { return }
        let merged = try merge(text, install: false)
        if merged != text { try merged.write(to: settingsURL, atomically: true, encoding: .utf8) }
    }

    /// La fusion, en JavaScript : JSON.parse puis JSON.stringify(…, 2) rendent le fichier tel que
    /// Claude l'écrit lui-même (mêmes clés, même ordre, indentation de 2) ; seule « hooks » change.
    static func merge(_ text: String, install: Bool) throws -> String {
        let js = #"""
        function merge(text, install, command, events, marker) {
          var settings = text.trim() ? JSON.parse(text) : {};
          if (typeof settings !== "object" || settings === null || Array.isArray(settings)) throw new Error("pas un objet JSON");
          var hadHooks = Object.prototype.hasOwnProperty.call(settings, "hooks");
          var hooks = (settings.hooks && typeof settings.hooks === "object") ? settings.hooks : {};
          function ours(h) { return h && typeof h.command === "string" && h.command.indexOf(marker) >= 0; }
          // D'abord on enlève nos anciennes entrées, partout.
          Object.keys(hooks).forEach(function (event) {
            if (!Array.isArray(hooks[event])) return;
            var before = hooks[event].length;
            hooks[event] = hooks[event].map(function (group) {
              if (!group || !Array.isArray(group.hooks) || !group.hooks.some(ours)) return group;
              var copy = {}; Object.keys(group).forEach(function (k) { copy[k] = group[k]; });
              copy.hooks = group.hooks.filter(function (h) { return !ours(h); });
              return copy.hooks.length ? copy : null;
            }).filter(function (group) { return group !== null; });
            if (before > 0 && hooks[event].length === 0) delete hooks[event];
          });
          if (install) {
            events.forEach(function (event) {
              if (!Array.isArray(hooks[event])) hooks[event] = [];
              hooks[event].push({ hooks: [{ type: "command", command: command, async: true, timeout: 5 }] });
            });
          }
          if (Object.keys(hooks).length) settings.hooks = hooks;
          else if (hadHooks || settings.hooks) delete settings.hooks;
          return JSON.stringify(settings, null, 2) + "\n";
        }
        """#
        guard let context = JSContext() else { throw HookError.javascript("JavaScriptCore indisponible") }
        var failure: String?
        context.exceptionHandler = { _, exception in failure = exception?.toString() }
        context.evaluateScript(js)
        let result = context.objectForKeyedSubscript("merge")?
            .call(withArguments: [text, install, command, events, marker])
        if let failure { throw text.isEmpty ? HookError.javascript(failure) : HookError.unreadable }
        guard let output = result?.toString(), output != "undefined" else { throw HookError.javascript("pas de résultat") }
        return output
    }
}

// MARK: - La socket des hooks

/// Écoute ~/Library/Application Support/Capri/hooks.sock : une ligne JSON par événement,
/// `{"ppid": <pid du programme claude>, "event": <le JSON du hook>}`.
final class HookSocketServer {
    private let onEvent: @MainActor (_ event: [String: Any], _ ppid: Int32) -> Void
    private var fd: Int32 = -1

    init(onEvent: @escaping @MainActor ([String: Any], Int32) -> Void) {
        self.onEvent = onEvent
    }

    func start() {
        guard fd < 0 else { return }
        signal(SIGPIPE, SIG_IGN)
        let path = ClaudeHooks.socketPath
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = ToolSocket.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, bound == 0, listen(fd, 16) == 0 else {
            log.error("Socket des hooks impossible à ouvrir : \(path, privacy: .public)")
            return
        }
        chmod(path, 0o600)   // seulement ton compte
        self.fd = fd
        let onEvent = self.onEvent
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EBADF || errno == EINVAL { return } else { continue } }
                Thread.detachNewThread {
                    // Une seule ligne par connexion ; on ferme aussitôt (le script n'attend rien).
                    var line: [String: Any]?
                    ToolSocket.readLines(client) { line = $0; return false }
                    close(client)
                    guard let line, let event = line["event"] as? [String: Any] else { return }
                    let ppid = (line["ppid"] as? NSNumber)?.int32Value ?? 0
                    DispatchQueue.main.async { MainActor.assumeIsolated { onEvent(event, ppid) } }
                }
            }
        }
    }

    /// Ferme la socket : le script voit qu'elle n'existe plus et sort sans rien faire.
    func stop() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
        unlink(ClaudeHooks.socketPath)
    }
}

// MARK: - Qui héberge une session ?

enum ProcessTree {
    /// Le pid du parent d'un programme (via sysctl, sans lancer `ps`).
    static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let ppid = info.kp_eproc.e_ppid
        return ppid > 0 ? ppid : nil
    }

    /// Remonte les parents jusqu'à une « vraie » app (avec une icône dans le Dock) :
    /// VS Code pour l'extension, Terminal ou iTerm pour un terminal, Claude pour l'app de bureau.
    @MainActor
    static func hostApplication(of pid: pid_t) -> NSRunningApplication? {
        var current: pid_t? = pid
        var steps = 0
        while let p = current, p > 1, steps < 12 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            current = parent(of: p)
            steps += 1
        }
        return nil
    }
}
