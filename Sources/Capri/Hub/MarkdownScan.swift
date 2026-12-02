import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// `Capri --markdown-scan <transcript.jsonl>…` : passe le rendu Markdown sur les messages de Claude
/// de vrais transcripts (lecture seule, rien n'est envoyé) et compte les blocs, et ce qui resterait
/// affiché brut. N'affiche que des comptes, jamais le contenu.
@MainActor
enum MarkdownScan {
    /// `--markdown-render <transcript> <mot cherché> <image.png>` : dessine le premier message de
    /// Claude qui contient ce mot, tel que le panneau l'affiche (vérification locale).
    static func render(file: String, needle: String, to path: String) -> Never {
        for line in AgentManager.readTranscript(URL(fileURLWithPath: file)) where line["type"] as? String == "assistant" {
            for block in (line["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] {
                guard let text = block["text"] as? String, text.contains(needle) else { continue }
                MarkdownText.renderingForPNG = true
                let renderer = ImageRenderer(content: MarkdownText(text: text).padding(14).frame(width: 600).background(Theme.background))
                renderer.scale = 2
                if let image = renderer.cgImage,
                   let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(destination, image, nil)
                    CGImageDestinationFinalize(destination)
                    print("→ \(path)")
                    exit(0)
                }
            }
        }
        print("introuvable")
        exit(1)
    }

    static func run(files: [String]) -> Never {
        var blocks: [String: Int] = [:]
        var raw: [String: Int] = [:]
        var messages = 0
        let patterns: [(String, String)] = [
            ("fence ~~~", #"(?m)^\s*~~~"#), ("titre souligné (=== / ---)", #"(?m)^\S.*\n(=+|-{3,})\s*$"#),
            ("<br> / HTML", #"<br\s*/?>|</?(div|span|details|summary|sup|sub)\b"#), ("image ![…](…)", #"!\[[^\]]*\]\("#),
            ("note de bas de page [^…]", #"\[\^[^\]]+\]"#), ("barré ~~…~~", #"~~[^~\n]+~~"#),
        ]
        for file in files {
            for line in AgentManager.readTranscript(URL(fileURLWithPath: file)) where line["type"] as? String == "assistant" {
                for block in (line["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "text" {
                    let text = block["text"] as? String ?? ""
                    messages += 1
                    for parsed in MarkdownText.blocks(text) {
                        let name: String
                        switch parsed {
                        case .heading: name = "titre"
                        case .paragraph(let p):
                            name = "paragraphe"
                            for (label, pattern) in patterns where p.range(of: pattern, options: .regularExpression) != nil { raw[label, default: 0] += 1 }
                        case .bullet(let indent, let marker, _): name = marker.hasSuffix(".") ? "liste numérotée" : (indent > 0 ? "liste imbriquée" : "liste")
                        case .quote: name = "citation"
                        case .code: name = "bloc de code"
                        case .table(let t): name = MarkdownText.table(t).header.isEmpty ? "tableau vide ?" : "tableau"
                        case .rule: name = "séparateur"
                        }
                        blocks[name, default: 0] += 1
                    }
                }
            }
        }
        print("\(messages) messages de Claude dans \(files.count) transcripts")
        for (name, count) in blocks.sorted(by: { $0.value > $1.value }) { print("  \(name) : \(count)") }
        print("Restés bruts (dans des paragraphes) :")
        if raw.isEmpty { print("  aucun") }
        for (name, count) in raw.sorted(by: { $0.value > $1.value }) { print("  \(name) : \(count)") }
        exit(0)
    }
}
