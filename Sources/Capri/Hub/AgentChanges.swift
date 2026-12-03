import AppKit
import SwiftUI

// MARK: - L'onglet « Changements » d'un agent
//
// Ce que l'agent a modifié dans SON dossier de travail (le worktree s'il en a un), comme
// `git status` + `git diff`, avec deux actions :
// - « Committer » : `git add -A` puis `git commit -m <message>` (avec TON identité git) ;
// - « Annuler ce fichier » : remet le fichier comme au dernier commit (`git restore`), ou, pour
//   un fichier nouveau, le met à la Corbeille (récupérable), après confirmation.
//
// Tout ce qui lance git tourne sur une file de fond : l'interface ne se fige jamais.

struct ChangedFile: Identifiable, Equatable {
    /// Le chemin relatif au dossier (comme l'affiche git).
    let path: String
    /// Le dépôt où il se trouve (un projet peut en réunir plusieurs).
    var repo = ""
    /// Le code de `git status --porcelain` : « M », « A », « D », « ?? », « R »…
    let status: String
    var added = 0
    var removed = 0
    /// Le diff, au format de DiffText (« + ligne », « - ligne »).
    var diff = ""
    var id: String { repo + "|" + path }
    /// Ce qu'on affiche : « ped/src/a.ts » quand le projet a plusieurs dépôts.
    func label(multiRepo: Bool) -> String { multiRepo ? (repo as NSString).lastPathComponent + "/" + path : path }
    var isUntracked: Bool { status == "??" }

    var statusLabel: String {
        switch status.trimmingCharacters(in: .whitespaces).first {
        case "?": return "nouveau"
        case "A": return "ajouté"
        case "D": return "supprimé"
        case "R": return "renommé"
        default: return "modifié"
        }
    }
}

@MainActor
final class AgentChangesModel: ObservableObject {
    /// Le dossier de travail, plus les autres dépôts d'un projet (--add-dir).
    let folders: [String]
    var folder: String { folders.first ?? "" }
    @Published private(set) var files: [ChangedFile] = []
    @Published private(set) var loading = false
    @Published private(set) var isRepository = true
    @Published var message: String
    /// Le résultat de la dernière action (« ✓ Commit 1a2b3c4 », ou l'erreur de git).
    @Published private(set) var notice: String?

    init(folders: [String], suggestedMessage: String) {
        self.folders = folders
        self.message = suggestedMessage
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        let folders = self.folders
        Task.detached(priority: .userInitiated) {
            let results = folders.map { Self.read(folder: $0) }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRepository = results.contains { $0 != nil }
                self.files = results.compactMap { $0 }.flatMap { $0 }
                self.loading = false
            }
        }
    }

    /// Un commit par dépôt qui a des changements (même message), avec TON identité git.
    func commit() {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !files.isEmpty else { return }
        let repos = Array(Set(files.map(\.repo))).sorted()
        Task.detached(priority: .userInitiated) {
            var notes: [String] = []
            for repo in repos {
                var result = Self.git(["add", "-A"], in: repo)
                if result.ok { result = Self.git(["commit", "-m", text], in: repo) }
                let name = (repo as NSString).lastPathComponent
                if result.ok {
                    let sha = result.output.split(separator: "]").first?.split(separator: " ").last.map(String.init) ?? ""
                    notes.append(repos.count > 1 ? "\(name) \(sha)" : sha)
                } else {
                    notes.append("✗ \(name) : " + String(result.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)))
                }
            }
            let summary = notes.contains { $0.hasPrefix("✗") } ? notes.joined(separator: " · ") : "✓ Commit " + notes.joined(separator: ", ")
            await MainActor.run { [weak self] in
                self?.notice = summary
                self?.refresh()
            }
        }
    }

    func discard(_ file: ChangedFile) {
        if file.isUntracked {
            // Un fichier nouveau : à la Corbeille (récupérable), jamais effacé pour de bon.
            let url = URL(fileURLWithPath: file.repo).appendingPathComponent(file.path)
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                notice = "🗑 \(file.path) mis à la Corbeille"
            } catch {
                notice = "✗ \(error.localizedDescription)"
            }
            refresh()
        } else {
            run(["restore", "--source=HEAD", "--staged", "--worktree", "--", file.path], in: file.repo, then: nil,
                success: { _ in "↺ \(file.path) remis comme au dernier commit" })
        }
    }

    /// Lance une ou deux commandes git (en écriture) en arrière-plan, puis relit l'état.
    private func run(_ first: [String], in folder: String, then second: [String]?, success: @escaping @Sendable (String) -> String) {
        Task.detached(priority: .userInitiated) {
            var result = Self.git(first, in: folder)
            if result.ok, let second { result = Self.git(second, in: folder) }
            let text = result.ok ? success(result.output) : "✗ " + String(result.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
            await MainActor.run { [weak self] in
                self?.notice = text
                self?.refresh()
            }
        }
    }

    // MARK: Lecture (sur une file de fond)

    nonisolated static func read(folder: String) -> [ChangedFile]? {
        guard let status = Git.run(["status", "--porcelain", "--untracked-files=all"], in: folder) else { return nil }
        var files: [ChangedFile] = []
        for line in status.split(separator: "\n") where line.count > 3 {
            let code = String(line.prefix(2))
            var path = String(line.dropFirst(3))
            if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }   // renommé
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            var file = ChangedFile(path: path, repo: folder, status: code.trimmingCharacters(in: .whitespaces))
            if file.isUntracked {
                let url = URL(fileURLWithPath: folder).appendingPathComponent(path)
                let text = (try? String(contentsOf: url, encoding: .utf8)) ?? "(fichier binaire ou illisible)"
                let lines = text.components(separatedBy: "\n")
                file.added = lines.count
                file.diff = lines.prefix(300).map { "+ " + $0 }.joined(separator: "\n")
            } else {
                // Tout ce qui a changé depuis le dernier commit (indexé ou non).
                let diff = Git.run(["diff", "HEAD", "--no-color", "--", path], in: folder) ?? ""
                var lines: [String] = []
                for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
                    if raw.hasPrefix("+++") || raw.hasPrefix("---") || raw.hasPrefix("diff ") || raw.hasPrefix("index ") { continue }
                    if raw.hasPrefix("+") { file.added += 1; lines.append("+ " + raw.dropFirst()) }
                    else if raw.hasPrefix("-") { file.removed += 1; lines.append("- " + raw.dropFirst()) }
                    else if raw.hasPrefix("@@") { lines.append(String(raw)) }
                    else { lines.append("  " + raw.dropFirst()) }
                }
                file.diff = lines.prefix(400).joined(separator: "\n")
            }
            files.append(file)
        }
        return files
    }

    /// git en écriture (commit, restore) : on garde aussi le message d'erreur pour l'afficher.
    nonisolated static func git(_ arguments: [String], in folder: String) -> (ok: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (false, "git introuvable") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus == 0, String(decoding: data, as: UTF8.self))
    }
}

struct AgentChangesView: View {
    @ObservedObject var model: AgentChangesModel
    /// L'agent travaille encore : on prévient avant de committer.
    var agentBusy: Bool
    var rendering = false
    @State private var expanded: Set<String> = []
    @State private var toDiscard: ChangedFile?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(model.files.isEmpty ? "AUCUN CHANGEMENT" : "\(model.files.count) FICHIER\(model.files.count > 1 ? "S" : "")")
                    .font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.magenta)
                Text("+\(model.files.map(\.added).reduce(0, +)) −\(model.files.map(\.removed).reduce(0, +))")
                    .font(Theme.mono(10)).foregroundStyle(Theme.dim)
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                IconButton("arrow.clockwise", help: "Relire les changements") { model.refresh() }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            if !model.isRepository {
                Text("Ce dossier n'est pas un dépôt git.").font(Theme.mono(11)).foregroundStyle(Theme.dim).padding(12)
                Spacer()
            } else {
                list
                commitBar
            }
        }
        .onAppear { model.refresh() }
        .confirmationDialog("Annuler les changements de \(toDiscard?.label(multiRepo: model.folders.count > 1) ?? "") ?", isPresented: Binding(
            get: { toDiscard != nil }, set: { if !$0 { toDiscard = nil } })) {
            Button(toDiscard?.isUntracked == true ? "Mettre à la Corbeille" : "Revenir au dernier commit", role: .destructive) {
                if let file = toDiscard { model.discard(file) }
                toDiscard = nil
            }
            Button("Garder", role: .cancel) { toDiscard = nil }
        } message: {
            Text(toDiscard?.isUntracked == true ? "Ce fichier est nouveau : il ira à la Corbeille (récupérable)."
                 : "Ses modifications depuis le dernier commit seront perdues.")
        }
    }

    @ViewBuilder private var list: some View {
        let rows = VStack(alignment: .leading, spacing: 6) {
            ForEach(model.files) { file in row(file) }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        if rendering { rows; Spacer(minLength: 0) } else { ScrollView { rows } }
    }

    private func row(_ file: ChangedFile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    if expanded.contains(file.id) { expanded.remove(file.id) } else { expanded.insert(file.id) }
                } label: {
                    HStack(spacing: 6) {
                        Text(expanded.contains(file.id) ? "▾" : "▸").foregroundStyle(Theme.dim)
                        Text(file.label(multiRepo: model.folders.count > 1)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.head)
                        Text(file.statusLabel).font(Theme.mono(9)).foregroundStyle(file.isUntracked ? Theme.green : Theme.amber)
                        Text("+\(file.added)").foregroundStyle(Theme.green)
                        Text("−\(file.removed)").foregroundStyle(AgentLightView.color(.error))
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                IconButton("arrow.uturn.backward", help: "Annuler ce fichier", size: 13) { toDiscard = file }
            }
            .font(Theme.mono(11))
            if expanded.contains(file.id) { DiffText(text: file.diff) }
        }
    }

    private var commitBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = model.notice {
                Text(notice).font(Theme.mono(10.5)).foregroundStyle(notice.hasPrefix("✗") ? AgentLightView.color(.error) : Theme.green)
                    .lineLimit(3)
            }
            if agentBusy {
                Text("⚠ L'agent travaille encore : attends qu'il ait fini avant de committer.")
                    .font(Theme.mono(10)).foregroundStyle(Theme.amber)
            }
            HStack(spacing: 8) {
                if rendering {
                    Text(model.message).font(Theme.mono(11.5)).foregroundStyle(Theme.text).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Message du commit", text: $model.message)
                        .textFieldStyle(.plain).font(Theme.mono(11.5)).foregroundStyle(Theme.text)
                        .padding(6).background(RoundedRectangle(cornerRadius: 6).stroke(Theme.magenta.opacity(0.4)))
                        .onSubmit { model.commit() }
                }
                Button { model.commit() } label: {
                    Text("Committer").font(Theme.mono(11, .bold)).foregroundStyle(Theme.background)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Capsule().fill(model.files.isEmpty || model.message.isEmpty ? Theme.dim : Theme.magenta))
                }
                .buttonStyle(.plain)
                .disabled(model.files.isEmpty)
                .help("git add -A puis git commit, avec ton identité git (rien n'est poussé)")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .overlay(Rectangle().fill(Theme.magenta.opacity(0.35)).frame(height: 1), alignment: .top)
    }
}

/// Crée le modèle des changements une seule fois par agent (StateObject), dans SON dossier de travail.
struct ChangesHost: View {
    @StateObject private var model: AgentChangesModel
    let busy: Bool
    let rendering: Bool

    init(agent: AgentRunner, busy: Bool, rendering: Bool) {
        // Discussion d'un projet : les changements de TOUS ses dépôts.
        _model = StateObject(wrappedValue: AgentChangesModel(folders: [agent.workingDirectory] + agent.extraDirectories,
                                                             suggestedMessage: agent.title))
        self.busy = busy
        self.rendering = rendering
    }

    var body: some View { AgentChangesView(model: model, agentBusy: busy, rendering: rendering) }
}
