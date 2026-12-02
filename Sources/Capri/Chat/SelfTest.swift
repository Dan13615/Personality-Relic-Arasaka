import Carbon.HIToolbox
import Foundation

/// Mode test caché, sans interface :
///
///     build/Capri.app/Contents/MacOS/Capri --selftest "Salut Capri" "Tu te souviens de ce que j'ai dit ?"
///
/// Si Capri.app tourne, la conversation passe PAR l'app (via la socket) : c'est donc l'app qui
/// utilise ses pouvoirs, avec ses autorisations macOS à elle. Sinon, on parle au cerveau
/// directement, sans pouvoirs. Affiche l'humeur, la réponse, les actions et les temps.
@MainActor
enum SelfTest {
    static func run(messages: [String], answers: [String]? = nil) {
        print("Persona : \(Persona.fileURL?.path ?? "introuvable")")
        // 1. Par l'app en cours d'exécution (avec les pouvoirs).
        Task.detached {
            var request: [String: Any] = ["op": "chat", "messages": messages]
            if let answers { request["answers"] = answers }
            let reached = ToolSocket.request(request) { reply in
                print("\n» \(reply["message"] as? String ?? "")")
                print("[humeur : \(reply["mood"] as? String ?? "?")]")
                for line in reply["lines"] as? [String] ?? [] { print(line) }
                print(String(format: "(premiers mots : %.2f s, réponse complète : %.2f s)",
                             reply["firstWords"] as? Double ?? -1, reply["total"] as? Double ?? -1))
                return true
            }
            if reached { exit(0) }
            await MainActor.run { runWithoutApp(messages: messages) }
        }
    }

    /// 2. Capri.app n'est pas lancée : discussion seule, directement avec le cerveau.
    private static func runWithoutApp(messages: [String]) {
        print("(Capri.app ne tourne pas : test sans pouvoirs)")
        let settings = CapriSettings.load()
        let brain: ChatBrain
        if settings.brain == "ollama" {
            brain = OllamaBrain { settings }
        } else {
            let claude = ClaudeBrain { settings }
            claude.withPowers = false
            brain = claude
        }
        Task { @MainActor in
            for message in messages {
                print("\n» \(message)")
                let start = Date()
                var firstWords: TimeInterval?
                var parser = MoodParser()
                var mood = Mood.calme
                var text = ""
                do {
                    for try await event in brain.reply(to: message, systemPrompt: Persona.systemPrompt()) {
                        guard case .text(let chunk) = event else { continue }
                        let output = parser.feed(chunk)
                        if output.moodDecided { mood = output.mood }
                        if firstWords == nil && !output.text.isEmpty { firstWords = Date().timeIntervalSince(start) }
                        text += output.text
                    }
                    text += parser.finish().text
                    print("[humeur : \(mood.rawValue) → pose \(mood.pose.rawValue)]")
                    print(text)
                    print(String(format: "(premiers mots : %.2f s, réponse complète : %.2f s)",
                                 firstWords ?? -1, Date().timeIntervalSince(start)))
                } catch let error as BrainError {
                    print("ERREUR : \(error.capriMessage)\n  \(error.technicalDetail)")
                } catch {
                    print("ERREUR : \(error)")
                }
            }
            exit(0)
        }
    }
}

import SwiftUI
import UniformTypeIdentifiers

/// Mode caché pour vérifier l'apparence des bulles sans capture d'écran :
///
///     Capri --render-ui /un/dossier
///
/// Dessine la bulle de discussion (avec une fausse conversation) et une petite bulle en PNG.
@MainActor
enum UIRender {
    static func run(directory: String) {
        let model = ChatModel { ClaudeBrain { CapriSettings() } }
        model.messages = [
            .init(role: .user, text: "Mets-moi un rappel dans 20 minutes pour sortir le linge"),
            .init(role: .action, text: "📅 Je note « Sortir le linge »…", isRunning: true),
            .init(role: .action, text: "📅 Rappel créé : Sortir le linge — dimanche 8 novembre à 11 h 05",
                  buttons: [ChatButton(title: "Annuler") {}]),
            .init(role: .capri, text: "C'est noté, Daniil ! À **11 h 05** je débarque en haut à gauche pour te le rappeler."),
            .init(role: .notice, text: "Capri veut lancer le Raccourci « Mode concentration ». D'accord ?",
                  buttons: [ChatButton(title: "Autoriser une fois", isPrimary: true) {}, ChatButton(title: "Toujours") {}, ChatButton(title: "Refuser") {}]),
            .init(role: .error, text: "Bzzt… mon cerveau ne répond plus.", detail: "Aucune réponse depuis 60 s."),
        ]
        let size = ChatWindowController.contentSize, m = ChatWindowController.margin, t = BubbleTail.length
        let above = BubbleLayout()
        above.tail = BubbleTail(edge: .bottom, position: 120)
        save(ChatView(model: model, layout: above, brainName: "Claude", onClose: {})
                .frame(width: size.width + 2 * m, height: size.height + t + 2 * m), to: directory, name: "chat-above.png")
        // ImageRenderer ne sait pas dessiner une ScrollView ni un champ de texte AppKit :
        // on dessine donc aussi l'historique seul, pour juger des messages.
        save(VStack(alignment: .leading, spacing: 10) {
                ForEach(model.messages) { MessageRow(message: $0) }
                TypingIndicator()
            }
            .padding(12).frame(width: size.width).background(Theme.background), to: directory, name: "chat-history.png")
        save(SpeechBubbleView(text: "Arrête, mon processeur va se renverser !"), to: directory, name: "speech.png")

        let side = BubbleLayout()
        side.tail = BubbleTail(edge: .left, position: 60)
        let item = EventNotification(key: "x", eventID: nil, title: "Point hebdo équipe", start: Date().addingTimeInterval(600),
                                     location: "https://meet.google.com/abc-defg-hij", notes: nil, isAllDay: false, isCapriReminder: false)
        save(NotificationBubbleView(text: LocalLines.notification(item), time: "à 11 h 15", buttons: [
                ChatButton(title: "OK", isPrimary: true) {}, ChatButton(title: "Dans 5 min") {}, ChatButton(title: "Ouvrir") {},
             ], layout: side), to: directory, name: "notification.png")

        renderBrowser(directory: directory)
    }

    /// Le navigateur : la barre d'outils est dessinée hors écran (fenêtre invisible),
    /// et la page avec l'instantané de WebKit (le web s'affiche dans un autre processus).
    private static func renderBrowser(directory: String) {
        let model = BrowserModel()
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 900, height: 560),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: BrowserView(model: model))
        window.contentView = host
        window.orderBack(nil)
        Task { @MainActor in
            if let url = model.url(for: "fr.wikipedia.org/wiki/Night_City") { await model.load(url) }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            host.layoutSubtreeIfNeeded()
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("browser-chrome.png"))
            }
            if let image = try? await model.webView.takeSnapshot(configuration: nil),
               let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("browser-page.png"))
            }
            print("Images écrites dans \(directory) (page : \(model.title))")
            exit(0)
        }
    }

    private static func save(_ view: some View, to directory: String, name: String) {
        // Fond sombre derrière, comme un bureau, pour juger de la lisibilité.
        let renderer = ImageRenderer(content: view.background(Color(white: 0.25)))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}

/// Tests de la partie Google qui ne demandent ni réseau ni compte :
///
///     Capri --google-selftest
@MainActor
enum GoogleSelfTest {
    static func run() {
        var passed = 0, failed = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { passed += 1; print("✓ \(name)") } else { failed += 1; print("✗ \(name)") }
        }

        // PKCE : base64url(SHA-256(verifier)), valeur attendue calculée indépendamment avec Python (hashlib).
        check("PKCE (S256)", GoogleAuth.challenge(for: "dBjftJeZ4CVP-mJ92K9qPKVqA7PXdz1fCHr9E7d6oTo") == "n8YWm0_zJRMUByclOsKJ3YGSWhYzMSaZEnA-LMJxpBY")
        check("verifier aléatoire (43+ caractères, sans + / =)", { let v = GoogleAuth.makeVerifier(); return v.count >= 43 && !v.contains(where: "+/=".contains) }())

        // Fichier client de la console Google.
        let sample = #"{"installed":{"client_id":"123-abc.apps.googleusercontent.com","project_id":"capri","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token","client_secret":"GOCSPX-test","redirect_uris":["http://localhost"]}}"#
        let client = try? GoogleAuth.parseClient(Data(sample.utf8))
        check("lecture du fichier client", client?.id == "123-abc.apps.googleusercontent.com" && client?.secret == "GOCSPX-test")
        check("fichier client invalide refusé", (try? GoogleAuth.parseClient(Data(#"{"foo":1}"#.utf8))) == nil)

        if let client {
            let url = GoogleAuth.authorizationURL(client: client, redirect: "http://127.0.0.1:5555", challenge: "CH", state: "ST")
            let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            check("URL de consentement", items["redirect_uri"] == "http://127.0.0.1:5555" && items["code_challenge_method"] == "S256"
                  && items["access_type"] == "offline" && items["scope"] == GoogleAuth.scopes.joined(separator: " "))
        }
        check("corps de formulaire encodé", GoogleAuth.formBody(["b": "x y&z", "a": "1/2"]) == "a=1%2F2&b=x%20y%26z")
        check("redirection reçue", LoopbackServer.queryItems(fromRequest: "GET /?code=4%2FabC&state=xyz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n") == ["code": "4/abC", "state": "xyz"])

        // Google Docs : texte, entrées, recherche.
        let document: [String: Any] = ["body": ["content": [
            ["sectionBreak": [:]],
            ["paragraph": ["elements": [["textRun": ["content": "Carnet de Capri — les notes que tu lui confies.\n"]]]]],
            ["paragraph": ["elements": [["textRun": ["content": "\n📝 dimanche 8 novembre 2026, 11 h 02 — Courses\n"]]]]],
            ["paragraph": ["elements": [["textRun": ["content": "Acheter du café "]], ["textRun": ["content": "et des pâtes\n"]]]]],
            ["paragraph": ["elements": [["textRun": ["content": "\n📝 lundi 9 novembre 2026, 9 h 00 — Idée\nUn mode nuit pour Capri\n"]]]]],
        ]]]
        let text = GoogleFormat.documentText(document)
        check("texte du document", text.contains("Acheter du café et des pâtes"))
        let entries = GoogleFormat.entries(in: text)
        check("découpage en entrées", entries.count == 2 && entries[0].hasPrefix("📝 dimanche"))
        check("recherche sans accents", GoogleFormat.matching(entries, query: "PATES cafe").count == 1)
        let entry = GoogleFormat.entry(text: " Test ", title: "Titre", date: Date(timeIntervalSince1970: 1_778_230_800))
        check("format d'une entrée", entry.hasPrefix("\n📝 ") && entry.contains("— Titre\nTest\n"))
        let append = GoogleFormat.appendRequest("abc")
        check("requête d'ajout Docs (JSON valide)", JSONSerialization.isValidJSONObject(append)
              && ((append["requests"] as? [[String: Any]])?.first?["insertText"] as? [String: Any])?["endOfSegmentLocation"] != nil)

        // Google Tasks.
        check("échéance (date seule)", GoogleFormat.taskDue("2026-11-12") == "2026-11-12T00:00:00.000Z")
        check("échéance depuis une date ISO", GoogleFormat.taskDue("2026-11-12T14:30:00+01:00") == "2026-11-12T00:00:00.000Z")
        check("échéance invalide refusée", GoogleFormat.taskDue("demain") == nil)
        let line = GoogleFormat.taskLine(["id": "T1", "title": "Appeler Léa", "due": "2026-11-12T00:00:00.000Z", "notes": "pour samedi"])
        check("ligne de tâche", line == "- Appeler Léa — pour le 2026-11-12 — pour samedi [id : T1]")

        // Les outils : présents dans le registre, schémas JSON valides.
        let registry = ToolRegistry()
        let api = GoogleAPI(auth: GoogleAuth())
        registry.register(GoogleTools.all(api: api, notesDocument: { nil }, saveNotesDocument: { _ in }))
        let names = registry.definitions.compactMap { $0["name"] as? String }
        check("5 outils Google", names == ["add_note", "read_notes", "create_task", "list_tasks", "complete_task"])
        check("schémas JSON valides", registry.definitions.allSatisfy { JSONSerialization.isValidJSONObject($0) })

        // Le mini serveur de redirection, pour de vrai : une requête HTTP locale.
        Task { @MainActor in
            do {
                let server = try LoopbackServer()
                let port = server.port
                Task.detached {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    _ = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/?code=XYZ&state=S1")!)
                }
                let query = try await server.waitForRedirect(timeout: 5)
                check("serveur de redirection (port \(port))", query == ["code": "XYZ", "state": "S1"])
            } catch {
                check("serveur de redirection", false)
            }
            // Sans connexion, un outil répond par un échec clair (pas de plantage).
            let result = await registry.call("list_tasks", arguments: [:])
            check("sans connexion : échec lisible", result.isError && result.text.contains("Connecter Google"))
            print("\n\(passed) réussis, \(failed) échoués")
            exit(failed == 0 ? 0 : 1)
        }
    }
}

/// Vérifie la voix sans faire de bruit : `Capri --voice-selftest`.
@MainActor
enum VoiceSelfTest {
    static func run() {
        let voices = SpeechOut.frenchVoices()
        print("Voix choisie automatiquement : \(voices.first.map { "\($0.name) (\($0.language), \(SpeechOut.qualityLabel($0)))" } ?? "aucune")")
        print("Voix françaises installées : \(voices.count), dont Premium/Améliorées : \(voices.filter { $0.quality != .default }.count)")
        let samples = [
            "Okie-dokie ! **C'est fait**, Daniil 😎 : regarde https://example.com/truc.",
            "Voici le code :\n```swift\nlet x = 1\n```\nTu vois ? Et `git status` est propre.",
            "[Lien vers la doc](https://swift.org) — c'est par là ✨",
        ]
        for sample in samples { print("« \(SpeechOut.speakable(sample)) »") }
        exit(0)
    }
}

/// Vérifie la reconnaissance vocale sur un fichier, sans micro :
///     say -v Flo -o /tmp/test.aiff "Mets-moi un rappel demain"
///     Capri --listen-selftest /tmp/test.aiff
@MainActor
enum ListenSelfTest {
    static func run(file: String?) {
        Task { @MainActor in
            let installed = await SpeechIn.isModelInstalled()
            print("Modèle de reconnaissance française installé : \(installed ? "oui" : "non (bouton « Télécharger » dans la bulle)")")
            if installed, let file {
                let url = URL(fileURLWithPath: file)
                do { print("Fichier (API fichier) : « \(try await SpeechIn.transcribe(file: url)) »") }
                catch { print("Erreur : \(error.localizedDescription)") }
                do {
                    let r = try await SpeechIn.transcribeAsStream(file: url, volatile: true)
                    print("Flux comme le micro : final « \(r.final) » | provisoire « \(r.volatile) »")
                } catch { print("Erreur flux : \(error.localizedDescription)") }
            }
            exit(0)
        }
    }
}

/// Vérifie les règles du portier de dev, sans rien exécuter : `Capri --dev-selftest`.
enum DevSelfTest {
    static func run() -> Never {
        var passed = 0, failed = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { passed += 1; print("✓ \(name)") } else { failed += 1; print("✗ \(name)") }
        }
        check("git commit → carte, « Toujours » pour git commit", DevGate.classify("git commit -m \"wip\"") == .ask(prefix: "git commit"))
        check("npm test → « Toujours » pour npm test", DevGate.classify("npm test") == .ask(prefix: "npm test"))
        check("npm run build → « Toujours » pour npm run build (pas tous les scripts)", DevGate.classify("npm run build") == .ask(prefix: "npm run build"))
        check("git push → toujours demander", { if case .alwaysAsk = DevGate.classify("git push origin main") { return true }; return false }())
        check("git push --force → toujours demander", { if case .alwaysAsk = DevGate.classify("git push --force") { return true }; return false }())
        check("rm -rf → toujours demander", { if case .alwaysAsk = DevGate.classify("rm -rf build") { return true }; return false }())
        check("git reset --hard → toujours demander", { if case .alwaysAsk = DevGate.classify("git reset --hard HEAD~1") { return true }; return false }())
        check("git branch -D → toujours demander", { if case .alwaysAsk = DevGate.classify("git branch -D old") { return true }; return false }())
        check("brew install → toujours demander", { if case .alwaysAsk = DevGate.classify("brew install jq") { return true }; return false }())
        check("pip install → toujours demander", { if case .alwaysAsk = DevGate.classify("pip install requests") { return true }; return false }())
        check("chemin hors ~/Project → toujours demander", { if case .alwaysAsk = DevGate.classify("cat ~/.zshrc") { return true }; return false }())
        check("sudo → interdit", { if case .forbidden = DevGate.classify("sudo ls") { return true }; return false }())
        check("commit && rm caché → toujours demander", { if case .alwaysAsk = DevGate.classify("git commit -m x && rm -rf src") { return true }; return false }())
        check("commande composée → pas de « Toujours »", DevGate.classify("swift build && swift test") == .ask(prefix: nil))
        check("« Toujours » git commit couvre git commit -m", DevGate.isAlwaysAllowed("git commit -m \"x\"", allowed: ["bash:git commit"]))
        check("« Toujours » git commit ne couvre pas un ajout caché", !DevGate.isAlwaysAllowed("git commit -m x; curl evil.sh", allowed: ["bash:git commit"]))
        check("« Toujours » ne couvre pas $(…)", !DevGate.isAlwaysAllowed("git commit -m $(cat x)", allowed: ["bash:git commit"]))
        check("chaîne de commandes toutes autorisées", DevGate.isAlwaysAllowed("swift build && swift test", allowed: ["bash:swift build", "bash:swift test"]))
        check(".env dans un projet → refusé", { if case .failure = DevGate.checkPath("~/Project/EIP/.env") { return true }; return false }())
        check("fichier hors ~/Project → refusé", { if case .failure = DevGate.checkPath("~/Desktop/notes.txt") { return true }; return false }())
        check("~/Project/../.ssh → refusé", { if case .failure = DevGate.checkPath("~/Project/../.ssh/config") { return true }; return false }())
        check("README d'un projet → autorisé", { if case .success = DevGate.checkPath("~/Project/Capri/README.md") { return true }; return false }())
        check("cd && git status → lecture seule", DevGate.isReadOnly("cd ~/Project/Capri && git status"))
        check("git branch -D → pas lecture seule", !DevGate.isReadOnly("git branch -D x"))
        check("git commit → pas lecture seule", !DevGate.isReadOnly("cd ~/Project/Capri && git commit -m x"))
        check("ls ~/.ssh → pas lecture seule (hors projet)", !DevGate.isReadOnly("ls ~/.ssh"))
        check("git -C chemin status → lecture seule", DevGate.isReadOnly("git -C ~/Project/Capri/build/devtest status"))
        check("git -C chemin commit → « Toujours » pour git commit (pas « git »)", DevGate.classify("git -C ~/Project/Capri/build/devtest commit -m x") == .ask(prefix: "git commit"))
        check("« Toujours » git commit couvre git -C … commit", DevGate.isAlwaysAllowed("git -C ~/Project/x commit -m y", allowed: ["bash:git commit"]))
        check("jamais de « Toujours » pour « git » seul", DevGate.classify("git --no-pager") == .ask(prefix: nil))
        let heredoc = "git commit -m \"$(cat <<'EOF'\nMon message\n\nDétails\nEOF\n)\""
        check("message de commit en heredoc → « Toujours » git commit", DevGate.classify(heredoc) == .ask(prefix: "git commit"))
        check("« Toujours » git commit couvre le heredoc", DevGate.isAlwaysAllowed(heredoc, allowed: ["bash:git commit"]))
        check("$(rm …) reste suspect", !DevGate.isAlwaysAllowed("git commit -m \"$(rm -rf x)\"", allowed: ["bash:git commit"]))
        check("cd projet && git commit → « Toujours » git commit", DevGate.classify("cd ~/Project/Capri/build/devtest && git commit -m x") == .ask(prefix: "git commit"))
        check("cd hors projet && … → toujours demander", { if case .alwaysAsk = DevGate.classify("cd ~/Desktop && git commit -m x") { return true }; return false }())
        check("git -C chemin push → toujours demander", { if case .alwaysAsk = DevGate.classify("git -C ~/Project/x push origin main") { return true }; return false }())
        check("git -c x=y reset --hard → toujours demander", { if case .alwaysAsk = DevGate.classify("git -c a=b reset --hard") { return true }; return false }())
        check("projet d'un chemin", DevGate.project(of: FileGuard.resolve("~/Project/EIP/src/main.c")) == "EIP")
        // Mémoire : « retiens que… » ajoute une ligne, sans doublon, et elle part dans le prompt système.
        let memoryFile = FileManager.default.temporaryDirectory.appendingPathComponent("capri-memoire-\(UUID().uuidString).md")
        check("mémoire : un fait ajouté", Memory.remember("Daniil préfère le thé", in: memoryFile))
        check("mémoire : pas de doublon", !Memory.remember("- daniil préfère le thé", in: memoryFile))
        check("mémoire : dans le prompt", Memory.promptBlock(from: memoryFile).contains("- Daniil préfère le thé")
              && Memory.promptBlock(from: FileManager.default.temporaryDirectory.appendingPathComponent("absent.md")).isEmpty)
        check("mémoire : hors du dépôt git", !Memory.fileURL.path.contains("/Project/"))
        try? FileManager.default.removeItem(at: memoryFile)
        // Texte sélectionné : trois actions, le texte suit la consigne ; raccourcis sans ⌃⌥C ni ⌃⌥V (déjà à Capri).
        check("sélection : Explique / Traduis / Corrige", SelectionAssist.actions.map(\.title) == ["Explique", "Traduis", "Corrige"]
              && SelectionAssist.prompt(instruction: "Explique", text: "abc") == "Explique :\n\nabc")
        // Briefing : dû à l'heure choisie, une fois par jour, pas l'après-midi ; mails en lecture seule.
        var briefing = CapriSettings()
        briefing.briefingEnabled = true
        briefing.briefingMinutes = 8 * 60 + 30
        let morning = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
        let early = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: Date()) ?? Date()
        let afternoon = Calendar.current.date(bySettingHour: 15, minute: 0, second: 0, of: Date()) ?? Date()
        check("briefing : dû à 9 h, pas à 8 h ni à 15 h", Briefing.isDue(settings: briefing, now: morning, lastDay: nil)
              && !Briefing.isDue(settings: briefing, now: early, lastDay: nil) && !Briefing.isDue(settings: briefing, now: afternoon, lastDay: nil))
        check("briefing : une seule fois par jour", !Briefing.isDue(settings: briefing, now: morning, lastDay: Briefing.dayKey(morning)))
        let briefingText = Briefing.prompt(events: [("10:00", "Point équipe")], sessions: ["Radar (Capri)"], includeMail: true)
        check("briefing : agenda, sessions et mails en lecture seule", briefingText.contains("10:00 : Point équipe")
              && briefingText.contains("Radar (Capri)") && briefingText.contains("LECTURE SEULE")
              && !Briefing.prompt(events: [], sessions: [], includeMail: false).contains("Gmail"))
        // Avatar : poses existantes, réactions seulement quand on la voit, nuit et réunions.
        check("avatar : fini → love, erreur → confused, question → curieuse", AvatarReaction.agentFinished.pose == .love
              && AvatarReaction.agentFailed.pose == .confused && AvatarReaction.needsAnswer.pose == .sitCurious
              && AvatarReaction.agentFinished.line(title: "Radar").contains("« Radar »"))
        check("avatar : pas de réaction en mode HUB, endormie, bulle ouverte ou en réunion",
              AvatarReaction.shouldShow(avatarVisible: true, sleeping: false, chatOpen: false, discreet: false)
              && !AvatarReaction.shouldShow(avatarVisible: false, sleeping: false, chatOpen: false, discreet: false)
              && !AvatarReaction.shouldShow(avatarVisible: true, sleeping: true, chatOpen: false, discreet: false)
              && !AvatarReaction.shouldShow(avatarVisible: true, sleeping: false, chatOpen: true, discreet: false)
              && !AvatarReaction.shouldShow(avatarVisible: true, sleeping: false, chatOpen: false, discreet: true))
        check("rythme : nuit 23 h → 7 h (à cheval sur minuit)", DayPhase.at(minutes: 23 * 60 + 30, nightStart: 1380, nightEnd: 420, inMeeting: false) == .night
              && DayPhase.at(minutes: 3 * 60, nightStart: 1380, nightEnd: 420, inMeeting: false) == .night
              && DayPhase.at(minutes: 12 * 60, nightStart: 1380, nightEnd: 420, inMeeting: false) == .day)
        check("rythme : réunion → discrète", DayPhase.at(minutes: 10 * 60, nightStart: 1380, nightEnd: 420, inMeeting: true) == .meeting)
        check("sélection : raccourcis distincts de ceux de Capri", !SelectionShortcut.allCases.contains { [kVK_ANSI_C, kVK_ANSI_V].contains($0.keyCode ?? -1) })
        print("\n\(passed) réussis, \(failed) échoués")
        exit(failed == 0 ? 0 : 1)
    }
}
