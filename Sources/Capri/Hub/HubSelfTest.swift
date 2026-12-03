import AppKit
import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers

/// `Capri --hub-selftest` : vérifie le radar sans interface.
///
/// 1. des tests des petites fonctions (lecture du titre, de git status, conversion des coordonnées) ;
/// 2. les verrous IDE trouvés (SANS le jeton : la structure IDELock n'a pas de champ pour lui) ;
/// 3. l'état git des dossiers trouvés, regroupés comme dans le radar ;
/// 4. les fenêtres VS Code, si l'autorisation d'Accessibilité est donnée (jamais demandée ici).
@MainActor
enum HubSelfTest {
    static func run() -> Never {
        var passed = 0, failed = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { passed += 1; print("✓ \(name)") } else { failed += 1; print("✗ \(name)") }
        }
        let home = NSHomeDirectory()

        print("── Tests unitaires")
        let t1 = WindowWatcher.parseTitle("● main.swift - Capri - ~/Project/Capri")
        check("titre : chemin avec ~ développé", t1.path == home + "/Project/Capri")
        let t2 = WindowWatcher.parseTitle("README.md - Mon - Projet - /Users/x/Mon - Projet")
        check("titre : chemin contenant « - » gardé entier", t2.path == "/Users/x/Mon - Projet")
        let t3 = WindowWatcher.parseTitle("Capri - ~/Project/Capri")
        check("titre sans éditeur actif", t3.path == home + "/Project/Capri")
        let t4 = WindowWatcher.parseTitle("app.ts — ped (Workspace)")
        check("titre sans chemin → segments", t4.path == nil && t4.segments == ["app.ts", "ped (Workspace)"])

        let lockA = IDELock(port: 1, pid: 1, ideName: "VS Code", workspaceFolders: ["/p/dev-launcher/ped", "/p/dev-launcher/SHREK"])
        let lockB = IDELock(port: 2, pid: 1, ideName: "VS Code", workspaceFolders: ["/p/Capri"])
        let resolved = WindowWatcher.resolveFolders(titles: ["x.swift - Capri - /p/Capri", "app.ts - SHREK (Workspace)"], locks: [lockA, lockB])
        check("fenêtre → dossier par le titre", resolved[0] == ["/p/Capri"])
        check("multi-dossiers → verrou, dossier nommé en premier", resolved[1] == ["/p/dev-launcher/SHREK", "/p/dev-launcher/ped"])
        let alone = WindowWatcher.resolveFolders(titles: ["Untitled (Workspace)"], locks: [lockA])
        check("espace sans nom : seul verrou restant", alone[0] == lockA.workspaceFolders)

        let status = Git.parseStatus("""
        # branch.oid f7976ef478438db042e02032d41f92aa7e16679c
        # branch.head main
        # branch.upstream origin/main
        # branch.ab +2 -1
        1 .M N... 100644 100644 100644 a b README.md
        ? notes.txt
        """)
        check("git status : branche, ↑2 ↓1, 2 modifiés",
              status == Git.Status(branch: "main", shortSHA: "f7976ef", ahead: 2, behind: 1, changed: 2))
        check("git status : HEAD détaché", Git.parseStatus("# branch.oid abcdef1234\n# branch.head (detached)\n").branch == nil)
        check("worktree list", Git.parseWorktrees("worktree /a\nHEAD 1\nbranch refs/heads/main\n\nworktree /b\nHEAD 2\ndetached\n") == ["/a", "/b"])
        check("FSEvents : HEAD oui, objects non", GitWatcher.isInteresting("/r/.git/HEAD") && !GitWatcher.isInteresting("/r/.git/objects/ab/cd"))
        check("FSEvents : index.lock ignoré, refs oui", !GitWatcher.isInteresting("/r/.git/index.lock") && GitWatcher.isInteresting("/r/.git/refs/heads/main"))
        // Écran principal 1512×982 ; un écran AU-DESSUS : y négatifs en Accessibilité.
        let above = WindowWatcher.cocoaFrame(fromAX: CGRect(x: 0, y: -1440, width: 2560, height: 1415), primaryScreenHeight: 982)
        check("coordonnées : écran au-dessus → y Cocoa > hauteur du principal", above.minY == 1007 && above.maxY == 2422)
        let below = WindowWatcher.cocoaFrame(fromAX: CGRect(x: 0, y: 32, width: 800, height: 600), primaryScreenHeight: 982)
        check("coordonnées : fenêtre sous la barre des menus", below.minY == 350)

        // Hooks : la fusion dans settings.json garde tout le reste, dans le même ordre.
        let original = "{\n  \"model\": \"opus\",\n  \"hooks\": {\n    \"Stop\": [\n      {\n        \"hooks\": [\n          {\n            \"type\": \"command\",\n            \"command\": \"say fini\"\n          }\n        ]\n      }\n    ]\n  },\n  \"theme\": \"dark\"\n}\n"
        let installed = (try? ClaudeHooks.merge(original, install: true)) ?? ""
        check("hooks : ajoutés à Stop et Notification", installed.components(separatedBy: ClaudeHooks.marker).count == 3)
        check("hooks : le hook existant et les autres clés sont gardés",
              installed.contains("say fini") && installed.contains("\"theme\": \"dark\"") && installed.hasPrefix("{\n  \"model\""))
        check("hooks : async et délai court", installed.contains("\"async\": true") && installed.contains("\"timeout\": 5"))
        check("hooks : réinstaller ne double rien", (try? ClaudeHooks.merge(installed, install: true)) == installed)
        check("hooks : retirer rend le fichier d'origine", (try? ClaudeHooks.merge(installed, install: false)) == original)
        let bare = "{\n  \"model\": \"opus\"\n}\n"
        check("hooks : sans hooks avant → plus de clé hooks après retrait",
              (try? ClaudeHooks.merge((try? ClaudeHooks.merge(bare, install: true)) ?? "", install: false)) == bare)
        check("hooks : JSON invalide → refus, rien d'écrit", (try? ClaudeHooks.merge("{ cassé", install: true)) == nil)
        check("extrait : une ligne, 200 caractères max",
              ClaudeSessionAlerts.excerpt("Ligne 1\n\n```swift\nlet x = 1\n```\n" + String(repeating: "a", count: 300)).count == 201)

        // Agents : titre, arguments, interdits durs, lecture du flux stream-json.
        check("titre : premiers mots du prompt", AgentRunner.title(from: "corrige le bug du radar quand l'écran se réveille puis teste") == "Corrige le bug du radar quand…")
        check("titre : prompt vide → Agent", AgentRunner.title(from: "   ") == "Agent")
        check("titre haiku : nettoyé (guillemets, « Titre : », point final)",
              SessionTitle.clean("\"Corriger la bulle de Capri.\"\n") == "Corriger la bulle de Capri"
              && SessionTitle.clean("Titre : réparer le radar") == "Réparer le radar" && SessionTitle.clean("  \n") == nil)
        check("titre haiku : modèle rapide, sans outils ni session enregistrée",
              SessionTitle.arguments(prompt: "x").contains("haiku") && SessionTitle.arguments(prompt: "x").contains("--no-session-persistence"))
        // Sous-agents : l'appel Task ouvre une branche, les actions du sous-agent portent son identifiant.
        let boss = AgentRunner(folder: "/tmp", repo: nil, options: AgentOptions(), title: "Chef")
        boss.apply(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t1", "name": "Task",
                     "input": ["description": "Chercher les tests", "subagent_type": "Explore"]]]]])
        boss.apply(["type": "assistant", "parent_tool_use_id": "t1", "message": ["content": [["type": "tool_use", "id": "t2", "name": "Agent",
                     "input": ["description": "Lire un fichier"]]]]])
        boss.apply(["type": "assistant", "parent_tool_use_id": "t2", "message": ["content": [["type": "tool_use", "id": "r1", "name": "Read",
                     "input": ["file_path": "/tmp/a.swift"]]]]])
        let tree = SubagentTracker.flattened(boss.subagents)
        check("sous-agents : arbre session → Task → Agent", tree.map(\.agent.id) == ["t1", "t2"] && tree.map(\.depth) == [0, 1]
              && boss.subagents.first?.type == "Explore" && boss.entries.contains { $0.parent == "t2" && $0.tool == "Read" })
        boss.apply(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t2", "content": "ok"]]]])
        check("sous-agents : le résultat termine la branche", boss.subagents.first { $0.id == "t2" }?.state == .done
              && boss.subagents.first { $0.id == "t1" }?.state == .running)
        let scanned = SubagentTracker.scan(transcript: [
            ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "x1", "name": "Task", "input": ["description": "Explorer"]]]]],
            ["type": "assistant", "isSidechain": true, "message": ["content": [["type": "tool_use", "id": "x2", "name": "Grep", "input": [:]]]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "x1", "content": "fini", "is_error": true]]]],
        ])
        check("sous-agents : relus dans un transcript", scanned.count == 1 && scanned[0].state == .failed && scanned[0].parent == nil)
        // Fichiers joints : petit texte en entier, gros log = seulement la fin, binaire = juste le chemin.
        let attachDir = FileManager.default.temporaryDirectory.appendingPathComponent("capri-attach-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: attachDir, withIntermediateDirectories: true)
        let small = attachDir.appendingPathComponent("petit.log"), big = attachDir.appendingPathComponent("gros.log")
        let binary = attachDir.appendingPathComponent("image.bin")
        try? "erreur: boum\n".write(to: small, atomically: true, encoding: .utf8)
        try? ((1...20_000).map { "ligne \($0) ok" }.joined(separator: "\n") + "\nDERNIERE ERREUR").write(to: big, atomically: true, encoding: .utf8)
        try? Data([0x89, 0x50, 0x00, 0x01]).write(to: binary)
        let composed = PromptAttachments.compose("Regarde ça", [small, big, binary])
        check("joints : petit fichier en entier", composed.hasPrefix("Regarde ça") && composed.contains("erreur: boum"))
        check("joints : gros log → la fin seulement", composed.contains("DERNIERE ERREUR") && !composed.contains("ligne 1 ok\n")
              && composed.contains("seule la FIN"))
        check("joints : binaire → chemin seulement", composed.contains(binary.path) && composed.contains("non inclus"))
        check("joints : le journal montre 📎 nom", PromptAttachments.display("Regarde ça", [small]) == "Regarde ça\n📎 petit.log")
        // ⌘V : une image du presse-papiers devient un PNG joint ; du texte reste du texte.
        let board = NSPasteboard(name: NSPasteboard.Name("com.dan13615.capri.test-paste"))
        board.clearContents()
        let picture = NSImage(size: NSSize(width: 4, height: 4))
        picture.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); picture.unlockFocus()
        board.writeObjects([picture])
        let pasted = PastedFiles.from(board, into: attachDir) ?? []
        check("⌘V : une capture devient un PNG joint", pasted.count == 1 && pasted[0].pathExtension == "png"
              && FileManager.default.fileExists(atPath: pasted[0].path))
        board.clearContents()
        board.setString("du texte", forType: .string)
        check("⌘V : du texte n'est pas joint", PastedFiles.from(board, into: attachDir) == nil)
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: attachDir)
        // Onglet « Changements » : un vrai dépôt jetable, un fichier modifié et un nouveau.
        let changeRepo = FileManager.default.temporaryDirectory.appendingPathComponent("capri-changes-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: changeRepo, withIntermediateDirectories: true)
        _ = AgentChangesModel.git(["init", "-q"], in: changeRepo)
        try? "un\ndeux\n".write(toFile: changeRepo + "/a.txt", atomically: true, encoding: .utf8)
        _ = AgentChangesModel.git(["add", "-A"], in: changeRepo)
        _ = AgentChangesModel.git(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-qm", "init"], in: changeRepo)
        try? "un\nDEUX\n".write(toFile: changeRepo + "/a.txt", atomically: true, encoding: .utf8)
        try? "nouveau\n".write(toFile: changeRepo + "/b.txt", atomically: true, encoding: .utf8)
        let changed = AgentChangesModel.read(folder: changeRepo) ?? []
        let modified = changed.first { $0.path == "a.txt" }, added = changed.first { $0.path == "b.txt" }
        check("changements : fichier modifié avec son diff", modified?.added == 1 && modified?.removed == 1
              && modified?.diff.contains("+ DEUX") == true && modified?.diff.contains("- deux") == true)
        check("changements : fichier nouveau", added?.isUntracked == true && added?.statusLabel == "nouveau")
        check("changements : dossier hors git → nil", AgentChangesModel.read(folder: FileManager.default.temporaryDirectory.path + "/capri-pas-de-git-\(UUID().uuidString)") == nil)
        // Ménage des worktrees : un worktree d'agent propre et fusionné → sans risque ; un autre
        // avec un fichier non commité → gardé par défaut ; un agent en cours → jamais proposé.
        _ = AgentChangesModel.git(["branch", "-M", "main"], in: changeRepo)
        _ = AgentChangesModel.git(["checkout", "-q", "--", "a.txt"], in: changeRepo)
        try? FileManager.default.removeItem(atPath: changeRepo + "/b.txt")
        for name in ["fini", "sale", "occupe"] {
            _ = AgentChangesModel.git(["worktree", "add", "-q", "-b", "agent-" + name, changeRepo + "/.claude/worktrees/" + name], in: changeRepo)
        }
        try? "brouillon".write(toFile: changeRepo + "/.claude/worktrees/sale/c.txt", atomically: true, encoding: .utf8)
        let realRepo = changeRepo
        let listed = WorktreeJanitor.scan(repos: [realRepo], busy: [])
        let busyPath = listed.first { $0.name == "occupe" }?.path ?? ""
        let found = WorktreeJanitor.scan(repos: [realRepo], busy: [busyPath])
        let done = found.first { $0.name == "fini" }, dirty = found.first { $0.name == "sale" }
        check("ménage : worktree propre et fusionné → sans risque", done?.isSafe == true && done?.merged == true)
        check("ménage : fichier non commité → gardé par défaut", dirty?.isSafe == false && dirty?.uncommitted == 1)
        check("ménage : jamais un worktree où un agent tourne", !busyPath.isEmpty && !found.contains { $0.name == "occupe" })
        if let done { check("ménage : suppression du dossier et de la branche fusionnée", WorktreeJanitor.remove(done, force: false) == nil
                            && !FileManager.default.fileExists(atPath: done.path)
                            && Git.run(["rev-parse", "--verify", "--quiet", "agent-fini"], in: changeRepo) == nil) }
        if let dirty { check("ménage : sans « forcer », git refuse un worktree sale", WorktreeJanitor.remove(dirty, force: false) != nil
                             && FileManager.default.fileExists(atPath: dirty.path)) }
        try? FileManager.default.removeItem(atPath: changeRepo)
        // Coût et durée : cumul du CLI → coût du tour, totaux par session et par jour.
        check("coût : cumul 0,30 puis 0,50 → tour à 0,20", abs((UsageLog.turnCost(reported: 0.5, previousCumulative: 0.3) ?? 0) - 0.2) < 0.0001
              && UsageLog.turnCost(reported: 0.1, previousCumulative: 0.3) == 0.1 && UsageLog.turnCost(reported: nil, previousCumulative: 0) == nil)
        let usageFile = FileManager.default.temporaryDirectory.appendingPathComponent("capri-usage-\(UUID().uuidString).jsonl")
        let usageLog = UsageLog(fileURL: usageFile)
        usageLog.append(UsageRecord(date: Date(), sessionID: "s1", title: "A", folder: "/p", seconds: 90, cost: 0.4))
        usageLog.append(UsageRecord(date: Date(), sessionID: "s1", title: "A", folder: "/p", seconds: 30, cost: 0.1))
        usageLog.append(UsageRecord(date: Date().addingTimeInterval(-3 * 86_400), sessionID: "s2", title: "B", folder: "/p", seconds: 60, cost: 1))
        let reloaded = UsageLog(fileURL: usageFile)
        check("coût : totaux par session et par jour, relus du fichier", reloaded.totals(session: "s1") == UsageTotals(turns: 2, seconds: 120, cost: 0.5)
              && reloaded.totals(day: Date()).turns == 2 && reloaded.totals(session: "s1").label == "2 tours · 2 min · ≈ 0.50 $ éq. API")
        try? FileManager.default.removeItem(at: usageFile)
        // PR et CI : une seule vérification en échec = CI cassée ; en cours = en cours.
        check("CI : une vérification en échec → cassée", CIWatcher.rollup([["conclusion": "SUCCESS", "status": "COMPLETED"],
                                                                             ["conclusion": "FAILURE", "status": "COMPLETED"]]) == .failure)
        check("CI : en cours / tout vert / rien", CIWatcher.rollup([["status": "IN_PROGRESS"]]) == .running
              && CIWatcher.rollup([["state": "SUCCESS"], ["conclusion": "SKIPPED", "status": "COMPLETED"]]) == .success
              && CIWatcher.rollup([]) == .none)
        check("CI : lancements gh run list", CIWatcher.runState(status: "completed", conclusion: "failure") == .failure
              && CIWatcher.runState(status: "in_progress", conclusion: nil) == .running)
        // Le gardien d'agent : /bin/cat joue le rôle de claude (il renvoie ce qu'on lui écrit).
        // On écrit, on lit, on « ferme Capri » (on lâche le lien), on se reconnecte, on arrête.
        func spin(until done: () -> Bool, seconds: Double = 5) {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        if let first = try? AgentHostLink.launch(AgentLaunch(executable: "/bin/cat", arguments: [], directory: "/tmp",
                                                             environment: ProcessInfo.processInfo.environment)) {
            var received = Data()
            first.onData = { received.append($0) }
            first.write(Data("{\"type\":\"system\",\"subtype\":\"init\"}\n".utf8))
            spin { String(decoding: received, as: UTF8.self).contains("init") }
            check("gardien : claude reçoit et répond par les fichiers", String(decoding: received, as: UTF8.self).contains("init"))
            let hostDir = first.directory.path
            first.write(Data("{\"type\":\"control_request\",\"request_id\":\"r1\",\"request\":{}}\n".utf8))
            spin(until: { false }, seconds: 0.5)
            // « Capri se ferme » : le lien est débranché, le gardien continue.
            first.detach()
            let survivor = AgentHostLink.reattach(hostDir)
            check("gardien : toujours vivant après la « fermeture », reconnexion possible", survivor != nil)
            check("gardien : la demande d'autorisation sans réponse est retrouvée",
                  survivor?.unansweredRequests().requests.first?["request_id"] as? String == "r1")
            if let survivor {
                var again = Data(), exited = false
                survivor.onData = { again.append($0) }
                survivor.onExit = { _, _ in exited = true }
                survivor.noteAnswered("r1")
                survivor.write(Data("{\"type\":\"result\"}\n".utf8))
                spin { String(decoding: again, as: UTF8.self).contains("result") }
                check("gardien : après reconnexion, on lit la suite", String(decoding: again, as: UTF8.self).contains("result")
                      && survivor.unansweredRequests().requests.isEmpty)
                survivor.terminate()
                spin { exited }
                check("gardien : arrêt propre, dossier nettoyé", exited && !FileManager.default.fileExists(atPath: hostDir))
            }
        } else {
            check("gardien : lancement", false)
        }
        // Non-régression : VS Code sur un autre Space → l'Accessibilité ne voit « 0 fenêtre »,
        // mais le radar garde les projets (dernières fenêtres lues, ou verrous IDE au démarrage).
        let seen = VSCodeWindow(id: "7:1", pid: 7, title: "a.swift - Capri - /p/Capri", axFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                folders: ["/p/Capri"], isFocused: true)
        let away = WindowWatcher.withOffscreen(found: [], running: [7], offscreen: [7: [CGRect(x: 0, y: 39, width: 1800, height: 1130)]],
                                               remembered: [7: [seen]], locks: [])
        check("autre Space : les fenêtres VS Code déjà lues restent dans le radar", away.map(\.folders) == [["/p/Capri"]] && away.first?.isFocused == false)
        let fresh = WindowWatcher.withOffscreen(found: [], running: [7], offscreen: [7: [CGRect(x: 0, y: 39, width: 1800, height: 1130)]],
                                                remembered: [:], locks: [IDELock(port: 5, pid: 7, ideName: "Visual Studio Code", workspaceFolders: ["/p/ped", "/p/SHREK"])])
        check("autre Space dès le démarrage : projets retrouvés par les verrous IDE", fresh.first?.folders == ["/p/ped", "/p/SHREK"])
        check("VS Code sans aucune fenêtre : rien d'inventé", WindowWatcher.withOffscreen(found: [], running: [7], offscreen: [:],
                                                                                      remembered: [7: [seen]], locks: []).isEmpty)
        // Projets = workspaces VS Code : lecture souple, écriture qui garde les autres champs, chemins relatifs.
        let projRoot = FileManager.default.temporaryDirectory.appendingPathComponent("capri-projets-\(UUID().uuidString)").path
        let fm = FileManager.default
        for dir in ["alpha/.git", "groupe/beta/.git", "node_modules/cache/.git", "alpha/interne/.git", "alpha/src/profond/.git", "Workspaces"] {
            try? fm.createDirectory(atPath: projRoot + "/" + dir, withIntermediateDirectories: true)
        }
        let foundRepos = ProjectStore.repositories(root: projRoot)
        check("projets : dépôts trouvés, node_modules ignoré, dépôt rangé dans un dépôt (1 niveau) mais pas plus bas",
              foundRepos == [projRoot + "/alpha", projRoot + "/alpha/interne", projRoot + "/groupe/beta"])
        let loose = ProjectStore.parseLoose("""
        {
          // un commentaire
          "folders": [ { "path": "alpha", }, { "path": "groupe/beta" }, ],
          /* bloc */ "settings": { "editor.tabSize": 2, "url": "http://x//y", },
          "extensions": { "recommendations": ["a.b"] },
        }
        """)
        check("workspace : commentaires et virgules finales tolérés, « // » dans une chaîne gardé",
              (loose?["folders"] as? [[String: Any]])?.count == 2 && ((loose?["settings"] as? [String: Any])?["url"] as? String) == "http://x//y")
        let existing = URL(fileURLWithPath: projRoot + "/Ancien.code-workspace")
        try? """
        { "folders": [ { "path": "alpha" } ], "settings": { "editor.tabSize": 2, }, "extensions": { "recommendations": ["a.b"] }, }
        """.write(to: existing, atomically: true, encoding: .utf8)
        let ancien = ProjectStore.read(existing)
        check("workspace : chemins relatifs au fichier", ancien?.folders == [projRoot + "/alpha"])
        if let ancien, let updated = try? ProjectStore.update(ancien, folders: [projRoot + "/alpha", projRoot + "/groupe/beta"]) {
            let reread = ProjectStore.parseLoose((try? String(contentsOf: existing, encoding: .utf8)) ?? "")
            check("workspace modifié : dossiers changés, settings et extensions gardés", updated.folders.count == 2
                  && (reread?["settings"] as? [String: Any])?["editor.tabSize"] as? Int == 2
                  && (reread?["extensions"] as? [String: Any]) != nil
                  && ProjectStore.read(existing)?.folders == [projRoot + "/alpha", projRoot + "/groupe/beta"])
        }
        let created = try? ProjectStore.create(name: "Mon projet", folders: [projRoot + "/alpha"], in: projRoot + "/Workspaces")
        let createdText = created.flatMap { try? String(contentsOf: $0.file, encoding: .utf8) } ?? ""
        check("nouveau projet : dans Workspaces/, chemin relatif « ../alpha »", createdText.contains("\"../alpha\"")
              && ProjectStore.read(created?.file ?? existing)?.folders == [projRoot + "/alpha"])
        check("nouveau projet : jamais d'écrasement", (try? ProjectStore.create(name: "Mon projet", folders: [], in: projRoot + "/Workspaces")) == nil)
        check("projets : workspaces du dossier et de Workspaces/", ProjectStore.load(root: projRoot, workspaces: projRoot + "/Workspaces").map(\.name) == ["Ancien", "Mon projet"])
        if let created, let renamed = try? ProjectStore.rename(created, to: "Renommé") {
            check("projet renommé : même dossiers", ProjectStore.read(renamed.file)?.folders == [projRoot + "/alpha"] && !fm.fileExists(atPath: created.file.path))
        }
        // Discussion d'un projet : cwd = dépôt principal, les autres en --add-dir.
        let twoRepos = CapriProject(file: existing, folders: [projRoot + "/alpha", projRoot + "/groupe/beta"])
        check("discussion de projet : cwd = principal (1er par défaut), autres en --add-dir",
              twoRepos.workingDirectory(main: nil) == projRoot + "/alpha" && twoRepos.extraDirectories(main: nil) == [projRoot + "/groupe/beta"]
              && twoRepos.workingDirectory(main: projRoot + "/groupe/beta") == projRoot + "/groupe/beta"
              && twoRepos.extraDirectories(main: projRoot + "/groupe/beta") == [projRoot + "/alpha"])
        let addDirArgs = AgentRunner.arguments(options: AgentOptions(), title: "T", context: "C", worktreeName: nil, resume: nil, addDirs: ["/p/b", "/p/c"])
        check("arguments : un --add-dir par dépôt", addDirArgs.indices.filter { addDirArgs[$0] == "--add-dir" }.map { addDirArgs[$0 + 1] } == ["/p/b", "/p/c"])
        // Le lien projet ↔ session survit à une relance (agents.json).
        let linked = AgentRunner(folder: projRoot + "/alpha", repo: nil, options: AgentOptions(), title: "Lié")
        linked.extraDirectories = [projRoot + "/groupe/beta"]
        linked.projectFile = existing.path
        linked.apply(["type": "system", "subtype": "init", "session_id": "s-proj", "cwd": projRoot + "/alpha"])
        if let saved = linked.saved(tabOpen: false, selected: false) {
            let back = AgentRunner.restored(saved, transcript: [])
            check("projet ↔ session gardé après relance", back.projectFile == existing.path && back.extraDirectories == [projRoot + "/groupe/beta"])
        }
        check("panneaux : le gauche est collé à gauche, même taille que le droit",
              EdgePanel.frame(for: CGRect(x: 0, y: 0, width: 1800, height: 1130), edge: .left) == CGRect(x: 0, y: 0, width: 450, height: 1130)
              && EdgePanel.frame(for: CGRect(x: 0, y: 0, width: 1800, height: 1130), edge: .right).width == 450)
        try? fm.removeItem(atPath: projRoot)
        // Alertes CI : seulement ce qui te concerne (les badges, eux, restent pour tout).
        let otherPR: [String: Any] = ["author": ["login": "quelquun"], "assignees": [["login": "autre"]], "reviewRequests": [],
                                      "closingIssuesReferences": [["number": 12]]]
        check("CI : PR d'un autre, sans lien → pas pour moi", !CIWatcher.isMine(pr: otherPR, login: "Dan13615", myIssues: [3]))
        check("CI : PR liée à mon ticket → pour moi", CIWatcher.isMine(pr: otherPR, login: "Dan13615", myIssues: [12]))
        check("CI : auteur, assigné ou relecteur → pour moi",
              CIWatcher.isMine(pr: ["author": ["login": "Dan13615"]], login: "Dan13615", myIssues: [])
              && CIWatcher.isMine(pr: ["assignees": [["login": "Dan13615"]]], login: "Dan13615", myIssues: [])
              && CIWatcher.isMine(pr: ["reviewRequests": [["login": "Dan13615"]]], login: "Dan13615", myIssues: [])
              && !CIWatcher.isMine(pr: ["author": ["login": "Dan13615"]], login: "", myIssues: []))
        check("CI : mes branches = dernier commit de mon e-mail", CIWatcher.branchesByAuthor(
            "main <autre@ex.fr>\nfeat/radar <Moi@Ex.fr>\nHEAD <moi@ex.fr>\n", email: "moi@ex.fr") == ["feat/radar"])
        let quiet = BranchCI(state: .failure, prNumber: 4, url: nil, mine: false)
        check("CI : alerte seulement si à moi, en local ou dépôt coché", !CIWatcher.shouldAlert(quiet, isLocal: false, repoChosen: false)
              && CIWatcher.shouldAlert(quiet, isLocal: true, repoChosen: false) && CIWatcher.shouldAlert(quiet, isLocal: false, repoChosen: true)
              && CIWatcher.shouldAlert(BranchCI(state: .failure, mine: true), isLocal: false, repoChosen: false))
        // Défilement : à l'ouverture en bas ; position retrouvée si on lisait plus haut.
        check("journal : première ouverture → en bas", JournalScroll.initialTarget(memory: JournalScroll.Memory()).id == JournalScroll.bottomID)
        check("journal : on lisait plus haut → même endroit", JournalScroll.initialTarget(
            memory: JournalScroll.Memory(pinnedToBottom: false, topID: "e42")).id == "e42")
        check("journal : « en bas » à 40 points près, contenu court = en bas",
              JournalScroll.isAtBottom(offset: 960, visible: 600, content: 1590) && !JournalScroll.isAtBottom(offset: 200, visible: 600, content: 1590)
              && JournalScroll.isAtBottom(offset: 0, visible: 600, content: 300))
        let named = AgentRunner(folder: "/tmp", repo: nil, options: AgentOptions(), title: "Premiers mots")
        named.apply(["type": "system", "subtype": "session_title_changed", "title": "Nom de Claude Code"])
        named.suggestTitle("Titre de haiku")
        check("titre : le nom donné par Claude Code passe avant haiku", named.title == "Nom de Claude Code")
        var options = AgentOptions()
        options.model = "opus"; options.effort = "high"; options.mode = "acceptEdits"
        let args = AgentRunner.arguments(options: options, title: "T", context: "C", mcpConfig: "{}", worktreeName: "wt", resume: nil)
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).map { args[$0 + 1] } }
        check("arguments : modèle, effort, mode, worktree",
              value("--model") == "opus" && value("--effort") == "high" && value("--permission-mode") == "acceptEdits" && value("--worktree") == "wt")
        check("arguments : autorisations par stdio + pas de Co-Authored-By",
              value("--permission-prompt-tool") == "stdio" && (value("--settings") ?? "").contains("includeCoAuthoredBy"))
        check("arguments : ni --setting-sources ni persona", !args.contains("--setting-sources") && !args.contains("--system-prompt"))
        let byDefault = AgentRunner.arguments(options: AgentOptions(), title: "T", context: "C", mcpConfig: nil, worktreeName: nil, resume: "abc")
        check("arguments : modèle par défaut = pas de --model, reprise = --resume",
              !byDefault.contains("--model") && !byDefault.contains("--effort") && byDefault.contains("--resume"))
        check("versions : 2.1.99 < 2.1.332", ClaudeCLI.compare("2.1.99", "2.1.332") && !ClaudeCLI.compare("2.1.332", "2.1.278"))
        let folder = home + "/Project/demo"
        // Autorisations comme l'extension : les demandes et suggestions viennent du CLI (stdio).
        let bashSuggestion: [[String: Any]] = [["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "npm test:*"]],
                                                 "behavior": "allow", "destination": "localSettings"]]
        check("carte Bash : Oui / ne plus demander « npm test:* » dans ce projet / Non / Non et dire quoi faire",
              AgentGate.choices(suggestions: bashSuggestion) == ["Oui", "Oui, et ne plus demander « npm test:* » dans ce projet", "Non", "Non, et dire quoi faire…"])
        check("carte modif : « toutes les modifs de la session » (setMode acceptEdits)",
              AgentGate.suggestionLabel([["type": "setMode", "mode": "acceptEdits", "destination": "session"]]) == "Oui, toutes les modifs de la session")
        check("carte sans suggestion : Oui / Non / Non et dire quoi faire", AgentGate.choices(suggestions: []).count == 3)
        let stdioArgs = AgentRunner.arguments(options: AgentOptions(), title: "T", context: "C", worktreeName: nil, resume: nil)
        check("arguments : demandes d'autorisation par stdio, sans relais MCP",
              stdioArgs.contains("stdio") && !stdioArgs.contains("--mcp-config") && !stdioArgs.contains("mcp__capri_agent__approve"))
        check("mode : le dernier permissionMode d'un transcript VS Code",
              AgentModes.lastMode(in: #"{"permissionMode":"default"}\n{"permissionMode":"auto"}"#) == "auto")
        check("mode « Comme dans VS Code » résolu (\(AgentModes.resolveDefault()))", !AgentModes.resolveDefault().isEmpty)
        // Questions de Claude (AskUserQuestion) : une carte, et les réponses dans updatedInput.answers.
        let asker = AgentRunner(folder: folder, repo: nil, options: AgentOptions(), title: "Q")
        asker.apply(["type": "control_request", "request_id": "q1", "request": ["subtype": "can_use_tool", "tool_name": "AskUserQuestion",
            "input": ["questions": [["question": "Quelle couleur ?", "header": "Couleur", "multiSelect": false,
                                     "options": [["label": "Rouge", "description": ""], ["label": "Bleu", "description": "le ciel"]]]]]]])
        check("questions : une carte avec les options (pas une simple autorisation)",
              asker.pendingPermission?.kind == .question && asker.pendingPermission?.questions.first?.options.map(\.label) == ["Rouge", "Bleu"]
              && asker.light == .waiting)
        asker.answerQuestions(asker.pendingPermission!.id, answers: ["Quelle couleur ?": "Bleu"])
        check("questions : réponse enregistrée, plus rien en attente", asker.pendingPermission == nil && asker.entries.last?.answer == "Bleu")
        // Plan (ExitPlanMode) : une carte avec le plan et les choix de l'extension ; le mode suit.
        let planner = AgentRunner(folder: folder, repo: nil, options: AgentOptions(mode: "plan"), title: "P")
        planner.apply(["type": "control_request", "request_id": "p1", "request": ["subtype": "can_use_tool", "tool_name": "ExitPlanMode",
                                                                                   "input": ["plan": "## Plan\n1. créer hello.txt"]]])
        check("plan : une carte avec le plan et 3 choix", planner.pendingPermission?.kind == .plan
              && planner.pendingPermission?.detail.contains("hello.txt") == true && planner.pendingPermission?.choices == AgentGate.planChoices)
        planner.answerPlan(planner.pendingPermission!.id, choice: AgentGate.planChoices[0])
        check("plan : « accepter les modifs » passe en acceptEdits", planner.mode == "acceptEdits" && planner.pendingPermission == nil)
        check("transcript : résumé de la réponse VS Code",
              AgentRunner.answerSummary(#"Your questions have been answered: "A ?"="Oui", "B ?"="Rouge, Bleu". You can now"#) == "Oui · Rouge, Bleu")
        // Sessions gardées après une relance (agents.json).
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("capri-store-\(getpid())")
        try? FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let storeURL = storeDir.appendingPathComponent("agents.json")
        let now = Date()
        let kept = SavedAgent(sessionID: "s-1", folder: "/p/ped", workingDirectory: "/p/ped/.claude/worktrees/a", title: "Catalogue",
                              model: "sonnet", effort: "high", mode: "auto", persona: true, newWorktree: true,
                              createdAt: now.addingTimeInterval(-3600), lastActivity: now.addingTimeInterval(-60), state: "working",
                              tabOpen: true, selected: true)
        var old = kept
        old.sessionID = "s-old"; old.lastActivity = now.addingTimeInterval(-8 * 24 * 3600)
        AgentStore.save([kept, old], to: storeURL)
        let back = AgentStore.load(from: storeURL, now: now)
        check("agents.json : aller-retour fidèle (dates à la seconde)", back.count == 1 && back[0].sessionID == "s-1"
              && back[0].mode == "auto" && back[0].tabOpen && abs(back[0].lastActivity.timeIntervalSince(kept.lastActivity)) < 1)
        check("agents.json : au-delà de 7 jours, la session sort du hub", !back.contains { $0.sessionID == "s-old" })
        try? Data("{ cassé".utf8).write(to: storeURL)
        check("agents.json abîmé : aucune session, pas de plantage, fichier mis de côté",
              AgentStore.load(from: storeURL).isEmpty && FileManager.default.fileExists(atPath: storeURL.path + ".abime"))
        let restoredAgent = AgentRunner.restored(kept, transcript: [
            ["type": "user", "message": ["content": "Fais le catalogue"]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "q", "name": "AskUserQuestion",
                "input": ["questions": [["question": "Langue ?", "header": "Langue", "multiSelect": false, "options": [["label": "FR", "description": ""]]]]]]]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "q", "content": "The user did not answer the questions."]]]],
        ])
        check("restauration : travaillait à la fermeture → « interrompue »", restoredAgent.light == .interrupted && !restoredAgent.isRunning)
        check("restauration : historique relu, question passée en lecture seule",
              restoredAgent.entries.first?.kind == .prompt && restoredAgent.entries.contains { $0.kind == .question && $0.answer == "pas de réponse" }
              && !restoredAgent.isPending(restoredAgent.entries.first { $0.kind == .question }?.id ?? ""))
        check("restauration : réglages d'origine (dossier, mode, personnalité)",
              restoredAgent.sessionID == "s-1" && restoredAgent.workingDirectory == "/p/ped/.claude/worktrees/a"
              && restoredAgent.mode == "auto" && restoredAgent.usePersona && restoredAgent.options.model == "sonnet")
        check("restauration : rangée sous son worktree dans l'arbre",
              RadarTree.deepest(restoredAgent.workingDirectory, among: ["/p/ped", "/p/ped/.claude/worktrees/a"]) == "/p/ped/.claude/worktrees/a")
        var resumeOptions = restoredAgent.options
        resumeOptions.mode = restoredAgent.mode
        let resumeArgs = AgentRunner.arguments(options: resumeOptions, title: "Catalogue", context: "C", worktreeName: nil, resume: "s-1")
        check("reprise : --resume sans --fork-session, mêmes réglages, autorisations stdio",
              resumeArgs.contains("--resume") && !resumeArgs.contains("--fork-session") && resumeArgs.contains("sonnet")
              && resumeArgs.contains("high") && resumeArgs.contains("auto") && resumeArgs.contains("stdio") && !resumeArgs.contains("--worktree"))
        check("états : working/waiting → interrompue, error → rouge, finished → gris",
              AgentLight.restored("waiting") == .interrupted && AgentLight.restored("error") == .error && AgentLight.restored("finished") == .idle)
        let guardManager = AgentManager { CapriSettings() }
        guardManager.storeURL = storeURL
        guardManager.adoptForPreview(restoredAgent)
        guardManager.markLiveForTest(["s-1"])
        guardManager.send("coucou", to: restoredAgent)
        check("rouverte dans VS Code : lecture seule, rien n'est envoyé", restoredAgent.liveElsewhere && !restoredAgent.isRunning
              && !restoredAgent.entries.contains { $0.kind == .prompt && $0.text == "coucou" })
        try? FileManager.default.removeItem(at: storeDir)

        // L'arbre du hub : chaque session sous la ligne la plus précise.
        let treePaths = ["/p/ped", "/p/ped/.claude/worktrees/a", "/p/ped/.claude/worktrees/b", "/p/launcher", "/p/launcher/SHREK"]
        let placed = RadarTree.place([("s1", "/p/ped"), ("s2", "/p/ped/.claude/worktrees/a"), ("s3", "/p/ped/.claude/worktrees/b/src"),
                                      ("s4", "/p/launcher/SHREK"), ("s5", "/tmp/ailleurs"), ("s6", "/p/ped/packages/core")], among: treePaths)
        check("arbre : dépôt, 2 worktrees, sous-module, et « Autres sessions »",
              placed.byPath["/p/ped"] == ["s1", "s6"] && placed.byPath["/p/ped/.claude/worktrees/a"] == ["s2"]
              && placed.byPath["/p/ped/.claude/worktrees/b"] == ["s3"] && placed.byPath["/p/launcher/SHREK"] == ["s4"]
              && placed.byPath["/p/launcher"] == nil && placed.others == ["s5"])
        check("arbre : « ped2 » n'est pas dans « ped »", RadarTree.deepest("/p/ped2", among: treePaths) == nil)
        // Copier la réponse finale : le dernier texte de Claude avant le résultat, dans un presse-papiers privé.
        let copyEntries = [AgentEntry(id: "p", kind: .prompt, text: "fais"), AgentEntry(id: "t1", kind: .text, text: "Je regarde."),
                           AgentEntry(id: "s", kind: .text, text: "(sous-agent)", parent: "sous-agent"),
                           AgentEntry(id: "t2", kind: .text, text: "[humeur:fiere] ## Fini\n- **ok**"), AgentEntry(id: "r", kind: .result, text: "✓")]
        let final = AgentProgressView.finalAnswer(in: copyEntries, before: "r")
        check("copier : la réponse finale (pas le sous-agent)", final == "[humeur:fiere] ## Fini\n- **ok**")
        let privateBoard = NSPasteboard(name: NSPasteboard.Name("com.dan13615.capri.selftest"))
        let previousBoard = Clipboard.pasteboard
        Clipboard.pasteboard = privateBoard
        Clipboard.copy(MarkdownText.clean(final ?? ""))
        Clipboard.pasteboard = previousBoard
        check("copier : Markdown brut, sans balise d'humeur", privateBoard.string(forType: .string) == "## Fini\n- **ok**")
        privateBoard.releaseGlobally()
        check("personnalité : Capri + bloc d'adaptation avant le contexte",
              AgentRunner.context(folder: "/x", repo: nil, changedFiles: [], persona: true).contains("## Dans cette session de code")
              && !AgentRunner.context(folder: "/x", repo: nil, changedFiles: [], persona: false).contains("Dans cette session de code"))
        // Markdown en blocs.
        let md = MarkdownText.blocks("[humeur:joyeuse] # Titre\n\nDu **gras**.\n- un\n  - deux\n1. premier\n```swift\nlet a = 1\n```\n| a | b |\n> cité")
        check("markdown : bloc de code non fermé (pendant l'écriture) = du code",
              MarkdownText.blocks("Voici :\n```js\nlet a") == [.paragraph("Voici :"), .code(language: "js", text: "let a")])
        let aligned = MarkdownText.table("| a | b | c |\n| :--- | :---: | ---: |\n| 1 | 2 | 3 |")
        check("tableau : alignement par les « : »", aligned.alignments == [.leading, .center, .trailing])
        check("tableau juste après un paragraphe (sans ligne vide) = un tableau",
              MarkdownText.blocks("**Les catégories.** J'en propose 2 :\n| Nom | Exemples |\n| --- | --- |\n| `moteur`, erreur | `a`, `b` |").count == 2)
        let parsedTable = MarkdownText.table("| Catégorie | Exemples |\n| --- | --- |\n| `engine`, erreur moteur | `a\\|b`, `step_stuck` |\n| client | `auth_failed` |")
        check("tableau : en-tête, séparateur retiré, | dans le code gardé",
              parsedTable.header == ["Catégorie", "Exemples"] && parsedTable.rows.count == 2
              && parsedTable.rows[0] == ["`engine`, erreur moteur", "`a|b`, `step_stuck`"] && parsedTable.rows[1] == ["client", "`auth_failed`"])
        check("markdown : balise d'humeur retirée", MarkdownText.clean("[humeur:joyeuse] Salut") == "Salut")
        check("markdown : titre, paragraphe, listes, code, tableau, citation",
              md == [.heading(1, "Titre"), .paragraph("Du **gras**."), .bullet(indent: 0, marker: "•", text: "un"),
                     .bullet(indent: 1, marker: "•", text: "deux"), .bullet(indent: 0, marker: "1.", text: "premier"),
                     .code(language: "swift", text: "let a = 1"), .table("| a | b |"), .quote("cité")])

        let runner = AgentRunner(folder: folder, repo: nil, options: AgentOptions(), title: "Test")
        let fixtures: [[String: Any]] = [
            ["type": "system", "subtype": "init", "session_id": "s1", "cwd": folder],
            ["type": "system", "subtype": "session_title_changed", "title": "Titre du CLI", "session_id": "s1"],
            ["type": "stream_event", "event": ["type": "content_block_start", "content_block": ["type": "text"]]],
            ["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Je "]]],
            ["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "regarde."]]],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "Je regarde."],
                ["type": "tool_use", "id": "t1", "name": "TaskCreate", "input": ["subject": "Lire le code"]],
                ["type": "tool_use", "id": "t2", "name": "Edit", "input": ["file_path": folder + "/a.swift", "old_string": "a\nb", "new_string": "c"]],
                ["type": "tool_use", "id": "t3", "name": "Bash", "input": ["command": "swift build", "description": "Compile"]]]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t1", "content": "Task #1 created successfully: Lire le code"],
                ["type": "tool_result", "tool_use_id": "t2", "content": "ok"],
                ["type": "tool_result", "tool_use_id": "t3", "content": "Build complete!", "is_error": false]]]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t4", "name": "TaskUpdate", "input": ["taskId": "1", "status": "completed"]]]]],
            ["type": "result", "subtype": "success", "result": "Fini.", "duration_ms": 4200.0, "total_cost_usd": 0.05],
        ]
        for event in fixtures { runner.apply(event) }
        check("flux : session et titre du CLI", runner.sessionID == "s1" && runner.title == "Titre du CLI")
        check("flux : texte reçu par morceaux puis complet", runner.entries.contains { $0.kind == .text && $0.text == "Je regarde." && $0.state == .done })
        let edit = runner.entries.first { $0.tool == "Edit" }
        check("flux : Edit avec +1 −2 et diff", edit?.added == 1 && edit?.removed == 2 && edit?.target == "a.swift" && edit?.state == .done)
        check("flux : Bash avec commande et sortie", runner.entries.first { $0.tool == "Bash" }?.detail.contains("Build complete!") == true)
        check("flux : tâche créée puis cochée", runner.tasks == [AgentTask(id: "1", subject: "Lire le code", status: "completed")])
        check("flux : résultat et lumière verte", runner.entries.last?.kind == .result && runner.light == .finished)

        // Bandeau unique : quelle session montrer, quel écran, quelle taille pour le panneau de droite.
        func session(_ id: String, _ light: AgentLight, minutesAgo: Double, capri: Bool = true, front: Bool = false) -> RadarSession {
            RadarSession(id: id, light: light, title: id, branch: nil, folder: "/x", startedAt: Date().addingTimeInterval(-minutesAgo * 60),
                         isCapri: capri, isFrontWindow: front)
        }
        let pool = [session("vieux", .working, minutesAgo: 30), session("devant", .working, minutesAgo: 20, capri: false, front: true),
                    session("récent", .working, minutesAgo: 1), session("attend", .waiting, minutesAgo: 50, capri: false)]
        check("session : celle qui attend ta permission d'abord", RadarSummary.pick(pool).session?.id == "attend")
        check("session : +N = les autres actives", RadarSummary.pick(pool).others == 3)
        check("session : puis la fenêtre de devant si elle travaille", RadarSummary.pick(Array(pool.prefix(3))).session?.id == "devant")
        check("session : puis le dernier agent de Capri", RadarSummary.pick([pool[0], pool[2]]).session?.id == "récent")
        check("session : sinon la dernière", RadarSummary.pick([session("a", .idle, minutesAgo: 9), session("b", .idle, minutesAgo: 2, capri: false)]).session?.id == "b")
        check("session : aucune → rien", RadarSummary.pick([]).session == nil)
        let mac = SidePanelController.frame(for: CGRect(x: 0, y: 0, width: 1800, height: 1130))
        check("panneau droit MacBook : 450 × 1130 collé à droite", mac == CGRect(x: 1350, y: 0, width: 450, height: 1130))
        let m27 = SidePanelController.frame(for: CGRect(x: -372, y: 1169, width: 2560, height: 1440))
        check("panneau droit M27 : 640 × 1440 collé à droite", m27 == CGRect(x: 1548, y: 1169, width: 640, height: 1440))
        // Agrandi : zone utile (sans barre des menus ni Dock) moins 32 de marge, et le haut commence sous le bandeau.
        let macVisible = CGRect(x: 0, y: 70, width: 1800, height: 1060)      // MacBook 1800×1169 : barre des menus 39, Dock 70
        let macBig = SidePanelController.expandedFrame(for: macVisible)
        check("panneau agrandi MacBook : marges de 32, sous le bandeau", macBig == CGRect(x: 32, y: 102, width: 1736, height: 950)
              && macBig.maxY <= macVisible.maxY - EdgePanel.capsuleHeight)
        let m27Visible = CGRect(x: -372, y: 1169, width: 2560, height: 1415)  // M27 2560×1440 au-dessus : barre des menus 25
        let m27Big = SidePanelController.expandedFrame(for: m27Visible)
        check("panneau agrandi M27 : marges de 32, sous le bandeau", m27Big == CGRect(x: -340, y: 1201, width: 2496, height: 1305)
              && m27Big.maxY <= m27Visible.maxY - EdgePanel.capsuleHeight)
        check("panneau agrandi : jamais moins de 24 de marge", SidePanelController.expandedFrame(for: CGRect(x: 0, y: 0, width: 200, height: 200)).minX == 24)
        check("panneau droit : au moins 360 de large", SidePanelController.frame(for: CGRect(x: 0, y: 0, width: 1200, height: 800)).width == 360)
        let screens = NSScreen.screens
        check("écran du bandeau : celui choisi par son nom", RadarStripController.chooseScreen(preferred: screens.last!.localizedName, frontmost: screens.first, screens: screens) === screens.last!)
        check("écran du bandeau : sinon celui où je travaille", RadarStripController.chooseScreen(preferred: "", frontmost: screens.last, screens: screens) === screens.last!)
        check("écran du bandeau : nom inconnu → celui où je travaille, sinon le principal",
              RadarStripController.chooseScreen(preferred: "Écran débranché", frontmost: nil, screens: screens) === screens.first!)

        // Sessions externes : lecture du transcript (format interne de Claude Code).
        let viewer = AgentRunner(folder: folder, repo: nil, options: AgentOptions(), title: "ped-7d")
        viewer.hostLabel = "Visual Studio Code"
        for line: [String: Any] in [
            ["type": "user", "message": ["content": [["type": "text", "text": "<ide_opened_file>x</ide_opened_file>"], ["type": "text", "text": "Corrige le test"]]]],
            ["type": "ai-title", "aiTitle": "Corriger le test de connexion"],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "Je lance les tests."]]]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "x1", "name": "Bash", "input": ["command": "npm test"]]]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "x1", "content": "1 passing"]]]],
            ["type": "assistant", "isSidechain": true, "message": ["content": [["type": "tool_use", "id": "x2", "name": "Read", "input": ["file_path": folder + "/a.ts"]]]]],
            ["type": "data-flow-records", "records": []],
            ["type": "user", "isMeta": true, "message": ["content": "caché"]],
        ] { viewer.applyTranscript(line) }
        check("transcript : prompt sans les blocs techniques", viewer.entries.first?.kind == .prompt && viewer.entries.first?.text == "Corrige le test")
        check("transcript : titre IA", viewer.title == "Corriger le test de connexion")
        check("transcript : outil avec sortie", viewer.entries.first { $0.tool == "Bash" }?.detail.contains("1 passing") == true)
        check("transcript : sous-agent indenté, lignes inconnues ignorées",
              viewer.entries.first { $0.tool == "Read" }?.parent == "sous-agent" && viewer.entries.count == 4)
        let forked = AgentRunner.arguments(options: AgentOptions(), title: "T", context: "C", mcpConfig: nil, worktreeName: nil, resume: "abc", fork: true)
        check("Continuer ici : --resume + --fork-session", forked.contains("--fork-session") && forked.contains("abc"))

        print("\n── Verrous IDE (~/.claude/ide, sans le jeton)")
        let locks = IDELock.readAll()
        if locks.isEmpty { print("  (aucun : VS Code fermé, ou extension Claude Code absente)") }
        for lock in locks {
            print("  port \(lock.port) · pid \(lock.pid) · \(lock.ideName)")
            for folder in lock.workspaceFolders { print("    \(folder)") }
        }

        print("\n── Écrans")
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for screen in NSScreen.screens {
            print("  #\(screen.displayID) \(screen.localizedName) \(NSStringFromRect(screen.frame)) visible \(NSStringFromRect(screen.visibleFrame))")
        }

        print("\n── Fenêtres VS Code (Accessibilité)")
        var windowFolders: [String] = []
        if AXIsProcessTrusted() {
            let windows = WindowWatcher.readWindows().map(\.window)
            if windows.isEmpty { print("  (aucune fenêtre VS Code ouverte)") }
            for window in windows {
                let frame = WindowWatcher.cocoaFrame(fromAX: window.axFrame, primaryScreenHeight: primaryHeight)
                let screen = Hub.screen(for: frame, among: NSScreen.screens)
                print("  « \(window.title) » écran #\(screen?.displayID ?? 0) AX \(NSStringFromRect(window.axFrame)) → Cocoa \(NSStringFromRect(frame))")
                for folder in window.folders { print("    \(folder)") }
                windowFolders += window.folders
            }
        } else {
            print("  (Accessibilité non autorisée pour ce programme : rien à lire. L'app la demande quand le radar s'allume.)")
        }

        print("\n── Git (lecture seule, GIT_OPTIONAL_LOCKS=0)")
        // Les dossiers des verrous et des fenêtres, plus ceux de ~/Project pour montrer le regroupement.
        let project = home + "/Project"
        var demo: [String] = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: project))?.sorted() ?? [] where !name.hasPrefix(".") {
            let path = project + "/" + name
            demo.append(path)
            if name.hasSuffix("-wt") {   // un dossier qui range des worktrees
                for sub in (try? FileManager.default.contentsOfDirectory(atPath: path))?.sorted() ?? [] where !sub.hasPrefix(".") {
                    demo.append(path + "/" + sub)
                }
            }
        }
        var folders: [String] = []
        for folder in locks.flatMap(\.workspaceFolders) + windowFolders + demo where !folders.contains(folder) { folders.append(folder) }
        let started = Date()
        let snapshot = Git.snapshot(folders: folders)
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        for group in snapshot.groups {
            print("  \(line(group.main))")
            for worktree in group.worktrees { print("    ⎇ \(line(worktree))") }
            for submodule in group.submodules { print("    ◫ \(line(submodule))") }
        }
        print("  (\(folders.count) dossiers, \(snapshot.groups.count) groupes, lus en \(elapsed) ms)")
        let equipe = snapshot.groups.first { $0.main.name == "2026-equipe-04" }
        if let equipe {
            check("2026-equipe-04 : ses worktrees de 2026-equipe-04-wt sont regroupés dessous",
                  equipe.worktrees.contains { $0.path.contains("2026-equipe-04-wt/") })
        }
        if let launcher = snapshot.groups.first(where: { $0.main.name == "dev-launcher" }) {
            check("dev-launcher : ses sous-modules sont rangés dessous", !launcher.submodules.isEmpty)
        }

        // `--render <dossier>` : dessine le bandeau (replié, déplié, sans autorisation) en PNG,
        // avec les vrais dépôts lus ci-dessus et deux fausses fenêtres.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--render"), index + 1 < arguments.count {
            render(snapshot: snapshot, to: arguments[index + 1])
        }

        print("\n\(passed) réussis, \(failed) échoués")
        exit(failed == 0 ? 0 : 1)
    }

    /// Échelle des rendus PNG : 2 (écran Retina du MacBook) par défaut, CAPRI_RENDER_SCALE=1 pour le M27.
    static var renderScale: CGFloat { CGFloat(Double(ProcessInfo.processInfo.environment["CAPRI_RENDER_SCALE"] ?? "2") ?? 2) }

    private static func render(snapshot: GitSnapshot, to directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        func fake(_ title: String, _ folders: [String], x: CGFloat) -> RadarWindow {
            let window = VSCodeWindow(id: title, pid: 0, title: title, axFrame: CGRect(x: x, y: 40, width: 900, height: 700), folders: folders)
            var groups: [GitRepoGroup] = []
            var open = Set<String>()
            for folder in folders {
                guard let path = snapshot.repoForFolder[folder] else { continue }
                open.insert(path)
                if let group = snapshot.group(containing: path), !groups.contains(where: { $0.id == group.id }) { groups.append(group) }
            }
            let primary = folders.first.flatMap { snapshot.repoForFolder[$0] }.flatMap { snapshot.repo(at: $0) }
            return RadarWindow(window: window, primary: primary, groups: groups, openPaths: open)
        }
        let project = NSHomeDirectory() + "/Project"
        let windows = [
            fake("RadarStrip.swift - Capri - ~/Project/Capri", [project + "/Capri"], x: 0),
            fake("app.ts - dev-launcher (Workspace)", ["ped", "SHREK", "app-notary", "origin"].map { project + "/dev-launcher/" + $0 }, x: 500),
            fake("main.py - talent-engine - ~/Project/2026-equipe-04-wt/talent-engine", [project + "/2026-equipe-04-wt/talent-engine"], x: 900),
        ]
        let hub = Hub()
        let agents = AgentManager { CapriSettings() }
        let state = RadarStripState(screenID: 1)
        state.isPrimary = true
        hub.preview(screens: [RadarScreen(id: 1, windows: windows)], trusted: true)
        func save(_ name: String) {
            let view = RadarStripView(hub: hub, agents: agents, state: state, ci: CIWatcher(), onRaise: { _ in }, onSize: { _ in })
            let renderer = ImageRenderer(content: view.background(Color(white: 0.25)))
            renderer.scale = renderScale
            guard let image = renderer.cgImage,
                  let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: directory).appendingPathComponent(name) as CFURL,
                                                                    UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            print("  → \(directory)/\(name)")
        }
        print("\n── Rendu du bandeau")
        save("radar-replie-sans-session.png")

        // La pile d'alertes, telle qu'elle descend du bandeau.
        let stack = RadarAlertStack()
        stack.tailPosition = 120
        stack.visible = [
            RadarAlert(label: "claude", title: "Claude a fini · Capri (radar)",
                       text: "J'ai ajouté le mode radar : l'avatar se cache et les alertes descendent du bandeau…", time: "14:32",
                       actions: [.init(title: "Ouvrir", isPrimary: true) {}, .init(title: "OK") {}]),
            RadarAlert(label: "rappel", title: "Point hebdo équipe", text: "Dans 10 minutes : Point hebdo équipe. Lien de visio prêt.",
                       time: "à 15 h", actions: [.init(title: "OK", isPrimary: true) {}, .init(title: "Dans 5 min") {}, .init(title: "Ouvrir") {}]),
            RadarAlert(label: "réponse", title: "Capri a répondu", text: "C'est noté, Daniil ! À 11 h 05 je te le rappelle.",
                       time: "14:30", actions: [.init(title: "Ouvrir", isPrimary: true) {}]),
        ]
        // Le lanceur, la vue d'avancée et les lumières.
        func png<V: View>(_ view: V, _ name: String) {
            let renderer = ImageRenderer(content: view.background(Color(white: 0.25)))
            renderer.scale = renderScale
            guard let image = renderer.cgImage,
                  let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: directory).appendingPathComponent(name) as CFURL,
                                                                    UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            print("  → \(directory)/\(name)")
        }
        let capriRepo = snapshot.repo(at: project + "/Capri")
        let launcher = LauncherModel(folder: project + "/Capri", repo: capriRepo,
                                     options: AgentOptions(model: "sonnet", effort: "high", mode: "default", newWorktree: false),
                                     models: [ClaudeModelInfo(value: "sonnet", displayName: "Sonnet", description: "", efforts: ["low", "medium", "high"]),
                                              ClaudeModelInfo(value: "haiku", displayName: "Haiku", description: "", efforts: [])],
                                     busyWarning: "Un agent de Capri travaille déjà ici : coche « Nouveau worktree » pour l'isoler.")
        launcher.prompt = "Ajoute un bouton « Copier le chemin » dans la ligne d'un dépôt du radar, puis lance les tests."
        let demo = AgentRunner(folder: project + "/Capri", repo: capriRepo, options: AgentOptions(model: "sonnet"), title: "Bouton copier le chemin")
        let file = project + "/Capri/Sources/Capri/Hub/RadarStrip.swift"
        for event: [String: Any] in [
            ["type": "system", "subtype": "init", "session_id": "demo", "cwd": project + "/Capri"],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "Je regarde comment sont dessinées les lignes du radar."],
                ["type": "tool_use", "id": "a", "name": "TaskCreate", "input": ["subject": "Ajouter le bouton dans row()"]],
                ["type": "tool_use", "id": "b", "name": "TaskCreate", "input": ["subject": "Compiler et lancer les tests"]],
                ["type": "tool_use", "id": "c", "name": "Grep", "input": ["pattern": "func row", "path": project + "/Capri/Sources"]],
                ["type": "tool_use", "id": "d", "name": "Read", "input": ["file_path": file]]]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "a", "content": "Task #1 created"],
                ["type": "tool_result", "tool_use_id": "b", "content": "Task #2 created"],
                ["type": "tool_result", "tool_use_id": "c", "content": "1 match"], ["type": "tool_result", "tool_use_id": "d", "content": "…"]]]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "e", "name": "TaskUpdate", "input": ["taskId": "1", "status": "completed"]],
                ["type": "tool_use", "id": "f", "name": "Edit", "input": ["file_path": file, "old_string": "            Spacer(minLength: 0)",
                                                                          "new_string": "            Button(\"⧉\") { copy(repo.path) }\n            Spacer(minLength: 0)"]],
                ["type": "tool_use", "id": "g", "name": "TaskUpdate", "input": ["taskId": "2", "status": "in_progress"]],
                ["type": "tool_use", "id": "h", "name": "Bash", "input": ["command": "swift build -c release", "description": "Compiler"]]]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "f", "content": "ok"]]]],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "## Bouton ajouté\nJ'ai glissé un **⧉** au bout de chaque ligne :\n- clic = le chemin copié\n- rien d'autre ne bouge\n\n| Catégorie | D'où vient l'erreur | Exemples |\n| --- | --- | --- |\n| `engine`, erreur moteur | notre production | `production_incident`, `step_stuck` |\n| `syndic`, erreur syndic | l'extranet du syndic | `site_unreachable` |\n\n```swift\nButton(\"⧉\") { Clipboard.copy(repo.path) }\n```"]]]],
            ["type": "control_request", "request_id": "req1", "request": ["subtype": "can_use_tool", "tool_name": "Bash",
                "input": ["command": "swift build -c release", "description": "Compiler"],
                "permission_suggestions": [["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "swift build:*"]],
                                            "behavior": "allow", "destination": "localSettings"]]]],
        ] { demo.apply(event) }
        // Le bandeau avec une session qui travaille (+1 autre), puis déplié.
        agents.adoptForPreview(demo)
        let other = AgentRunner(folder: project + "/2026-equipe-04-wt/talent-engine", repo: snapshot.repo(at: project + "/2026-equipe-04-wt/talent-engine"),
                                options: AgentOptions(), title: "Tests du moteur de talents")
        other.apply(["type": "result", "subtype": "success", "result": "ok", "duration_ms": 1000.0])
        agents.adoptForPreview(other)
        // Une session restaurée « interrompue » (après une relance), sous Capri.
        let resumed = AgentRunner.restored(SavedAgent(sessionID: "r", folder: project + "/Capri", workingDirectory: project + "/Capri",
                                                      title: "Catalogue Origin", model: "", effort: "", mode: "auto", persona: true,
                                                      newWorktree: false, createdAt: Date(), lastActivity: Date(), state: "working",
                                                      tabOpen: true, selected: false),
                                           transcript: [["type": "user", "message": ["content": "Fais le catalogue figé des états Origin"]],
                                                        ["type": "assistant", "message": ["content": [["type": "text", "text": "## Ce que j'ai lu\n- les **statuts** Origin\n- le callback de production"]]]]])
        agents.adoptForPreview(resumed)
        save("radar-replie-avec-session.png")
        state.expanded = true
        save("radar-deplie.png")
        state.expanded = false
        hub.preview(screens: [], trusted: false)
        save("radar-autorisation.png")

        MarkdownText.renderingForPNG = true
        // Le panneau de droite (1/4 de la largeur, toute la hauteur) sur les deux écrans.
        let side = SidePanelModel()
        side.tabs = [.agent(demo), .agent(other), .agent(resumed), .draft(launcher)]
        side.selected = SideTab.agent(demo).id
        for (name, visible) in [("macbook", CGRect(x: 0, y: 0, width: 1800, height: 1130)), ("m27", CGRect(x: -372, y: 1169, width: 2560, height: 1415))] {
            let frame = SidePanelController.frame(for: visible)
            png(SidePanelView(model: side, actions: { SideActions() }, rendering: true).frame(width: frame.width, height: frame.height),
                "panneau-droite-\(name).png")
        }
        // Les cartes de question et de plan.
        let cards = AgentRunner(folder: project + "/Capri", repo: capriRepo, options: AgentOptions(), title: "Catalogue des états")
        cards.apply(["type": "control_request", "request_id": "q", "request": ["subtype": "can_use_tool", "tool_name": "AskUserQuestion",
            "input": ["questions": [
                ["question": "Quelle langue pour les libellés ?", "header": "Langue", "multiSelect": false,
                 "options": [["label": "Français", "description": "comme le reste de l'app"], ["label": "Anglais", "description": "comme l'API"]]],
                ["question": "Quels états garder ?", "header": "États", "multiSelect": true,
                 "options": [["label": "en_cours", "description": ""], ["label": "bloqué", "description": "attend un tiers"], ["label": "abandonné", "description": ""]]]]]]])
        cards.apply(["type": "control_request", "request_id": "p", "request": ["subtype": "can_use_tool", "tool_name": "ExitPlanMode",
            "input": ["plan": "## Plan\n1. Écrire `states.ts`\n2. Ajouter les **libellés** i18n\n3. Lancer les tests"]]])
        // Le panneau des projets (à gauche), avec les vrais dépôts de ~/Project.
        let projectsModel = ProjectsModel()
        projectsModel.root = { "~/Project" }
        let realRoot = project
        let realRepos = ProjectStore.repositories(root: realRoot)
        var realInfo: [String: GitRepoInfo] = [:]
        let ped = ["dev-launcher/ped", "dev-launcher/SHREK", "dev-launcher/app-notary"].map { realRoot + "/" + $0 }
        for path in Set(realRepos.prefix(40) + ped) { if let repo = Git.info(for: path) { realInfo[path] = repo } }
        projectsModel.preview(projects: [CapriProject(file: URL(fileURLWithPath: realRoot + "/Workspaces/Projet PED.code-workspace"), folders: ped),
                                         CapriProject(file: URL(fileURLWithPath: realRoot + "/Workspaces/Capri.code-workspace"), folders: [realRoot + "/Capri"])],
                              repositories: realRepos, info: realInfo)
        projectsModel.notice = "✓ Projet « Capri » créé : ~/Project/Workspaces/Capri.code-workspace"
        png(ProjectsPanelView(model: projectsModel, agents: AgentManager { CapriSettings() }, hub: Hub(), ci: CIWatcher(),
                              actions: { ProjectActions() }, rendering: true).frame(width: 450, height: 900), "projects.png")
        projectsModel.startCreating()
        projectsModel.editor?.toggle(realRoot + "/Capri")
        projectsModel.editor?.name = "Mon projet"
        png(ProjectsPanelView(model: projectsModel, agents: AgentManager { CapriSettings() }, hub: Hub(), ci: CIWatcher(),
                              actions: { ProjectActions() }, rendering: true).frame(width: 450, height: 900), "projects-editor.png")
        png(AgentProgressView(agent: cards, onSend: { _, _ in }, onStop: {}, onClose: {}, onOpenVSCode: {}, onTerminal: {}, onRemove: {}, rendering: true)
            .frame(width: 460, height: 900).background(Theme.background), "cartes-question-plan.png")
        side.selected = SideTab.agent(resumed).id
        png(SidePanelView(model: side, actions: { SideActions() }, rendering: true).frame(width: 450, height: 700), "onglet-restaure.png")
        side.selected = SideTab.draft(launcher).id
        side.expanded = true
        side.selected = SideTab.agent(demo).id
        let big = SidePanelController.expandedFrame(for: CGRect(x: 0, y: 70, width: 1800, height: 1060))
        png(SidePanelView(model: side, actions: { SideActions() }, rendering: true).frame(width: big.width, height: big.height), "panneau-agrandi-macbook.png")
        let bigM27 = SidePanelController.expandedFrame(for: CGRect(x: -372, y: 1169, width: 2560, height: 1415))
        png(SidePanelView(model: side, actions: { SideActions() }, rendering: true).frame(width: bigM27.width, height: bigM27.height), "panneau-agrandi-m27.png")
        side.expanded = false
        side.selected = SideTab.draft(launcher).id
        let small = SidePanelController.frame(for: CGRect(x: 0, y: 0, width: 1800, height: 1130))
        png(SidePanelView(model: side, actions: { SideActions() }, rendering: true).frame(width: small.width, height: small.height),
            "panneau-droite-nouvelle-discussion.png")
        png(HStack(spacing: 14) {
            ForEach([("travaille", AgentLight.working), ("attend", .waiting), ("fini", .finished), ("vu", .idle), ("erreur", .error)], id: \.0) { item in
                HStack(spacing: 5) { AgentLightView(light: item.1, size: 9); Text(item.0).font(Theme.mono(11)).foregroundStyle(Theme.text) }
            }
        }.padding(12), "agent-lumieres.png")

        let renderer = ImageRenderer(content: RadarAlertsView(stack: stack) { _, _ in }.background(Color(white: 0.25)))
        renderer.scale = renderScale
        if let image = renderer.cgImage,
           let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: directory).appendingPathComponent("radar-alertes.png") as CFURL,
                                                             UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
            print("  → \(directory)/radar-alertes.png")
        }
    }

    private static func line(_ repo: GitRepoInfo) -> String {
        var text = "\(repo.name) · \(repo.branchLabel) · \(repo.changedLabel)"
        if let sync = repo.syncLabel { text += " · \(sync)" }
        return text + "  [\(repo.path)]"
    }
}
