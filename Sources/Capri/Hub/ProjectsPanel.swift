import AppKit
import Combine
import SwiftUI

// MARK: - Le panneau des projets (à GAUCHE)
//
// Même fenêtre que le panneau des discussions (EdgePanel), collée au bord gauche.
// On y voit les projets (= workspaces VS Code, voir Projects.swift), l'état de leurs dépôts
// (branche, modifications, avance/retard, worktrees, PR/CI), leurs discussions et leur coût,
// et on peut créer, modifier, supprimer un projet, l'ouvrir dans VS Code ou y lancer une discussion.

@MainActor
final class ProjectsModel: ObservableObject {
    @Published private(set) var projects: [CapriProject] = []
    /// Les dépôts trouvés dans le dossier des projets.
    @Published private(set) var repositories: [String] = []
    /// L'état git de chaque dépôt (lu en arrière-plan).
    @Published private(set) var info: [String: GitRepoInfo] = [:]
    @Published private(set) var meta: [String: ProjectStore.Meta] = ProjectStore.loadMeta()
    @Published private(set) var loading = false
    @Published var expanded = false
    /// Le formulaire « Nouveau projet » ou « Modifier » (nil = fermé).
    @Published var editor: ProjectEditor?
    @Published var notice: String?

    var root: () -> String = { "~/Project" }
    var workspacesDirectory: () -> String = { "~/Project/Workspaces" }

    func refresh() {
        guard !loading else { return }
        loading = true
        let root = root(), workspaces = workspacesDirectory()
        Task.detached(priority: .utility) {
            let projects = ProjectStore.load(root: root, workspaces: workspaces)
            let repos = ProjectStore.repositories(root: root)
            // L'état git : les dépôts trouvés ET ceux des projets (un workspace peut pointer ailleurs).
            var info: [String: GitRepoInfo] = [:]
            for path in Set(repos + projects.flatMap(\.folders)) { if let repo = Git.info(for: path) { info[path] = repo } }
            let found = (projects, repos, info)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.projects = found.0
                self.repositories = found.1
                self.info = found.2
                self.loading = false
            }
        }
    }

    /// Pour les rendus PNG du hub-selftest : des données données à la main.
    func preview(projects: [CapriProject], repositories: [String], info: [String: GitRepoInfo], meta: [String: ProjectStore.Meta] = [:]) {
        self.projects = projects
        self.repositories = repositories
        self.info = info
        self.meta = meta
    }

    func mainRepo(of project: CapriProject) -> String? { project.workingDirectory(main: meta[project.id]?.mainRepo) }

    /// Les dépôts qui ne sont dans aucun projet.
    var looseRepositories: [String] {
        let used = Set(projects.flatMap(\.folders))
        return repositories.filter { !used.contains($0) }
    }

    // MARK: Modifier

    func startCreating() {
        editor = ProjectEditor(original: nil, name: "", selected: [], main: nil)
    }

    func startEditing(_ project: CapriProject) {
        editor = ProjectEditor(original: project, name: project.name, selected: project.folders, main: mainRepo(of: project))
    }

    /// « Créer » ou « Enregistrer » dans le formulaire.
    func saveEditor() {
        guard let editor else { return }
        do {
            var project: CapriProject
            if let original = editor.original {
                project = try ProjectStore.update(original, folders: editor.selected)
                if editor.name.trimmingCharacters(in: .whitespaces) != original.name {
                    let renamed = try ProjectStore.rename(project, to: editor.name)
                    meta[renamed.id] = meta.removeValue(forKey: project.id)
                    project = renamed
                }
            } else {
                project = try ProjectStore.create(name: editor.name, folders: editor.selected, in: workspacesDirectory())
            }
            meta[project.id] = ProjectStore.Meta(mainRepo: editor.main)
            ProjectStore.saveMeta(meta)
            notice = editor.original == nil ? "✓ Projet « \(project.name) » créé : \((project.file.path as NSString).abbreviatingWithTildeInPath)"
                                            : "✓ Projet « \(project.name) » enregistré"
            self.editor = nil
            refresh()
        } catch {
            notice = "✗ " + error.localizedDescription
        }
    }

    func trash(_ project: CapriProject) {
        do {
            try ProjectStore.trash(project)
            meta[project.id] = nil
            ProjectStore.saveMeta(meta)
            notice = "🗑 « \(project.name) » mis à la Corbeille (les dépôts n'ont pas bougé)"
            refresh()
        } catch {
            notice = "✗ " + error.localizedDescription
        }
    }
}

/// Le formulaire d'un projet : son nom, ses dépôts cochés, et le dépôt principal (★).
struct ProjectEditor: Equatable {
    var original: CapriProject?
    var name: String
    var selected: [String]
    var main: String?

    mutating func toggle(_ repo: String) {
        if let index = selected.firstIndex(of: repo) {
            selected.remove(at: index)
            if main == repo { main = selected.first }
        } else {
            selected.append(repo)
            if main == nil { main = repo }
        }
    }
}

/// Ce que le panneau demande au reste de Capri.
struct ProjectActions {
    var openInVSCode: (CapriProject) -> Void = { _ in }
    var newDiscussion: (CapriProject) -> Void = { _ in }
    var openAgent: (AgentRunner) -> Void = { _ in }
    var trash: (CapriProject) -> Void = { _ in }
    var toggleExpanded: () -> Void = {}
    var hide: () -> Void = {}
    var settings: () -> Void = {}
}

@MainActor
final class ProjectsPanelController {
    let model = ProjectsModel()
    var actions = ProjectActions()
    let edgePanel = EdgePanel(edge: .left, name: "Panneau des projets")
    private weak var agents: AgentManager?
    private weak var hub: Hub?
    private weak var ci: CIWatcher?
    private var timer: Timer?

    var screen: () -> NSScreen? = { NSScreen.main } { didSet { edgePanel.screen = { [weak self] in self?.screen() } } }

    init() {
        edgePanel.screen = { [weak self] in self?.screen() }
        edgePanel.isExpanded = { [weak self] in self?.model.expanded ?? false }
        edgePanel.window.onCancel = { [weak self] in
            guard let self else { return }
            if self.model.expanded { self.toggleExpanded() } else { self.hide() }
        }
    }

    func connect(agents: AgentManager, hub: Hub, ci: CIWatcher) {
        self.agents = agents
        self.hub = hub
        self.ci = ci
    }

    var isVisible: Bool { edgePanel.isVisible }

    func toggle() { if isVisible { hide() } else { show() } }

    func show() {
        guard let agents, let hub, let ci else { return }
        edgePanel.hostIfNeeded {
            ProjectsPanelView(model: model, agents: agents, hub: hub, ci: ci, actions: { [weak self] in self?.actions ?? ProjectActions() })
        }
        model.refresh()
        edgePanel.show(key: true)
        // Tant qu'il est ouvert, on relit l'état des dépôts toutes les 15 s.
        timer?.invalidate()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.model.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func hide() {
        edgePanel.hide()
        timer?.invalidate()
        timer = nil
    }

    func toggleExpanded() {
        model.expanded.toggle()
        edgePanel.place(animated: true)
    }

    func relayout() { edgePanel.relayout() }

    /// Test : l'image du panneau (comme pour le panneau de droite).
    func snapshot(to path: String) -> Bool {
        guard let view = edgePanel.window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        return (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))) != nil
    }
}

// MARK: - Les vues

struct ProjectsPanelView: View {
    @ObservedObject var model: ProjectsModel
    @ObservedObject var agents: AgentManager
    @ObservedObject var hub: Hub
    @ObservedObject var ci: CIWatcher
    let actions: () -> ProjectActions
    var rendering = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1)
            if rendering { content; Spacer(minLength: 0) } else { ScrollView { content } }
        }
        .background(NeonPillBackground(radius: 14))
        .padding(8)
    }

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("CAPRI://projets").font(Theme.mono(10.5, .bold)).foregroundStyle(Theme.magenta)
                Text((model.root() as NSString).abbreviatingWithTildeInPath).font(Theme.mono(10)).foregroundStyle(Theme.dim).lineLimit(1)
            }
            Spacer()
            if model.loading { ProgressView().controlSize(.small) }
            IconButton("plus.circle", help: "Nouveau projet") { model.startCreating() }
            IconButton("arrow.clockwise", help: "Relire les dépôts") { model.refresh() }
            IconButton("gearshape", help: "Changer le dossier des projets (Réglages)") { actions().settings() }
            IconButton(model.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       help: model.expanded ? "Remettre à gauche" : "Agrandir") { actions().toggleExpanded() }
            IconButton("sidebar.left", help: "Masquer le panneau (Échap)") { actions().hide() }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notice = model.notice {
                Text(notice).font(Theme.mono(10.5)).foregroundStyle(notice.hasPrefix("✗") ? Theme.amber : Theme.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.editor != nil { ProjectEditorView(model: model, rendering: rendering) }
            if model.projects.isEmpty && !model.loading {
                Text("Aucun projet. Un projet réunit un ou plusieurs dépôts dans un workspace VS Code : clique sur ＋.")
                    .font(Theme.mono(11)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.projects) { project in card(project) }
            if !model.looseRepositories.isEmpty {
                Text("DÉPÔTS SANS PROJET (\(model.looseRepositories.count))").font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta)
                    .padding(.top, 4)
                ForEach(model.looseRepositories, id: \.self) { path in repoLine(path, main: false).padding(.leading, 4) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Une carte de projet

    private func sessions(of project: CapriProject) -> [AgentRunner] {
        agents.agents.filter { agent in
            agent.projectFile == project.id
                || project.folders.contains { agent.workingDirectory == $0 || agent.workingDirectory.hasPrefix($0 + "/") }
        }
    }

    /// Une fenêtre VS Code a exactement les dossiers de ce projet.
    private func isOpen(_ project: CapriProject) -> Bool {
        let wanted = Set(project.folders)
        return !wanted.isEmpty && hub.windows.contains { Set($0.folders.map { ($0 as NSString).standardizingPath }) == wanted }
    }

    private func card(_ project: CapriProject) -> some View {
        let mine = sessions(of: project)
        var cost = UsageTotals()
        for agent in mine { cost.turns += agent.sessionUsage.turns; cost.seconds += agent.sessionUsage.seconds; cost.cost += agent.sessionUsage.cost }
        let main = model.mainRepo(of: project)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("◆").foregroundStyle(Theme.magenta)
                Text(project.name).font(Theme.mono(12.5, .bold)).foregroundStyle(Theme.text).lineLimit(1)
                if isOpen(project) {
                    Text("ouvert").font(Theme.mono(9)).foregroundStyle(Theme.green)
                        .padding(.horizontal, 5).background(Capsule().stroke(Theme.green.opacity(0.6)))
                        .help("Une fenêtre VS Code a ce workspace ouvert")
                }
                Spacer(minLength: 0)
                IconButton("pencil", help: "Modifier (dépôts, nom, dépôt principal)", size: 13) { model.startEditing(project) }
                IconButton("trash", help: "Supprimer le projet (le fichier .code-workspace va à la Corbeille, les dépôts ne bougent pas)", size: 13) {
                    actions().trash(project)
                }
            }
            if project.folders.isEmpty {
                Text("   (aucun dossier)").font(Theme.mono(10.5)).foregroundStyle(Theme.dim)
            }
            ForEach(project.folders, id: \.self) { path in repoLine(path, main: path == main) }
            ForEach(mine.prefix(6)) { agent in
                Button { actions().openAgent(agent) } label: {
                    HStack(spacing: 5) {
                        Text("   ↳").foregroundStyle(Theme.dim)
                        AgentLightView(light: agent.light)
                        Text(agent.title).foregroundStyle(agent.light == .idle ? Theme.dim : Theme.text).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(Theme.mono(11))
            }
            if cost.turns > 0 {
                Text(cost.label).font(Theme.mono(9.5)).foregroundStyle(Theme.dim)
                    .help("Avec un abonnement, ce coût n'est pas facturé : c'est l'équivalent au tarif de l'API.")
            }
            HStack(spacing: 8) {
                pill("Ouvrir dans VS Code", icon: "arrow.up.forward.app", color: Theme.text) { actions().openInVSCode(project) }
                pill("Nouvelle discussion", icon: "bubble.left.and.text.bubble.right", color: Theme.green) { actions().newDiscussion(project) }
                    .disabled(project.folders.isEmpty)
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.3)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.magenta.opacity(0.35)))
    }

    /// Un dépôt : nom, branche, modifications, avance/retard, worktrees, PR/CI.
    private func repoLine(_ path: String, main: Bool) -> some View {
        let repo = model.info[path]
        return HStack(spacing: 6) {
            Text(main ? "★" : "·").foregroundStyle(main ? Theme.amber : Theme.dim).frame(width: 10)
                .help(main ? "Dépôt principal : les discussions du projet démarrent ici" : "")
            Text(repo?.name ?? (path as NSString).lastPathComponent).foregroundStyle(repo == nil ? Theme.dim : Theme.text).lineLimit(1)
            if let repo {
                Text(repo.branchLabel).foregroundStyle(Theme.magenta).lineLimit(1)
                Text(repo.changedLabel).foregroundStyle(repo.changed > 0 ? Theme.amber : Theme.dim)
                if let sync = repo.syncLabel { Text(sync).foregroundStyle(Theme.green) }
                if let status = ci.status(for: repo) {
                    Text((status.prNumber.map { "#\($0) " } ?? "CI ") + status.symbol)
                        .foregroundStyle(status.state == .failure ? AgentLightView.color(.error) : status.state == .success ? Theme.green : Theme.dim)
                        .onTapGesture { if let url = status.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) } }
                }
                let worktrees = model.repositories.filter { $0 != path && model.info[$0]?.parentPath == path && model.info[$0]?.kind == .worktree }.count
                if worktrees > 0 { Text("⎇\(worktrees)").foregroundStyle(Theme.dim).help("\(worktrees) worktree(s)") }
            } else {
                Text("introuvable").font(Theme.mono(9.5)).foregroundStyle(Theme.amber)
            }
            Spacer(minLength: 0)
        }
        .font(Theme.mono(11))
        .help((path as NSString).abbreviatingWithTildeInPath)
    }

    private func pill(_ title: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(Theme.mono(10.5, .bold)).foregroundStyle(color)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().stroke(color.opacity(0.5)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Le formulaire « Nouveau projet » / « Modifier » : nom, dépôts cochés, dépôt principal ★.
struct ProjectEditorView: View {
    @ObservedObject var model: ProjectsModel
    var rendering = false

    var body: some View {
        if let editor = model.editor {
            VStack(alignment: .leading, spacing: 6) {
                Text(editor.original == nil ? "NOUVEAU PROJET" : "MODIFIER « \(editor.original?.name ?? "") »")
                    .font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta)
                if rendering {
                    Text(editor.name.isEmpty ? "Nom du projet" : editor.name).font(Theme.mono(12)).foregroundStyle(Theme.text)
                } else {
                    TextField("Nom du projet", text: Binding(get: { model.editor?.name ?? "" }, set: { model.editor?.name = $0 }))
                        .textFieldStyle(.plain).font(Theme.mono(12)).foregroundStyle(Theme.text)
                        .padding(6).background(RoundedRectangle(cornerRadius: 6).stroke(Theme.magenta.opacity(0.4)))
                }
                Text("Dépôts (★ = principal, là où démarrent les discussions)").font(Theme.mono(9.5)).foregroundStyle(Theme.dim)
                // Les dépôts du dossier, plus ceux du projet qui seraient ailleurs.
                let choices = model.repositories + editor.selected.filter { !model.repositories.contains($0) }
                ForEach(choices, id: \.self) { path in
                    let checked = editor.selected.contains(path)
                    HStack(spacing: 6) {
                        Button { model.editor?.toggle(path) } label: {
                            HStack(spacing: 6) {
                                Text(checked ? "☑" : "☐").foregroundStyle(checked ? Theme.green : Theme.dim)
                                Text(relative(path)).foregroundStyle(Theme.text).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if checked {
                            Button { model.editor?.main = path } label: {
                                Text(editor.main == path ? "★" : "☆").foregroundStyle(editor.main == path ? Theme.amber : Theme.dim)
                            }
                            .buttonStyle(.plain).help("Dépôt principal")
                        }
                    }
                    .font(Theme.mono(11))
                }
                HStack {
                    Button(editor.original == nil ? "Créer le projet" : "Enregistrer") { model.saveEditor() }
                        .disabled(editor.name.trimmingCharacters(in: .whitespaces).isEmpty || editor.selected.isEmpty)
                    Button("Annuler") { model.editor = nil }
                }
                .padding(.top, 4)
                if editor.original == nil {
                    Text("Le fichier sera créé dans \((model.workspacesDirectory() as NSString).abbreviatingWithTildeInPath).")
                        .font(Theme.mono(9.5)).foregroundStyle(Theme.dim)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.magenta.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.magenta.opacity(0.6)))
        }
    }

    private func relative(_ path: String) -> String {
        let root = (model.root() as NSString).expandingTildeInPath
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : (path as NSString).abbreviatingWithTildeInPath
    }
}
