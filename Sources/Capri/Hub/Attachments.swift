import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Joindre des fichiers à un prompt (mode HUB)
//
// Deux façons de joindre : glisser-déposer des fichiers sur la zone de prompt, ou le trombone 📎
// qui ouvre le sélecteur de fichiers du Finder. Typiquement : un fichier de logs.
//
// Ce qu'on envoie à Claude : le prompt, puis pour chaque fichier son chemin et son contenu.
// - fichier texte jusqu'à 150 Ko : en entier ;
// - fichier texte plus gros (un log qui tourne depuis des jours) : seulement la FIN (150 Ko),
//   c'est là que sont les erreurs récentes, et le chemin pour qu'il puisse lire le reste ;
// - fichier binaire (image, PDF…) : juste le chemin ; Claude le lit avec son outil Read.
// Dans le journal de la discussion, on n'affiche que ton prompt et « 📎 nom du fichier ».

enum PromptAttachments {
    static let maxPerFile = 150_000
    static let maxTotal = 400_000

    /// Le sélecteur de fichiers du Finder (plusieurs fichiers possibles).
    @MainActor
    static func pick() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "Fichiers à donner en contexte (logs, captures, code…)"
        panel.prompt = "Joindre"
        NSApp.activate()
        return panel.runModal() == .OK ? panel.urls : []
    }

    /// Ce qu'on montre dans le journal : le prompt et la liste des fichiers.
    static func display(_ prompt: String, _ files: [URL]) -> String {
        guard !files.isEmpty else { return prompt }
        return prompt + "\n" + files.map { "📎 " + $0.lastPathComponent }.joined(separator: "\n")
    }

    /// Ce qu'on envoie à Claude : le prompt suivi du contenu des fichiers.
    static func compose(_ prompt: String, _ files: [URL]) -> String {
        guard !files.isEmpty else { return prompt }
        var parts = [prompt, "", "Fichiers joints par Daniil (en contexte) :"]
        var budget = maxTotal
        for url in files {
            let path = url.path
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
            guard budget > 0, let (text, truncated) = readText(url, size: size, limit: min(maxPerFile, budget)) else {
                parts.append("\n### \(path)\n(\(sizeLabel(size)) — non inclus ici : lis-le avec l'outil Read si besoin)")
                continue
            }
            budget -= text.utf8.count
            let note = truncated ? " — fichier de \(sizeLabel(size)), seule la FIN est incluse" : ""
            let fence = text.contains("```") ? "~~~~" : "```"
            parts.append("\n### \(path)\(note)\n\(fence)\n\(text)\n\(fence)")
        }
        return parts.joined(separator: "\n")
    }

    /// Le texte d'un fichier (sa fin s'il est trop gros), ou nil s'il n'est pas du texte.
    static func readText(_ url: URL, size: Int, limit: Int) -> (String, Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Un octet nul dans les 8 premiers Ko : fichier binaire.
        let head = (try? handle.read(upToCount: 8192)) ?? Data()
        if head.contains(0) { return nil }
        let truncated = size > limit
        try? handle.seek(toOffset: UInt64(truncated ? size - limit : 0))
        var data = (try? handle.readToEnd()) ?? Data()
        // On coupe proprement au début d'une ligne (et d'un caractère UTF-8).
        if truncated, let newline = data.firstIndex(of: 0x0A) { data = Data(data[(newline + 1)...]) }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        return (text, truncated)
    }

    static func sizeLabel(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// Les fichiers déposés (glisser-déposer depuis le Finder) : chaque élément porte une URL de fichier.
    static func load(_ providers: [NSItemProvider], into add: @escaping ([URL]) -> Void) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        for provider in fileProviders {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL else { return }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
                DispatchQueue.main.async { add([url]) }
            }
        }
        return true
    }
}

/// Les fichiers joints, en petites étiquettes (nom, taille, ✕ pour retirer), et le trombone.
struct AttachmentBar: View {
    @Binding var files: [URL]
    var compact = false

    var body: some View {
        HStack(spacing: 6) {
            IconButton("paperclip", help: "Joindre des fichiers (ou glisse-les ici)", tint: Theme.dim, size: compact ? 15 : 16) {
                add(PromptAttachments.pick())
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(files, id: \.self) { url in
                        HStack(spacing: 4) {
                            Text("📎 " + url.lastPathComponent).lineLimit(1).foregroundStyle(Theme.text)
                            Text(PromptAttachments.sizeLabel((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0))
                                .foregroundStyle(Theme.dim)
                            Button { files.removeAll { $0 == url } } label: { Text("✕").foregroundStyle(Theme.dim) }
                                .buttonStyle(.plain).help("Retirer")
                        }
                        .font(Theme.mono(10))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().stroke(Theme.magenta.opacity(0.5)))
                        .help(url.path)
                    }
                }
            }
        }
    }

    private func add(_ urls: [URL]) {
        for url in urls where !files.contains(url) { files.append(url) }
    }
}

extension View {
    /// Accepte les fichiers glissés depuis le Finder (avec un liseré quand on survole).
    func acceptsFileDrop(_ files: Binding<[URL]>) -> some View {
        modifier(FileDropModifier(files: files))
    }
}

private struct FileDropModifier: ViewModifier {
    @Binding var files: [URL]
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.green, lineWidth: 2).opacity(targeted ? 1 : 0))
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                PromptAttachments.load(providers) { urls in
                    for url in urls where !files.contains(url) { files.append(url) }
                }
            }
    }
}

/// Ce que ⌘V peut joindre : des fichiers copiés dans le Finder, ou une image (capture d'écran).
enum PastedFiles {
    /// Où vont les captures collées : hors de tes dépôts, dans le dossier de Capri.
    static var directory: URL {
        let dir = CapriSettings.supportDirectory.appendingPathComponent("captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// nil si le presse-papiers ne contient ni fichier ni image (alors : collage de texte normal).
    static func from(_ board: NSPasteboard, into folder: URL? = nil) -> [URL]? {
        // 1. Des fichiers copiés dans le Finder (⌘C sur un fichier).
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls
        }
        // 2. Une image (sans texte à côté : du texte stylé avec une image dedans se colle en texte).
        guard board.string(forType: .string) == nil,
              let image = NSImage(pasteboard: board),
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = (folder ?? directory).appendingPathComponent("capture-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(4)).png")
        do { try png.write(to: url) } catch { return nil }
        return [url]
    }
}
