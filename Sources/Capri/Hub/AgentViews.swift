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
        case .interrupted: return Color(red: 0.65, green: 0.45, blue: 1.0)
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
    /// Fichiers joints au prompt (voir Attachments.swift).
    @Published var attachments: [URL] = []
    @Published var options: AgentOptions
    let models: [ClaudeModelInfo]
    /// Un autre agent de Capri travaille déjà ici : on conseille un worktree.
    let busyWarning: String?
    var onLaunch: (LauncherModel) -> Void = { _ in }
    var onCancel: () -> Void = {}

    /// Discussion d'un projet : son nom, son workspace et ses autres dépôts (--add-dir).
    var projectName: String?
    var projectFile: String?
    var extraDirectories: [String] = []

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
        if let projectName { return "Projet \(projectName)" + (repo.map { " · \($0.name) · \($0.branchLabel)" } ?? "") }
        guard let repo else { return (folder as NSString).lastPathComponent }
        return "\(repo.name) · \(repo.branchLabel)"
    }

    var subheader: String {
        var text = (folder as NSString).abbreviatingWithTildeInPath
        if !extraDirectories.isEmpty {
            text += " + " + extraDirectories.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        }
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
    /// Le texte et les fichiers joints.
    var onSend: (String, [URL]) -> Void
    var onStop: () -> Void
    var onClose: () -> Void
    var onOpenVSCode: () -> Void
    var onTerminal: () -> Void
    var onRemove: () -> Void
    var rendering = false
    /// Panneau agrandi : les messages dans une colonne centrée (lisible), pas sur toute la largeur.
    var wide = false
    @State private var reply = ""
    @State private var files: [URL] = []
    /// « Discussion » ou « Changements » (ce que l'agent a modifié, voir AgentChanges.swift).
    @State private var showChanges = false
    static let size = CGSize(width: 560, height: 640)

    var body: some View {
        VStack(spacing: 0) {
            header
            if !agent.isExternal { viewSwitch }
            Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1)
            if showChanges {
                ChangesHost(agent: agent, busy: agent.light == .working || agent.light == .waiting, rendering: rendering).column(wide)
            } else {
                if !agent.tasks.isEmpty { taskList.column(wide); Rectangle().fill(Theme.magenta.opacity(0.2)).frame(height: 1) }
                if !agent.subagents.isEmpty { subagentTree.column(wide); Rectangle().fill(Theme.magenta.opacity(0.2)).frame(height: 1) }
                journal
                Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1)
                bottomBar.column(wide)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Deux vues pour un agent : sa discussion, ou les fichiers qu'il a changés.
    private var viewSwitch: some View {
        HStack(spacing: 4) {
            ForEach([false, true], id: \.self) { changesTab in
                Button { showChanges = changesTab } label: {
                    Text(changesTab ? "Changements" : "Discussion")
                        .font(Theme.mono(10.5, showChanges == changesTab ? .bold : .regular))
                        .foregroundStyle(showChanges == changesTab ? Theme.magenta : Theme.dim)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(Capsule().fill(showChanges == changesTab ? Theme.magenta.opacity(0.15) : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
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
            IconButton("arrow.up.forward.app", help: "Ouvrir dans VS Code", action: onOpenVSCode)
            if !agent.isExternal {
                IconButton("terminal", help: "Continuer dans le terminal", action: onTerminal)
                IconButton("trash", help: "Fermer cet agent et le retirer du hub (la session reste reprenable)", action: onRemove)
            }
            IconButton("xmark", help: "Masquer le panneau (Échap)", action: onClose)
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
            .font(Theme.mono(11.5)).foregroundStyle(Theme.text)
            .padding(.horizontal, 10).frame(minHeight: 28)
            .background(Capsule().stroke(Theme.magenta.opacity(0.5)))
            .contentShape(Capsule())
            .help("Mode d'autorisation (Maj+Tab pour changer)")
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let host = agent.hostLabel { parts.append("session " + host) }
        if let repo = agent.repo { parts.append("\(repo.name) · \(repo.branchLabel)") }
        if agent.workingDirectory != agent.folder { parts.append("worktree " + (agent.workingDirectory as NSString).lastPathComponent) }
        if !agent.options.model.isEmpty { parts.append(agent.options.model) }
        if agent.sessionUsage.turns > 0 { parts.append(agent.sessionUsage.label) }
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

    /// L'arbre des sous-agents (outil Task/Agent) : en cours en couleur, finis en gris.
    private var subagentTree: some View {
        let running = agent.subagents.filter { $0.state == .running }.count
        return VStack(alignment: .leading, spacing: 3) {
            Text(running > 0 ? "SOUS-AGENTS · \(running) EN COURS / \(agent.subagents.count)" : "SOUS-AGENTS \(agent.subagents.count)")
                .font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta)
            ForEach(SubagentTracker.flattened(agent.subagents), id: \.agent.id) { item in
                SubagentRow(subagent: item.agent, depth: item.depth, detail: activity(of: item.agent))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    /// « 12 actions · Read App.swift » : ce que fait un sous-agent (connu seulement en direct,
    /// pas dans un transcript relu).
    private func activity(of subagent: AgentSubagent) -> String {
        let tools = agent.entries.filter { $0.parent == subagent.id && $0.kind == .tool }
        guard let last = tools.last else { return "" }
        let count = tools.count > 1 ? "\(tools.count) actions · " : ""
        return count + last.tool + (last.target.isEmpty ? "" : " " + String(last.target.prefix(40)))
    }

    @ViewBuilder private var journal: some View {
        if rendering {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(agent.entries) { entry in row(entry).padding(.leading, entry.parent == nil ? 0 : 14) }
                if agent.light == .working { TypingIndicator() }
                Spacer(minLength: 0)
            }
            .padding(12)
            .column(wide)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            scrollingJournal
        }
    }

    /// Le journal qui défile. Règles (voir JournalScroll) :
    /// - à l'ouverture, on arrive en BAS (les derniers messages) ;
    /// - en revenant sur un onglet, on retrouve l'endroit où on lisait ;
    /// - pendant que l'agent écrit, on suit le bas seulement si on y était déjà.
    /// (Bug du 3 décembre : une ScrollView commence par défaut en HAUT, et la vue est recréée à
    /// chaque ouverture d'onglet ; on ne descendait qu'à l'arrivée d'un nouveau message.)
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
                    Color.clear.frame(height: 1).id(JournalScroll.bottomID)
                }
                .scrollTargetLayout()
                .padding(12)
                .column(wide)
            }
            // Le premier affichage part du bas (avant même qu'on ne demande quoi que ce soit).
            .defaultScrollAnchor(agent.scrollMemory.pinnedToBottom ? .bottom : .top)
            .scrollPosition(id: Binding(get: { agent.scrollMemory.topID }, set: { agent.scrollMemory.topID = $0 }), anchor: .top)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                JournalScroll.isAtBottom(offset: geometry.contentOffset.y, visible: geometry.containerSize.height,
                                         content: geometry.contentSize.height)
            } action: { _, atBottom in
                agent.scrollMemory.pinnedToBottom = atBottom
            }
            .onAppear {
                // L'historique se charge parfois juste après (transcript, session restaurée) : on
                // vise la bonne place maintenant ET un instant plus tard.
                let target = JournalScroll.initialTarget(memory: agent.scrollMemory)
                proxy.scrollTo(target.id, anchor: target.anchor)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { proxy.scrollTo(target.id, anchor: target.anchor) }
            }
            .onChange(of: agent.entries.count) { _, _ in
                guard agent.scrollMemory.pinnedToBottom else { return }   // il lit plus haut : on ne le ramène pas
                withAnimation { proxy.scrollTo(JournalScroll.bottomID, anchor: .bottom) }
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
        case .question:
            QuestionCard(entry: entry, interactive: agent.isPending(entry.id), external: agent.isExternal) { answers in agent.answerQuestions(entry.id, answers: answers) }
        case .plan:
            PlanCard(entry: entry) { choice, feedback in agent.answerPlan(entry.id, choice: choice, feedback: feedback) }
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
        if agent.liveElsewhere {
            // Rouverte dans VS Code (ou ailleurs) : jamais deux programmes sur la même session.
            HStack(spacing: 8) {
                AgentLightView(light: .working)
                Text("Rouverte ailleurs (VS Code…) · lecture seule ici").font(Theme.mono(11)).foregroundStyle(Theme.dim)
                Spacer()
                Button(action: onOpenVSCode) { Text("Ouvrir ↗").font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta) }
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
        } else if agent.light == .interrupted && !agent.isRunning {
            VStack(spacing: 6) {
                Button { onSend("Continue là où tu t'es arrêtée.", []) } label: {
                    Text("▶ Reprendre").font(Theme.mono(11.5, .bold)).foregroundStyle(Theme.background)
                        .padding(.horizontal, 14).padding(.vertical, 5)
                        .background(Capsule().fill(AgentLightView.color(.interrupted)))
                }
                .buttonStyle(.plain)
                .help("Relance la session là où elle s'était arrêtée (--resume)")
                replyBar
            }
            .padding(.top, 6)
        } else if agent.isExternal && !agent.externalIdle {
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
        VStack(alignment: .leading, spacing: 4) {
            if !files.isEmpty && !rendering { AttachmentBar(files: $files, compact: true).padding(.horizontal, 12).padding(.top, 6) }
            replyRow
        }
        .acceptsFileDrop($files)
    }

    private var replyRow: some View {
        HStack(spacing: 8) {
            if !rendering {
                IconButton("paperclip", help: "Joindre des fichiers (ou glisse-les ici)", tint: Theme.dim, size: 16) {
                    for url in PromptAttachments.pick() where !files.contains(url) { files.append(url) }
                }
            }
            // Entrée = nouvelle ligne, ⌘↩ = envoyer (comme dans l'extension).
            Group {
                if rendering {
                    Text(reply.isEmpty ? "Répondre à l'agent… (⌘↩ pour envoyer)" : reply).font(Theme.mono(12)).foregroundStyle(Theme.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    GrowingField(text: $reply,
                                 placeholder: (agent.isExternal ? "Continuer ici (une copie de la session)…" : agent.isRunning ? "Répondre à l'agent…" : "Relancer la session…") + "  ⌘↩",
                                 maxHeight: 120,
                                 onPasteFiles: { urls in for url in urls where !files.contains(url) { files.append(url) } },
                                 onCommit: send)
                }
            }
            if !agent.isExternal && (agent.light == .working || agent.light == .waiting) {
                Button(action: onStop) {
                    Label("Stop", systemImage: "stop.circle.fill").font(Theme.mono(12.5, .bold))
                        .foregroundStyle(AgentLightView.color(.error))
                        .padding(.horizontal, 8).frame(height: 28)
                        .background(RoundedRectangle(cornerRadius: 7).stroke(AgentLightView.color(.error).opacity(0.6)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Interrompt le tour en cours (un 2e clic ferme le programme)")
            }
            IconButton("arrow.up.circle.fill", help: "Envoyer (↩)", tint: reply.isEmpty ? Theme.dim : Theme.magenta, size: 20, action: send)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func send() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let joined = files
        reply = ""
        files = []
        onSend(text, joined)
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
                    GrowingField(text: $explanation, placeholder: "Que doit-il faire à la place ?  ⌘↩", fontSize: 11.5, maxHeight: 90) {
                        onAnswer("Non", explanation)
                    }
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


/// Les questions de Claude (AskUserQuestion), comme dans l'extension : chaque question avec ses
/// options (un seul choix, ou plusieurs si la question le permet), « Autre… » pour écrire ta
/// propre réponse, puis « Répondre ». « Passer » laisse Claude continuer sans réponse.
struct QuestionCard: View {
    let entry: AgentEntry
    /// Vrai seulement quand CET agent attend ta réponse (pas pour une session en lecture seule).
    var interactive = true
    var external = false
    var onAnswer: ([String: String]?) -> Void
    @State private var picked: [String: Set<String>] = [:]
    @State private var other: [String: String] = [:]

    private func answer(for question: AgentQuestion) -> String? {
        let typed = other[question.question]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let chosen = question.options.map(\.label).filter { picked[question.question]?.contains($0) == true }
        let all = chosen + (typed.isEmpty ? [] : [typed])
        return all.isEmpty ? nil : all.joined(separator: ", ")
    }

    private var complete: Bool { entry.questions.allSatisfy { answer(for: $0) != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                AgentLightView(light: interactive ? .waiting : .idle)
                Text(entry.text).font(Theme.mono(11.5, .bold)).foregroundStyle(Theme.text)
            }
            if !interactive {
                // Déjà répondu, ou session VS Code en lecture seule : les questions et la réponse.
                ForEach(entry.questions) { q in
                    Text("• " + q.question).font(Theme.mono(10.5)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                }
                Text("→ " + (entry.answer ?? (external ? "en attente de réponse dans VS Code…" : "pas de réponse"))).font(Theme.mono(10.5, .bold))
                    .foregroundStyle(entry.answer == nil ? Theme.dim : Theme.green)
            } else {
                ForEach(entry.questions) { q in questionView(q) }
                HStack(spacing: 8) {
                    Button { onAnswer(Dictionary(uniqueKeysWithValues: entry.questions.compactMap { q in answer(for: q).map { (q.question, $0) } })) } label: {
                        Text("Envoyer").font(Theme.mono(11, .bold)).foregroundStyle(Theme.background)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(Capsule().fill(complete ? Theme.magenta : Theme.dim))
                    }
                    .buttonStyle(.plain)
                    .disabled(!complete)
                    Button("Ignorer") { onAnswer(nil) }.buttonStyle(.plain).font(Theme.mono(11)).foregroundStyle(Theme.dim)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).stroke(AgentLightView.color(.waiting).opacity(interactive ? 0.8 : 0.25)))
    }

    private func questionView(_ q: AgentQuestion) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if !q.header.isEmpty { Text(q.header.uppercased()).font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta) }
            Text(MessageRow.markdown(q.question)).font(Theme.mono(12, .bold)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            ForEach(q.options, id: \.label) { option in
                let selected = picked[q.question]?.contains(option.label) == true
                Button {
                    var set = picked[q.question] ?? []
                    if q.multiSelect { if selected { set.remove(option.label) } else { set.insert(option.label) } }
                    else { set = [option.label]; other[q.question] = "" }
                    picked[q.question] = set
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(q.multiSelect ? (selected ? "☑" : "☐") : (selected ? "◉" : "○"))
                            .foregroundStyle(selected ? Theme.magenta : Theme.dim)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label).font(Theme.mono(11.5, selected ? .bold : .regular)).foregroundStyle(Theme.text)
                            if !option.description.isEmpty {
                                Text(option.description).font(Theme.mono(10)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.magenta.opacity(0.18) : Color.black.opacity(0.25)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            GrowingField(text: Binding(get: { other[q.question] ?? "" }, set: { value in
                other[q.question] = value
                if !q.multiSelect, !value.isEmpty { picked[q.question] = [] }
            }), placeholder: "Autre…", fontSize: 11, maxHeight: 80) {
                // ⌘↩ dans « Autre… » envoie les réponses, si toutes les questions en ont une.
                if complete { onAnswer(Dictionary(uniqueKeysWithValues: entry.questions.compactMap { q in answer(for: q).map { (q.question, $0) } })) }
            }
            .padding(6).background(RoundedRectangle(cornerRadius: 6).stroke(Theme.dim.opacity(0.4)))
        }
    }
}


/// Le plan proposé par Claude (mode Plan), en Markdown, avec les choix de l'extension :
/// passer à l'action en acceptant les modifs, ou en les validant une à une, ou continuer à planifier.
struct PlanCard: View {
    let entry: AgentEntry
    var onAnswer: (String, String?) -> Void
    @State private var feedback = ""
    @State private var keepPlanning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                AgentLightView(light: entry.answer == nil && !entry.choices.isEmpty ? .waiting : .idle)
                Text(entry.text).font(Theme.mono(11.5, .bold)).foregroundStyle(Theme.text)
            }
            MarkdownText(text: entry.detail)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.3)))
            if let answer = entry.answer {
                Text("→ " + answer).font(Theme.mono(10.5, .bold)).foregroundStyle(Theme.green)
            } else if keepPlanning {
                HStack(spacing: 6) {
                    GrowingField(text: $feedback, placeholder: "Qu'est-ce qu'il doit revoir ?  ⌘↩", fontSize: 11.5, maxHeight: 90) {
                        onAnswer(AgentGate.planChoices[2], feedback)
                    }
                    Button("Envoyer") { onAnswer(AgentGate.planChoices[2], feedback) }.buttonStyle(.plain)
                        .font(Theme.mono(11, .bold)).foregroundStyle(Theme.magenta)
                }
                .padding(6).background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
            } else if !entry.choices.isEmpty {
                ButtonRow(buttons: entry.choices.enumerated().map { index, choice in
                    ChatButton(title: choice, isPrimary: index == 0) {
                        if index == 2 { keepPlanning = true } else { onAnswer(choice, nil) }
                    }
                })
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).stroke(AgentLightView.color(.waiting).opacity(entry.answer == nil && !entry.choices.isEmpty ? 0.8 : 0.25)))
    }
}


extension View {
    /// Panneau agrandi : une colonne centrée d'au plus 980 points (comme une page), pour que les
    /// lignes restent lisibles ; à droite (panneau étroit), rien ne change.
    @ViewBuilder func column(_ wide: Bool) -> some View {
        if wide { frame(maxWidth: 980).frame(maxWidth: .infinity) } else { self }
    }
}

/// La position de lecture d'un journal d'agent (règles testées dans le hub-selftest).
enum JournalScroll {
    static let bottomID = "journal-bottom"

    struct Memory: Equatable {
        /// Vrai tant qu'on est en bas : les nouveaux messages font alors défiler.
        var pinnedToBottom = true
        /// L'entrée en haut de l'écran, pour revenir au même endroit.
        var topID: String?
    }

    /// « En bas » à 40 points près (la dernière ligne peut grandir pendant qu'il écrit).
    static func isAtBottom(offset: CGFloat, visible: CGFloat, content: CGFloat) -> Bool {
        content <= visible || offset + visible >= content - 40
    }

    /// Où aller à l'ouverture : en bas si on y était (ou première ouverture), sinon là où on lisait.
    static func initialTarget(memory: Memory) -> (id: String, anchor: UnitPoint) {
        if !memory.pinnedToBottom, let top = memory.topID { return (top, .top) }
        return (bottomID, .bottom)
    }
}
