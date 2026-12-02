import Foundation

// MARK: - Trouver LE programme `claude` (un seul chercheur pour toute l'app)

/// Plusieurs `claude` peuvent cohabiter sur un Mac : Homebrew, l'installateur (~/.local/bin),
/// l'ancien emplacement (~/.claude/local) et celui fourni avec l'extension VS Code.
/// La bulle classique ET les agents du hub utilisent le même : le plus récent (on compare `--version`).
/// `claudePath` dans les réglages reste prioritaire si tu l'as rempli.
///
/// Pourquoi une recherche « en arrière-plan » ?
/// Demander `--version` à chaque candidat et interroger ton shell de connexion prend une à
/// plusieurs secondes. Si on le faisait sur le fil principal (celui qui dessine Capri), elle se
/// figerait. On lance donc la recherche UNE fois au démarrage, sur une file d'attente de fond,
/// et ceux qui ont besoin du résultat avant qu'elle soit finie l'attendent avec `await`
/// (ils sont mis en pause sans bloquer personne).
///
/// Pourquoi une classe avec un verrou (NSLock) et pas un `actor` ?
/// Plusieurs files peuvent lire le cache en même temps (fil principal, tâches de fond). Un verrou
/// rend ces accès sûrs (« thread-safe ») tout en permettant une lecture IMMÉDIATE sans `await`
/// (`cached`), pratique dans le code synchrone de l'interface.
final class ClaudeCLI: @unchecked Sendable {
    /// Le résultat : où est le programme, et sa version (« 2.1.332 », ou « ? » si inconnue).
    struct Found: Equatable, Sendable {
        let url: URL
        let version: String
    }

    static let shared = ClaudeCLI()

    private let lock = NSLock()
    private var started = false
    private var finished = false
    private var newest: Found?
    /// Ceux qui attendent la fin de la recherche (réveillés tous ensemble quand elle se termine).
    private var waiters: [CheckedContinuation<Found?, Never>] = []
    /// Les versions déjà demandées (un `claudePath` des réglages, par exemple), pour ne pas relancer `--version`.
    private var versions: [String: String] = [:]

    // MARK: Lancer la recherche

    /// À appeler au démarrage. Sans effet si la recherche est déjà lancée.
    func startSearch() {
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard !alreadyStarted else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = Self.searchNewest()
            lock.lock()
            newest = result
            finished = true
            let toWake = waiters
            waiters = []
            lock.unlock()
            // On réveille ceux qui attendaient, en dehors du verrou (règle d'or : ne jamais
            // exécuter le code des autres en tenant un verrou).
            for waiter in toWake { waiter.resume(returning: result) }
        }
    }

    // MARK: Lire le résultat

    /// Lecture immédiate, sans attendre : nil si la recherche n'est pas encore finie (ou n'a rien trouvé).
    /// `claudePath` des réglages passe devant (sa version est « ? » tant qu'on ne l'a pas demandée).
    func cached(settings: CapriSettings) -> Found? {
        if let override = Self.override(settings) {
            lock.lock(); defer { lock.unlock() }
            return Found(url: override, version: versions[override.path] ?? "?")
        }
        lock.lock(); defer { lock.unlock() }
        return finished ? newest : nil
    }

    /// Vrai quand la recherche de fond est terminée.
    var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    /// Le `claude` à utiliser. Attend (sans bloquer) la fin de la recherche si besoin.
    func find(settings: CapriSettings) async -> Found? {
        if let override = Self.override(settings) {
            // La version du chemin imposé : demandée une fois, en arrière-plan.
            // (Swift interdit `lock()` directement dans une fonction `async` : un `await` entre
            // lock et unlock pourrait reprendre sur un autre fil. On passe par `withLock`, qui
            // garde le verrou seulement le temps d'un petit bloc sans `await`.)
            if let known = lock.withLock({ versions[override.path] }) { return Found(url: override, version: known) }
            let version = await Task.detached { Self.version(of: override) ?? "?" }.value
            lock.withLock { versions[override.path] = version }
            return Found(url: override, version: version)
        }
        startSearch()   // au cas où personne ne l'aurait lancée (autotests, mode ligne de commande)
        return await withCheckedContinuation { continuation in
            // Soit c'est déjà fini (on répond tout de suite), soit on se met dans la file d'attente.
            let ready: Found?? = lock.withLock {
                if finished { return .some(newest) }
                waiters.append(continuation)
                return .none
            }
            if case .some(let result) = ready { continuation.resume(returning: result) }
        }
    }

    /// Raccourci : juste le chemin.
    func findURL(settings: CapriSettings) async -> URL? { await find(settings: settings)?.url }

    // MARK: La recherche elle-même (sur une file de fond uniquement)

    private static func override(_ settings: CapriSettings) -> URL? {
        guard let path = settings.claudePath, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Tous les emplacements connus, puis on garde celui qui a la version la plus haute.
    private static func searchNewest() -> Found? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let fromShell = askLoginShell() { candidates.append(fromShell) }
        candidates += [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        // Le binaire natif des extensions VS Code installées.
        let extensions = home + "/.vscode/extensions"
        candidates += ((try? FileManager.default.contentsOfDirectory(atPath: extensions)) ?? [])
            .filter { $0.hasPrefix("anthropic.claude-code-") }
            .map { extensions + "/" + $0 + "/resources/native-binary/claude" }

        // Sans doublons (le shell trouve souvent l'un des chemins de la liste), en gardant l'ordre.
        var seen = Set<String>()
        let existing = candidates.filter { FileManager.default.isExecutableFile(atPath: $0) && seen.insert($0).inserted }
        let withVersions = existing.compactMap { path -> Found? in
            let url = URL(fileURLWithPath: path)
            return version(of: url).map { Found(url: url, version: $0) }
        }
        if let best = withVersions.max(by: { compare($0.version, $1.version) }) { return best }
        // Aucun n'a répondu à --version : on prend quand même le premier qui existe.
        return existing.first.map { Found(url: URL(fileURLWithPath: $0), version: "?") }
    }

    /// Demande à un shell « de connexion » (qui lit ton .zprofile/.zshrc) où se trouve claude.
    /// Une app lancée depuis le Finder n'hérite pas du PATH de ton Terminal : d'où cette question.
    private static func askLoginShell() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let output = run(URL(fileURLWithPath: shell), ["-lc", "command -v claude"], timeout: 3)
        // On garde la dernière ligne qui ressemble à un chemin (le profil peut afficher d'autres choses).
        return output?.split(separator: "\n").map(String.init).last { $0.hasPrefix("/") }
    }

    /// « 2.1.332 (Claude Code) » → « 2.1.332 ».
    static func version(of url: URL) -> String? {
        run(url, ["--version"], timeout: 5)?.split(separator: " ").first.map(String.init)
    }

    /// Lance un petit programme et lit sa sortie, sans dépasser `timeout` secondes
    /// (un shell mal configuré ne doit pas bloquer la recherche). Jamais sur le fil principal.
    private static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate(); return nil }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    // MARK: Outils

    /// Vrai si `a` est plus ancienne que `b` (comparaison nombre par nombre : 2.1.99 < 2.1.267).
    static func compare(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    /// Variables d'environnement pour claude, avec un PATH raisonnable.
    static func environment(for executable: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = [executable.deletingLastPathComponent().path, "\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        return env
    }
}
