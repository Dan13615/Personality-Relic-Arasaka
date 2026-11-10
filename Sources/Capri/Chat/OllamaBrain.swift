import Foundation

/// Le cerveau local : Ollama, qui fait tourner un modèle directement sur ton Mac.
/// On lui parle en HTTP sur http://localhost:11434. Ici, c'est nous qui gardons l'historique.
///
/// Mode « discussion seulement » : pas d'outils ni de connecteurs (ils passent par Claude).
/// Pour lui donner les pouvoirs plus tard, il suffira d'envoyer `ToolRegistry.definitions`
/// dans le champ "tools" de /api/chat.
@MainActor
final class OllamaBrain: ChatBrain {
    var displayName: String { "Ollama" }

    nonisolated static let baseURL = URL(string: "http://localhost:11434")!
    /// Les réglages sont relus à chaque message : un changement de modèle s'applique tout de suite.
    private let settings: () -> CapriSettings
    /// Quand le modèle demandé n'est pas installé et qu'il n'y en a qu'un : on bascule dessus.
    var onModelSwitched: (String) -> Void = { _ in }
    /// L'historique : [["role": "user"/"assistant", "content": "…"]]
    private var history: [[String: String]] = []

    init(settings: @escaping () -> CapriSettings) {
        self.settings = settings
    }

    func reset() {
        history = []
    }

    /// Ajouté au prompt système en mode local : elle n'a pas ses pouvoirs ici.
    static let localModeNote = """

    ## Mode local (Ollama)
    En ce moment, tu tournes en local sur le Mac de Daniil, avec Ollama : tu n'as AUCUN pouvoir. Pas de rappels ni d'agenda, pas d'apps ni de Raccourcis, pas de fichiers, pas de navigateur ni de web, pas de mails ni de comptes connectés, pas de carnet ni de tâches. Si Daniil te demande une action, dis-le franchement et en une phrase, propose-lui de repasser sur le cerveau Claude (menu de Capri → Cerveau → Claude), et ne prétends JAMAIS l'avoir fait.
    """

    // MARK: - Modèles installés

    /// Ollama tourne-t-il ? Renvoie la liste des modèles installés, ou `nil` s'il ne répond pas.
    static func installedModels() async -> [String]? {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/tags"))
        request.timeoutInterval = 1.5
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        return parseTags(data)
    }

    /// Même chose, mais tout de suite (pour remplir le menu à son ouverture). 0,5 s maximum.
    nonisolated static func installedModelsNow() -> [String]? {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/tags"))
        request.timeoutInterval = 0.5
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: [String]?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            result = data.flatMap(parseTags)
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 0.6)
        return result
    }

    nonisolated static func parseTags(_ data: Data) -> [String]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return nil }
        return models.compactMap { $0["name"] as? String }.sorted()
    }

    /// Un modèle « cloud » d'Ollama (il tourne chez Ollama, pas sur le Mac) : nom en « -cloud » / « :cloud ».
    nonisolated static func isCloud(_ name: String) -> Bool {
        name.hasSuffix(":cloud") || name.contains("-cloud")
    }

    /// Le modèle est-il déjà chargé en mémoire ? (sinon, le premier message prend du temps)
    static func isLoaded(_ model: String) async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/ps"))
        request.timeoutInterval = 1
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else { return false }
        return models.contains { ($0["name"] as? String) == model || ($0["model"] as? String) == model }
    }

    /// Précharge le modèle (à l'ouverture de la bulle) : une requête avec seulement son nom.
    static func preload(_ model: String) {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/generate"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model])
        URLSession.shared.dataTask(with: request).resume()
    }

    // MARK: - Réponse

    func reply(to message: String, systemPrompt: String) -> AsyncThrowingStream<BrainEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    try await self.run(message: message, systemPrompt: systemPrompt, continuation: continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(message: String, systemPrompt: String,
                     continuation: AsyncThrowingStream<BrainEvent, Error>.Continuation) async throws {
        var model = settings().ollamaModel

        // Modèle pas choisi ou absent : un seul installé → on bascule dessus ; sinon, message clair.
        if let installed = await Self.installedModels(), !installed.contains(model) {
            if installed.count == 1 {
                model = installed[0]
                onModelSwitched(model)
                continuation.yield(.info("🧠 Modèle local réglé sur « \(model) » (le seul installé)"))
            } else {
                throw BrainError.ollamaModelMissing(requested: model, installed: installed)
            }
        }

        // Premier message : le modèle doit être chargé en mémoire (17 Go = plusieurs secondes).
        if !(await Self.isLoaded(model)) {
            continuation.yield(.info("⏳ Je charge mon cerveau local… (la première fois, c'est long)"))
        }

        // Les 12 derniers échanges seulement : au-delà du contexte, Ollama couperait le DÉBUT,
        // c'est-à-dire sa personnalité.
        let messages = [["role": "system", "content": systemPrompt + Self.localModeNote]] + history.suffix(24)
            + [["role": "user", "content": message]]
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        // Pas de délai court ici : Ollama n'envoie rien pendant qu'il charge le modèle.
        request.timeoutInterval = max(settings().timeoutSeconds, 600)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": messages,
            "stream": true,
            "think": false,   // pas de raisonnement à voix haute : il casserait la balise d'humeur
            "options": ["num_ctx": settings().ollamaContext],   // sinon 4096 : la personnalité serait tronquée
        ] as [String: Any])

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await URLSession.shared.bytes(for: request)
        } catch {
            throw BrainError.ollamaUnavailable("Connexion à \(Self.baseURL.absoluteString) impossible : \(error.localizedDescription)")
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 404, let installed = await Self.installedModels() {
                throw BrainError.ollamaModelMissing(requested: model, installed: installed)
            }
            throw BrainError.ollamaUnavailable("Ollama a répondu \(http.statusCode).")
        }

        // Réponse en NDJSON : une ligne JSON par morceau, {"message": {"content": "…"}, "done": false}
        var full = ""
        var filter = ThinkFilter()
        for try await line in bytes.lines {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let error = json["error"] as? String { throw BrainError.ollamaUnavailable(error) }
            if let piece = (json["message"] as? [String: Any])?["content"] as? String, !piece.isEmpty {
                let visible = filter.feed(piece)
                if !visible.isEmpty {
                    full += visible
                    continuation.yield(.text(visible))
                }
            }
            if json["done"] as? Bool == true {
                // Mesures d'Ollama (en nanosecondes), utiles pour régler la taille du contexte.
                let prompt = json["prompt_eval_count"] as? Int ?? 0
                let generated = json["eval_count"] as? Int ?? 0
                let seconds = Double(json["eval_duration"] as? Int ?? 0) / 1e9
                log.notice("Ollama \(model, privacy: .public) : prompt \(prompt) jetons / contexte \(self.settings().ollamaContext), \(generated) jetons générés à \(seconds > 0 ? Double(generated) / seconds : 0, format: .fixed(precision: 1)) jetons/s, chargement \(Double(json["load_duration"] as? Int ?? 0) / 1e9, format: .fixed(precision: 1)) s")
            }
        }
        let rest = filter.finish()
        if !rest.isEmpty {
            full += rest
            continuation.yield(.text(rest))
        }
        history.append(["role": "user", "content": message])
        history.append(["role": "assistant", "content": full])
    }
}

/// Retire les blocs <think>…</think> d'un texte qui arrive par morceaux,
/// même si une balise est coupée entre deux morceaux (« <thi » puis « nk> »).
struct ThinkFilter {
    private var buffer = ""
    private var insideThink = false

    /// À la fin : rend ce qui attendait encore (sauf si on était dans un bloc de réflexion).
    mutating func finish() -> String {
        defer { buffer = "" }
        return insideThink ? "" : buffer
    }

    mutating func feed(_ chunk: String) -> String {
        buffer += chunk
        var output = ""
        while true {
            if insideThink {
                guard let end = buffer.range(of: "</think>") else {
                    // On garde seulement la fin, au cas où « </think> » serait coupé.
                    buffer = String(buffer.suffix(7))
                    return output
                }
                buffer = String(buffer[end.upperBound...])
                insideThink = false
            } else {
                if let start = buffer.range(of: "<think>") {
                    output += buffer[..<start.lowerBound]
                    buffer = String(buffer[start.upperBound...])
                    insideThink = true
                    continue
                }
                // Un début possible de « <think> » en fin de morceau : on attend la suite.
                var keep = 0
                for length in stride(from: min(6, buffer.count), through: 1, by: -1) where "<think>".hasPrefix(String(buffer.suffix(length))) {
                    keep = length
                    break
                }
                output += buffer.dropLast(keep)
                buffer = String(buffer.suffix(keep))
                return output
            }
        }
    }
}
