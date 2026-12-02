import SwiftUI

// MARK: - Les sous-agents d'une session (outil Task / Agent de Claude Code)
//
// Quand Claude délègue une partie du travail, il appelle l'outil « Task » (ou « Agent » dans les
// versions récentes). Un sous-agent démarre alors, avec sa propre conversation. Dans le flux
// stream-json, tout ce que fait ce sous-agent porte `parent_tool_use_id` = l'identifiant de cet
// appel : c'est ce qui permet de dessiner un ARBRE (session → sous-agents → leurs sous-agents).
// Dans un transcript, ses lignes sont seulement marquées « isSidechain » : on voit le sous-agent
// (appel + résultat) mais pas le détail de ses actions.

struct AgentSubagent: Identifiable, Equatable {
    /// L'identifiant de l'appel d'outil Task/Agent.
    let id: String
    var description: String
    /// Le type demandé (« Explore », « general-purpose »…), "" s'il n'est pas précisé.
    var type: String
    var state: AgentEntry.ToolState
    /// L'appel parent si ce sous-agent a été lancé par un autre sous-agent (nil = par la session).
    var parent: String?
}

/// Construit la liste des sous-agents à partir des événements décodés (AgentStream.swift).
/// Une fonction « pure » : la même pour un agent de Capri (flux en direct) et pour une session
/// externe (transcript relu), et facile à tester.
enum SubagentTracker {
    static func isSubagentTool(_ name: String) -> Bool { name == "Task" || name == "Agent" }

    static func apply(_ event: AgentStreamEvent, to list: inout [AgentSubagent]) {
        switch event {
        case .toolUse(let id, let name, let input, let parent) where isSubagentTool(name):
            // Le même appel peut arriver deux fois (aperçu puis message complet) : on met à jour.
            let description = input["description"] as? String ?? "sous-agent"
            let type = input["subagent_type"] as? String ?? ""
            if let index = list.firstIndex(where: { $0.id == id }) {
                list[index].description = description
                list[index].type = type
            } else {
                // « sous-agent » = marque des transcripts, sans identifiant précis : on l'oublie.
                list.append(AgentSubagent(id: id, description: description, type: type, state: .running,
                                          parent: parent == "sous-agent" ? nil : parent))
            }
        case .toolResult(let id, _, let isError):
            if let index = list.firstIndex(where: { $0.id == id }) { list[index].state = isError ? .failed : .done }
        default:
            break
        }
    }

    /// Les sous-agents d'un transcript (fin du fichier) : pour l'arbre du radar, sans ouvrir de vue.
    static func scan(transcript lines: [[String: Any]]) -> [AgentSubagent] {
        var list: [AgentSubagent] = []
        for line in lines {
            for event in AgentStreamDecoder.decodeTranscript(line) { apply(event, to: &list) }
        }
        return list
    }

    /// L'ordre d'affichage en arbre : chaque sous-agent suivi de ses enfants, avec sa profondeur.
    static func flattened(_ list: [AgentSubagent]) -> [(agent: AgentSubagent, depth: Int)] {
        var result: [(AgentSubagent, Int)] = []
        let ids = Set(list.map(\.id))
        // Les racines : lancées par la session, ou dont le parent n'est pas dans la liste.
        func children(of parent: String?) -> [AgentSubagent] {
            guard let parent else { return list.filter { $0.parent.map { !ids.contains($0) } ?? true } }
            return list.filter { $0.parent == parent }
        }
        func visit(_ parent: String?, depth: Int) {
            for child in children(of: parent) where !result.contains(where: { $0.0.id == child.id }) {
                result.append((child, depth))
                if depth < 6 { visit(child.id, depth: depth + 1) }   // garde-fou contre une boucle
            }
        }
        visit(nil, depth: 0)
        return result
    }
}

/// Une ligne de sous-agent : ◐ en cours, ✓ fini, ✗ en erreur ; sa description et son type.
/// `detail` : un petit texte en plus (nombre d'actions, dernière action) quand on le connaît.
struct SubagentRow: View {
    let subagent: AgentSubagent
    var indent: String = ""
    var depth: Int = 0
    var detail: String = ""

    var body: some View {
        HStack(spacing: 5) {
            Text(indent + String(repeating: "  ", count: depth) + "└").foregroundStyle(Theme.dim)
            Text(symbol).foregroundStyle(color)
            Text(subagent.description).foregroundStyle(subagent.state == .running ? Theme.text : Theme.dim)
                .lineLimit(1)
            if !subagent.type.isEmpty { Text(subagent.type).font(Theme.mono(9)).foregroundStyle(Theme.magenta) }
            if !detail.isEmpty { Text(detail).font(Theme.mono(9)).foregroundStyle(Theme.dim).lineLimit(1) }
            Spacer(minLength: 0)
        }
        .font(Theme.mono(11))
        .help(subagent.type.isEmpty ? subagent.description : "\(subagent.description) (\(subagent.type))")
    }

    private var symbol: String {
        switch subagent.state {
        case .running: return "◐"
        case .done: return "✓"
        case .failed: return "✗"
        }
    }

    private var color: Color {
        switch subagent.state {
        case .running: return AgentLightView.color(.working)
        case .done: return Theme.green
        case .failed: return AgentLightView.color(.error)
        }
    }
}
