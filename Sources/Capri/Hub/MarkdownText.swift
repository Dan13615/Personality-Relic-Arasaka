import AppKit
import SwiftUI

/// Le Markdown des réponses de Claude, en blocs : titres, listes (et cases à cocher), citations,
/// blocs de code (avec leur langage et un bouton copier), tableaux (en police fixe) et paragraphes
/// (gras, italique, `code`, liens : le Markdown « en ligne » de Foundation).
struct MarkdownText: View {
    let text: String

    enum Block: Equatable {
        case heading(Int, String)
        case paragraph(String)
        case bullet(indent: Int, marker: String, text: String)
        case quote(String)
        case code(language: String, text: String)
        case table(String)
        case rule
    }

    /// Retire la balise d'humeur de Capri (« [humeur:joyeuse] ») si elle en met une.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[humeur:[^\]]*\]\s*"#, with: "", options: .regularExpression)
    }

    /// Découpe le texte en blocs, ligne par ligne.
    static func blocks(_ source: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]?
        var language = ""
        var table: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !table.isEmpty { blocks.append(.table(table.joined(separator: "\n"))); table = [] }
        }
        for line in clean(source).components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if trimmed.hasPrefix("```") { blocks.append(.code(language: language, text: code!.joined(separator: "\n"))); code = nil }
                else { code!.append(line) }
                continue
            }
            if trimmed.hasPrefix("```") { flush(); code = []; language = String(trimmed.dropFirst(3)); continue }
            if trimmed.isEmpty { flush(); continue }
            if trimmed.hasPrefix("|") {
                if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
                table.append(trimmed)
                continue
            }
            if !table.isEmpty { flush() }
            if trimmed == "---" || trimmed == "***" { flush(); blocks.append(.rule); continue }
            let hashes = trimmed.prefix { $0 == "#" }.count
            if hashes > 0, hashes <= 6, trimmed.dropFirst(hashes).hasPrefix(" ") {
                flush()
                blocks.append(.heading(hashes, trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespaces)))
                continue
            }
            let indent = line.prefix { $0 == " " }.count / 2
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                flush()
                var item = String(trimmed.dropFirst(2))
                var marker = "•"
                if item.hasPrefix("[ ] ") { marker = "☐"; item = String(item.dropFirst(4)) }
                else if item.lowercased().hasPrefix("[x] ") { marker = "☑"; item = String(item.dropFirst(4)) }
                blocks.append(.bullet(indent: indent, marker: marker, text: item))
                continue
            }
            let digits = trimmed.prefix { $0.isNumber }
            if !digits.isEmpty, trimmed.dropFirst(digits.count).hasPrefix(". ") {
                flush()
                blocks.append(.bullet(indent: indent, marker: digits + ".", text: String(trimmed.dropFirst(digits.count + 2))))
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                blocks.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
                continue
            }
            paragraph.append(line)
        }
        if let code { blocks.append(.code(language: language, text: code.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in view(block) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    /// Rendu PNG (self-test) : ImageRenderer ne dessine pas les ScrollView.
    nonisolated(unsafe) static var renderingForPNG = false

    /// Le code garde ses lignes telles quelles : on défile à l'horizontale plutôt que de couper.
    @ViewBuilder private func codeBody(_ text: String) -> some View {
        let code = Text(text).font(Theme.mono(11)).foregroundStyle(Theme.green.opacity(0.9)).fixedSize()
        if Self.renderingForPNG { code } else { ScrollView(.horizontal, showsIndicators: false) { code } }
    }

    @ViewBuilder private func view(_ block: Block) -> some View {
        switch block {
        case .heading(let level, let title):
            Text(MessageRow.markdown(title)).font(Theme.mono(level == 1 ? 15 : level == 2 ? 13.5 : 12.5, .bold))
                .foregroundStyle(level <= 2 ? Theme.magenta : Theme.text).padding(.top, 4)
        case .paragraph(let text):
            Text(MessageRow.markdown(text)).font(Theme.mono(12)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
        case .bullet(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(Theme.magenta)
                Text(MessageRow.markdown(text)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            }
            .font(Theme.mono(12))
            .padding(.leading, CGFloat(indent) * 14)
        case .quote(let text):
            HStack(spacing: 8) {
                Rectangle().fill(Theme.magenta.opacity(0.6)).frame(width: 2)
                Text(MessageRow.markdown(text)).font(Theme.mono(12)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
        case .code(let language, let text):
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    if !language.isEmpty { Text(language).font(Theme.mono(9.5, .bold)).foregroundStyle(Theme.dim) }
                    Spacer()
                    CopyButton(text: text, label: "⧉")
                }
                codeBody(text)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.45)))
        case .table(let text):
            Text(text).font(Theme.mono(10.5)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                .padding(6).background(RoundedRectangle(cornerRadius: 6).stroke(Theme.dim.opacity(0.3)))
        case .rule:
            Rectangle().fill(Theme.dim.opacity(0.4)).frame(height: 1)
        }
    }
}
