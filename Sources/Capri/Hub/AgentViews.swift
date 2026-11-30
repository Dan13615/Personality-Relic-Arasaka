import AppKit
import SwiftUI

// MARK: - La petite lumière

/// Cyan qui pulse = travaille, orange = attend ta permission, vert = fini, rouge = erreur.
struct AgentLightView: View {
    let light: AgentLight
    var size: CGFloat = 7
    @State private var dim = false

    static func color(_ light: AgentLight) -> Color {
        switch light {
        case .working: return Color(red: 0.2, green: 0.9, blue: 1.0)
        case .waiting: return Color(red: 1.0, green: 0.55, blue: 0.1)
        case .finished: return Theme.green
        case .idle: return Theme.dim
        case .error: return Color(red: 1.0, green: 0.25, blue: 0.3)
        }
    }

    var body: some View {
        let color = Self.color(light)
        Circle().fill(color)
            .frame(width: size, height: size)
            .shadow(color: light == .idle ? .clear : color, radius: 4)
            .opacity(light == .working && dim ? 0.35 : 1)
            .onAppear { startPulse() }
            .onChange(of: light) { _, _ in startPulse() }
    }

    private func startPulse() {
        dim = false
        guard light == .working else { return }
        withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { dim = true }
    }
}

// MARK: - Le lanceur

/// L'état du lanceur (un dossier, un prompt, les options).
@MainActor
final class LauncherModel: ObservableObject {
    let id = UUID()
    let folder: String
    let repo: GitRepoInfo?
    @Published var prompt = ""
    @Published var options: AgentOptions
    let models: [ClaudeModelInfo]
    /// Un autre agent de Capri travaille déjà ici : on conseille un worktree.
    let busyWarning: String?
    var onLaunch: (LauncherModel) -> Void = { _ in }
    var onCancel: () -> Void = {}

    init(folder: String, repo: GitRepoInfo?, options: AgentOptions, models: [ClaudeModelInfo], busyWarning: String?) {
        self.folder = folder
        self.repo = repo
        self.options = options
        self.models = models
        self.busyWarning = busyWarning
    }

    /// Les niveaux d'effort du modèle choisi (aucun pour Haiku).
    var efforts: [String] {
        if options.model.isEmpty { return models.first?.efforts ?? ["low", "medium", "high"] }
        return models.first { $0.value == options.model }?.efforts ?? []
    }

    var header: String {
        guard let repo else { return (folder as NSString).lastPathComponent }
        return "\(repo.name) · \(repo.branchLabel)"
    }

    var subheader: String {
        var text = (folder as NSString).abbreviatingWithTildeInPath
        if let repo {
            switch repo.kind {
            case .worktree: text += " · worktree de \(((repo.parentPath ?? "") as NSString).lastPathComponent)"
            case .submodule: text += " · sous-module de \(((repo.parentPath ?? "") as NSString).lastPathComponent)"
            case .main: break
            }
        }
        return text
    }
}

// MARK: - La vue d'avancée

/// Ce que fait l'agent, comme dans l'extension VS Code : texte, outils, diff, tâches, cartes d'autorisation.
struct AgentProgressView: View {
    @ObservedObject var agent: AgentRunner
    var onSend: (String) -> Void
    var onStop: () -> Void
    var onClose: () -> Void
    var onOpenVSCode: () -> Void
    var onTerminal: () -> Void
    var onRemove: () -> Void
    var rendering = false
    @State private var reply = ""
    static let size = CGSize(width: 560, height: 640)

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1)
            if !agent.tasks.isEmpty { taskList; Rectangle().fill(Theme.magenta.opacity(0.2)).frame(height: 1) }
            journal
            Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1)
            bottomBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 8) {
            AgentLightView(light: agent.light, size: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.title).font(Theme.mono(12.5, .bold)).foregroundStyle(Theme.text).lineLimit(1)
                Text(subtitle).font(Theme.mono(10)).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if !agent.isExternal { modeMenu }
            iconButton("⤢", help: "Ouvrir dans VS Code", action: onOpenVSCode)
            if !agent.isExternal {
                iconButton(">_", help: "Continuer dans le terminal", action: onTerminal)
                iconButton("🗑", help: "Fermer cet agent (la session reste reprenable)", action: onRemove)
            }
            iconButton("✕", help: "Fermer la vue", action: onClose)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    /// Le mode d'autorisation, changeable pendant la session (menu, ou Maj+Tab comme dans l'extension).
    private var modeMenu: some View {
        ZStack {
            Button("") { agent.cycleMode() }
                .keyboardShortcut(.tab, modifiers: .shift)
                .opacity(0).frame(width: 0, height: 0)
            Group {
                if rendering {
                    Text(AgentOptions.label(of: agent.mode) + " ▾")
                } else {
                    Menu {
                        ForEach(AgentOptions.modes.filter { !$0.value.isEmpty }, id: \.value) { mode in
                            Button((mode.value == agent.mode ? "✓ " : "") + mode.label) { agent.setMode(mode.value) }
                        }
                    } label: { Text(AgentOptions.label(of: agent.mode) + " ▾") }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
            .font(Theme.mono(10)).foregroundStyle(Theme.text)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().stroke(Theme.magenta.opacity(0.5)))
            .help("Mode d'autorisation (Maj+Tab pour changer)")
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let host = agent.hostLabel { parts.append("session " + host) }
        if let repo = agent.repo { parts.append("\(repo.name) · \(repo.branchLabel)") }
        if agent.workingDirectory != agent.folder { parts.append("worktree " + (agent.workingDirectory as NSString).lastPathComponent) }
        if !agent.options.model.isEmpty { parts.append(agent.options.model) }
        return parts.joined(separator: " · ")
    }

    private var taskList: some View {
        let done = agent.tasks.filter { $0.status == "completed" }.count
        return VStack(alignment: .leading, spacing: 3) {
            Text("TÂCHES \(done)/\(agent.tasks.count)").font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta)
            ForEach(agent.tasks) { task in
                HStack(spacing: 6) {
                    Text(task.status == "completed" ? "☑" : task.status == "in_progress" ? "◐" : "☐")
                        .foregroundStyle(task.status == "completed" ? Theme.green : task.status == "in_progress" ? AgentLightView.color(.working) : Theme.dim)
                    Text(task.subject).foregroundStyle(task.status == "completed" ? Theme.dim : Theme.text)
                        .strikethrough(task.status == "completed")
                }
                .font(Theme.mono(11))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    @ViewBuilder private var journal: some View {
        if rendering {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(agent.entries) { entry in row(entry).padding(.leading, entry.parent == nil ? 0 : 14) }
                if agent.light == .working { TypingIndicator() }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            scrollingJournal
        }
    }

    private var scrollingJournal: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(agent.entries) { entry in
                        row(entry).id(entry.id)
                            .padding(.leading, entry.parent == nil ? 0 : 14)
                    }
                    if agent.light == .working {
                        TypingIndicator().id("typing")
                    }
                }
                .padding(12)
            }
            .onChange(of: agent.entries.count) { _, _ in
                withAnimation { proxy.scrollTo(agent.light == .working ? "typing" : agent.entries.last?.id, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder private func row(_ entry: AgentEntry) -> some View {
        switch entry.kind {
        case .prompt:
            Text(entry.text).font(Theme.mono(12)).foregroundStyle(Theme.text)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.magenta.opacity(0.15)))
                .textSelection(.enabled)
        case .text:
            ClaudeMessageView(text: entry.text)
        case .tool:
            ToolRow(entry: entry)
        case .permission:
            PermissionCard(entry: entry) { choice, message in agent.answer(entry.id, with: choice, message: message) }
        case .result:
            VStack(alignment: .leading, spacing: 4) {
                // « Copier » sous la réponse finale de chaque tour (le dernier texte de Claude).
                if let final = finalAnswer(before: entry) { CopyButton(text: final, label: "⧉ Copier la réponse") }
                Text(entry.text).font(Theme.mono(11, .bold)).foregroundStyle(Theme.green)
            }
        case .error:
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.text).font(Theme.mono(11.5, .bold)).foregroundStyle(AgentLightView.color(.error))
                if !entry.detail.isEmpty { FoldableText(text: entry.detail) }
            }
        case .notice:
            Text(entry.text).font(Theme.mono(11)).foregroundStyle(Theme.amber)
        }
    }

    /// La réponse finale d'un tour : le dernier texte de Claude (hors sous-agents) avant le résultat.
    func finalAnswer(before result: AgentEntry) -> String? {
        Self.finalAnswer(in: agent.entries, before: result.id)
    }

    static func finalAnswer(in entries: [AgentEntry], before id: String) -> String? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries[..<index].last { $0.kind == .text && $0.parent == nil && !$0.text.isEmpty }?.text
    }

    /// Session externe : lecture seule tant qu'elle tourne ; au repos, « Continuer ici » (une copie).
    @ViewBuilder private var bottomBar: some View {
        if agent.isExternal && !agent.externalIdle {
            HStack(spacing: 8) {
                AgentLightView(light: agent.light)
                Text("En cours dans \(agent.hostLabel ?? "une autre app") · lecture seule")
                    .font(Theme.mono(11)).foregroundStyle(Theme.dim)
                Spacer()
                Button(action: onOpenVSCode) { Text("Ouvrir ↗").font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta) }
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
        } else {
            replyBar
        }
    }

    private var replyBar: some View {
        HStack(spacing: 8) {
            TextField(agent.isExternal ? "Continuer ici (une copie de la session)…" : agent.isRunning ? "Répondre à l'agent…" : "Relancer la session…",
                      text: $reply, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.mono(12))
                .foregroundStyle(Theme.text)
                .lineLimit(1...4)
                .onSubmit(send)
            if !agent.isExternal && (agent.light == .working || agent.light == .waiting) {
                Button(action: onStop) {
                    Text("■ Stop").font(Theme.mono(11, .bold)).foregroundStyle(AgentLightView.color(.error))
                }
                .buttonStyle(.plain)
                .help("Interrompt le tour en cours (un 2e clic ferme le programme)")
            }
            Button(action: send) {
                Text("↩").font(Theme.mono(13, .bold)).foregroundStyle(reply.isEmpty ? Theme.dim : Theme.magenta)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func send() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        reply = ""
        onSend(text)
    }

    private func iconButton(_ label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(label).font(Theme.mono(11, .bold)).foregroundStyle(Theme.dim) }
            .buttonStyle(.plain).help(help)
    }
}

/// Une ligne d'outil : icône, nom, cible, +/−, et le détail dépliable (diff ou sortie).
struct ToolRow: View {
    let entry: AgentEntry
    @State private var open = false

    static func icon(_ tool: String) -> String {
        switch tool {
        case "Bash": return "❯"
        case "Read": return "◉"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "✎"
        case "Grep", "Glob": return "⌕"
        case "WebFetch", "WebSearch": return "◍"
        case "Task", "Agent": return "⧉"
        default: return "⏺"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { if !entry.detail.isEmpty { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Text(Self.icon(entry.tool)).foregroundStyle(stateColor)
                    Text(entry.tool).fontWeight(.bold).foregroundStyle(Theme.text)
                    Text(entry.target).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.middle)
                    if entry.added > 0 { Text("+\(entry.added)").foregroundStyle(Theme.green) }
                    if entry.removed > 0 { Text("−\(entry.removed)").foregroundStyle(AgentLightView.color(.error)) }
                    if !entry.detail.isEmpty { Text(open ? "▴" : "▾").foregroundStyle(Theme.dim) }
                    Spacer(minLength: 0)
                }
                .font(Theme.mono(11))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { DiffText(text: entry.detail) }
        }
    }

    private var stateColor: Color {
        switch entry.state {
        case .running: return AgentLightView.color(.working)
        case .done: return Theme.green
        case .failed: return AgentLightView.color(.error)
        }
    }
}

/// Un diff (lignes « + » en vert, « − » en rouge) ou une sortie de commande.
struct DiffText: View {
    let text: String
    var body: some View {
        let lines = text.components(separatedBy: "\n").prefix(200)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : line)
                    .font(Theme.mono(10.5))
                    .foregroundStyle(line.hasPrefix("+ ") ? Theme.green : line.hasPrefix("- ") ? AgentLightView.color(.error) : Theme.text.opacity(0.8))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.4)))
    }
}

/// La carte d'autorisation, dans la vue d'avancée : la commande ou le diff, et trois boutons.
struct PermissionCard: View {
    let entry: AgentEntry
    var onAnswer: (String, String?) -> Void
    /// « Non, et dire quoi faire… » : un champ pour expliquer à Claude ce qu'il doit faire à la place.
    @State private var explaining = false
    @State private var explanation = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                AgentLightView(light: entry.answer == nil ? .waiting : .idle)
                Text(entry.text).font(Theme.mono(11.5, .bold)).foregroundStyle(Theme.text)
            }
            if !entry.detail.isEmpty { DiffText(text: entry.detail) }
            if let answer = entry.answer {
                Text("→ " + answer).font(Theme.mono(10.5)).foregroundStyle(Theme.dim)
            } else if explaining {
                HStack(spacing: 6) {
                    TextField("Que doit-il faire à la place ?", text: $explanation)
                        .textFieldStyle(.plain).font(Theme.mono(11.5)).foregroundStyle(Theme.text)
                        .onSubmit { onAnswer("Non", explanation) }
                    Button("Envoyer") { onAnswer("Non", explanation) }.buttonStyle(.plain)
                        .font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta)
                }
                .padding(6).background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
            } else {
                ButtonRow(buttons: entry.choices.enumerated().map { index, choice in
                    ChatButton(title: choice, isPrimary: index == 0) {
                        if choice.hasPrefix("Non, et") { explaining = true } else { onAnswer(choice, nil) }
                    }
                })
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).stroke(AgentLightView.color(.waiting).opacity(entry.answer == nil ? 0.8 : 0.25)))
    }
}
