import Foundation

/// Les modèles Claude disponibles, tels que les annonce TON programme `claude` (rien d'écrit en dur).
///
/// On lui pose la question avec son protocole de contrôle : en mode `--input-format stream-json`,
/// la requête « initialize » répond avec la liste des modèles de ton compte et, pour chacun,
/// les niveaux d'effort qu'il accepte.
struct ClaudeModelInfo: Codable, Equatable {
    let value: String          // ce qu'on passe à --model (ex. "sonnet")
    let displayName: String    // ex. "Sonnet"
    let description: String    // ex. "Sonnet 5 · Efficient for routine tasks"
    let efforts: [String]      // niveaux acceptés par --effort (vide = pas réglable)
}

@MainActor
enum ClaudeCatalog {
    private static var cacheFile: URL { CapriSettings.supportDirectory.appendingPathComponent("claude-models.json") }

    /// La dernière liste connue (gardée sur disque, pour que le menu s'affiche tout de suite).
    static func cached() -> [ClaudeModelInfo] {
        guard let data = try? Data(contentsOf: cacheFile) else { return [] }
        return (try? JSONDecoder().decode([ClaudeModelInfo].self, from: data)) ?? []
    }

    /// Demande la liste à `claude` (quelques secondes), et la garde sur disque.
    static func refresh(settings: CapriSettings) async -> [ClaudeModelInfo]? {
        guard let executable = await ClaudeCLI.shared.findURL(settings: settings) else { return nil }
        let environment = ClaudeCLI.environment(for: executable)
        let workingDirectory = ClaudeBrain.workingDirectory
        let models: [ClaudeModelInfo]? = await Task.detached {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                                 "--setting-sources", "", "--tools", "", "--strict-mcp-config"]
            process.environment = environment
            process.currentDirectoryURL = workingDirectory
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let request = #"{"type":"control_request","request_id":"capri-models","request":{"subtype":"initialize"}}"# + "\n"
            input.fileHandleForWriting.write(Data(request.utf8))
            defer { process.terminate() }

            // On lit jusqu'à la réponse (15 s maximum).
            let deadline = Date().addingTimeInterval(15)
            var pending = Data()
            while Date() < deadline {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                for line in pending.split(separator: 0x0A) {
                    guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                          json["type"] as? String == "control_response",
                          let response = (json["response"] as? [String: Any])?["response"] as? [String: Any],
                          let list = response["models"] as? [[String: Any]] else { continue }
                    return list.compactMap { m -> ClaudeModelInfo? in
                        guard let value = m["value"] as? String else { return nil }
                        return ClaudeModelInfo(value: value,
                                               displayName: m["displayName"] as? String ?? value,
                                               description: m["description"] as? String ?? "",
                                               efforts: m["supportedEffortLevels"] as? [String] ?? [])
                    }
                }
            }
            return nil
        }.value
        if let models, let data = try? JSONEncoder().encode(models) { try? data.write(to: cacheFile) }
        return models
    }
}
