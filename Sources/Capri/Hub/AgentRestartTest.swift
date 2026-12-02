import Foundation

/// `Capri --agents-restart-test <dépôt jetable>` : la reprise des sessions après une relance, avec
/// de vrais `claude`, SANS toucher à Capri.app qui tourne (agents.json à part, dans ce dossier).
/// 1. un agent finit son travail → « relance » → il revient avec son historique et se souvient ;
/// 2. un agent est coupé en plein travail → il revient « interrompue » → « Reprendre » marche.
@MainActor
enum AgentRestartTest {
    static func run(folder: String) -> Never {
        var passed = 0, failed = 0
        func check(_ name: String, _ condition: Bool) {
            if condition { passed += 1; print("✓ \(name)") } else { failed += 1; print("✗ \(name)") }
        }
        /// Fait tourner la boucle principale jusqu'à ce que la condition soit vraie (ou le délai passé).
        func wait(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
            return condition()
        }
        let store = URL(fileURLWithPath: folder).appendingPathComponent(".capri-agents.json")
        func manager() -> AgentManager {
            let m = AgentManager { CapriSettings() }
            m.storeURL = store
            return m
        }
        var options = AgentOptions()
        options.model = "haiku"
        options.mode = "acceptEdits"
        let done: (AgentRunner) -> Bool = { $0.light == .finished || $0.light == .idle || $0.light == .error }

        print("── 1. Un agent fini revient avec son historique")
        let first = manager()
        guard let a = first.launch(folder: folder, repo: Git.info(for: folder), options: options,
                                   prompt: "Crée le fichier notes.txt contenant abc. Réponds en une phrase.") else { exit(1) }
        check("agent lancé et fini", wait(120, until: { done(a) && a.sessionID != nil }))
        first.persistNow()
        a.terminate()
        let second = manager()
        let restored = second.restore()
        let b = second.agents.first
        check("relance : la session revient (même identifiant)", b?.sessionID == a.sessionID && restored.tabs.isEmpty)
        check("relance : historique relu dans le transcript", (b?.entries.contains { $0.kind == .prompt } ?? false)
              && (b?.entries.contains { $0.tool == "Write" || $0.tool == "Edit" } ?? false))
        if let b {
            let before = b.entries.count
            second.send("Quel fichier as-tu créé ? Réponds juste son nom.", to: b)
            check("suite : relancée avec --resume et finie", wait(120, until: { b.entries.count > before && b.entries.last?.kind == .result }))
            let answer = b.entries.last { $0.kind == .text }?.text ?? ""
            print("   réponse : \(answer.prefix(120))")
            check("suite : elle se souvient (notes.txt)", answer.contains("notes.txt"))
            b.terminate()
        }

        print("── 2. Un agent coupé en plein travail revient « interrompue »")
        let third = manager()
        guard let c = third.launch(folder: folder, repo: Git.info(for: folder), options: options,
                                   prompt: "Écris un poème de 80 vers sur les branches git, sans outil.") else { exit(1) }
        check("agent au travail", wait(60, until: { c.sessionID != nil && c.entries.contains { $0.kind == .text && $0.text.count > 40 } }))
        third.persistNow()          // l'état enregistré est « working », comme si Capri se fermait là
        c.terminate()
        let fourth = manager()
        fourth.restore()
        let d = fourth.agents.first { $0.sessionID == c.sessionID }
        check("relance : « interrompue »", d?.light == .interrupted)
        if let d {
            fourth.send("Continue là où tu t'es arrêtée.", to: d)
            check("« Reprendre » : elle repart et finit", wait(180, until: { d.entries.last?.kind == .result }))
            d.terminate()
        }
        try? FileManager.default.removeItem(at: store)
        print("\n\(passed) réussis, \(failed) échoués")
        exit(failed == 0 ? 0 : 1)
    }
}
