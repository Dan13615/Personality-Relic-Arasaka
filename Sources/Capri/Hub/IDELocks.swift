import Foundation

/// Les fichiers « verrou » que l'extension Claude Code écrit dans ~/.claude/ide/ quand VS Code tourne.
///
/// Chaque fichier s'appelle `<port>.lock` (le port WebSocket de l'extension) et contient du JSON :
/// le pid de VS Code, son nom, et les dossiers ouverts dans la fenêtre (`workspaceFolders`).
/// Il contient AUSSI un jeton secret (`authToken`). On ne le lit jamais : la structure ci-dessous
/// n'a tout simplement pas de champ pour lui. `JSONDecoder` ignore les clés qu'il ne connaît pas,
/// donc le jeton n'est jamais gardé en mémoire dans Capri, ni affiché, ni écrit dans un journal.
struct IDELock: Equatable {
    /// Le port, tiré du nom du fichier (« 49870.lock » → 49870).
    let port: Int
    let pid: Int32
    let ideName: String
    let workspaceFolders: [String]

    /// Ce qu'on lit dans le JSON : quatre champs, et surtout pas le jeton.
    private struct File: Decodable {
        let pid: Int32
        let ideName: String?
        let workspaceFolders: [String]?
    }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/ide", isDirectory: true)
    }

    /// Lit tous les verrous, en ignorant ceux dont le programme n'existe plus (VS Code fermé
    /// sans avoir fait le ménage, par exemple après un plantage).
    static func readAll(in directory: URL = directory) -> [IDELock] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "lock" }
            .compactMap { url -> IDELock? in
                guard let port = Int(url.deletingPathExtension().lastPathComponent),
                      let data = try? Data(contentsOf: url),
                      let file = try? JSONDecoder().decode(File.self, from: data),
                      isAlive(file.pid) else { return nil }
                return IDELock(port: port, pid: file.pid, ideName: file.ideName ?? "?",
                               workspaceFolders: file.workspaceFolders ?? [])
            }
            .sorted { $0.port < $1.port }
    }

    /// `kill(pid, 0)` n'envoie aucun signal : il demande juste au système si ce programme existe.
    /// (EPERM veut dire « il existe, mais il n'est pas à toi » : il est donc vivant.)
    static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }
}
