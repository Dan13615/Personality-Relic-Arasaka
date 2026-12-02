import Foundation

// MARK: - Lire et décoder le flux « stream-json » de `claude`
//
// Ce fichier ne fait QUE de la traduction : des octets → des lignes JSON → des événements Swift
// bien typés (`AgentStreamEvent`). Il ne sait rien de l'affichage.
// L'état affiché (le journal, la lumière, les tâches…) est dans AgentRunner.swift, qui reçoit
// ces événements et décide quoi en faire.
//
// Pourquoi séparer ? Le format de `claude` change de temps en temps : tout ce qui dépend de ses
// noms de champs (« content_block_delta », « tool_use_id »…) est rangé ici, au même endroit.
// Et un décodeur sans état d'interface se teste facilement (on lui donne du JSON, on regarde ce qui sort).

/// Découpe un flux d'octets en lignes JSON complètes.
/// Le programme écrit un objet JSON par ligne, mais les octets arrivent par paquets de taille
/// quelconque : une ligne peut être coupée en deux. On garde le morceau incomplet pour la suite.
struct StreamJSONLines {
    private var buffer = Data()

    /// Ajoute des octets et rend les objets JSON des lignes désormais complètes.
    mutating func feed(_ data: Data) -> [[String: Any]] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)
        var objects: [[String: Any]] = []
        while let newline = buffer.firstIndex(of: 0x0A) {   // 0x0A = « \n »
            let line = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[(newline + 1)...])
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { objects.append(object) }
        }
        return objects
    }
}

/// Ce qui peut arriver dans une session, dans un vocabulaire à nous.
/// `parent` = l'identifiant de l'appel d'outil « Task/Agent » qui a lancé un sous-agent
/// (nil pour la conversation principale).
enum AgentStreamEvent {
    /// Le programme démarre : le dossier où il travaille vraiment (un worktree, parfois).
    case started(cwd: String)
    /// Claude Code a trouvé un nom pour la session.
    case titleChanged(String)
    /// Le résumé « où j'en suis » de fin de tour.
    case turnSummary(String)
    /// Le CLI demande la permission d'utiliser un outil (« can_use_tool »).
    case permissionRequest(requestID: String, request: [String: Any])
    /// Un bloc de texte commence (il va arriver morceau par morceau).
    case textStarted(parent: String?)
    /// Un morceau de texte.
    case textDelta(String, parent: String?)
    /// Le texte complet d'un bloc (remplace les morceaux reçus avant).
    case text(String, parent: String?)
    /// Claude appelle un outil.
    case toolUse(id: String, name: String, input: [String: Any], parent: String?)
    /// Le résultat d'un outil.
    case toolResult(id: String, output: String, isError: Bool)
    /// Un message tapé par l'utilisateur (seulement dans les transcripts : au fil de l'eau, on le connaît déjà).
    case userPrompt(String)
    /// Fin d'un tour : le texte final, la durée (si le CLI la donne), le coût, et si c'est une erreur.
    case turnEnded(result: String, durationMs: Double?, cost: Double?, isError: Bool)
}

enum AgentStreamDecoder {
    /// Une ligne du flux stream-json (sortie de `claude -p --output-format stream-json`)
    /// → l'identifiant de session qu'elle porte, et ses événements (zéro, un ou plusieurs).
    static func decode(_ json: [String: Any]) -> (sessionID: String?, events: [AgentStreamEvent]) {
        let type = json["type"] as? String ?? ""
        let subtype = json["subtype"] as? String ?? ""
        let sessionID = json["session_id"] as? String
        var events: [AgentStreamEvent] = []
        switch (type, subtype) {
        case ("system", "init"):
            if let cwd = json["cwd"] as? String { events.append(.started(cwd: cwd)) }
        case ("system", "session_title_changed"):
            if let title = json["title"] as? String, !title.isEmpty { events.append(.titleChanged(title)) }
        case ("system", "post_turn_summary"):
            if let detail = json["status_detail"] as? String { events.append(.turnSummary(detail)) }
        case ("control_request", _):
            let request = json["request"] as? [String: Any] ?? [:]
            if request["subtype"] as? String == "can_use_tool", let requestID = json["request_id"] as? String {
                events.append(.permissionRequest(requestID: requestID, request: request))
            }
        case ("stream_event", _):
            events += streamEvents(json["event"] as? [String: Any] ?? [:], parent: json["parent_tool_use_id"] as? String)
        case ("assistant", _):
            events += assistantBlocks(json, parent: json["parent_tool_use_id"] as? String)
        case ("user", _):
            events += toolResults((json["message"] as? [String: Any])?["content"])
        case ("result", _):
            events.append(.turnEnded(result: json["result"] as? String ?? "",
                                     durationMs: json["duration_ms"] as? Double,
                                     cost: json["total_cost_usd"] as? Double,
                                     isError: (json["is_error"] as? Bool ?? false) || subtype.hasPrefix("error")))
        default:
            break
        }
        return (sessionID, events)
    }

    /// Une ligne du transcript JSONL d'une session (~/.claude/projects/…, format interne de Claude Code :
    /// on ne lit que ce qu'on sait afficher, le reste est ignoré).
    static func decodeTranscript(_ line: [String: Any]) -> [AgentStreamEvent] {
        // Les lignes d'un sous-agent sont marquées « isSidechain » (sans l'identifiant de l'appel).
        let parent: String? = (line["isSidechain"] as? Bool ?? false) ? "sous-agent" : nil
        switch line["type"] as? String {
        case "ai-title":
            if let title = line["aiTitle"] as? String, !title.isEmpty { return [.titleChanged(title)] }
            return []
        case "user":
            if line["isMeta"] as? Bool == true { return [] }
            let content = (line["message"] as? [String: Any])?["content"]
            var texts: [String] = []
            if let text = content as? String { texts = [text] }
            var events: [AgentStreamEvent] = []
            for block in content as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "text": texts.append(block["text"] as? String ?? "")
                case "tool_result":
                    events.append(.toolResult(id: block["tool_use_id"] as? String ?? "", output: text(of: block["content"]),
                                              isError: block["is_error"] as? Bool ?? false))
                default: break
                }
            }
            // Les blocs « techniques » (<ide_opened_file>, <system-reminder>…) ne sont pas ton prompt.
            let prompt = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("<") }.joined(separator: "\n\n")
            if !prompt.isEmpty, parent == nil { events.append(.userPrompt(prompt)) }
            return events
        case "assistant":
            return assistantBlocks(line, parent: parent)
        default:
            return []
        }
    }

    /// Les morceaux de texte pendant qu'il écrit (--include-partial-messages).
    private static func streamEvents(_ event: [String: Any], parent: String?) -> [AgentStreamEvent] {
        switch event["type"] as? String {
        case "content_block_start":
            if (event["content_block"] as? [String: Any])?["type"] as? String == "text" { return [.textStarted(parent: parent)] }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any] ?? [:]
            if delta["type"] as? String == "text_delta", let piece = delta["text"] as? String { return [.textDelta(piece, parent: parent)] }
        default:
            break
        }
        return []
    }

    /// Un message complet de Claude : ses blocs de texte et ses appels d'outils, dans l'ordre.
    private static func assistantBlocks(_ json: [String: Any], parent: String?) -> [AgentStreamEvent] {
        ((json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []).compactMap { block in
            switch block["type"] as? String {
            case "text":
                return .text(block["text"] as? String ?? "", parent: parent)
            case "tool_use":
                return .toolUse(id: block["id"] as? String ?? UUID().uuidString, name: block["name"] as? String ?? "?",
                                input: block["input"] as? [String: Any] ?? [:], parent: parent)
            default:
                return nil
            }
        }
    }

    private static func toolResults(_ content: Any?) -> [AgentStreamEvent] {
        (content as? [[String: Any]] ?? []).filter { $0["type"] as? String == "tool_result" }.map { block in
            .toolResult(id: block["tool_use_id"] as? String ?? "", output: text(of: block["content"]),
                        isError: block["is_error"] as? Bool ?? false)
        }
    }

    /// Le contenu d'un résultat d'outil : du texte simple, ou une liste de blocs dont on garde le texte.
    static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}
