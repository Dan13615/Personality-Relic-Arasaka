import Foundation

// MARK: - Coût et durée des sessions
//
// À la fin de chaque tour, `claude` donne sa durée (duration_ms) et un coût (total_cost_usd).
// ATTENTION : avec un abonnement (Pro/Max), tu ne paies pas ce montant. C'est ce que le même
// travail coûterait avec l'API : un « équivalent API », utile pour comparer, pas une facture.
// C'est pourquoi l'interface écrit toujours « ≈ … $ éq. API ».
//
// Chaque tour est ajouté à ~/Library/Application Support/Capri/usage.jsonl (une ligne JSON par
// tour), ce qui permet les totaux par session et par jour, même après une relance de Capri.

struct UsageRecord: Codable, Equatable {
    var date: Date
    var sessionID: String
    var title: String
    var folder: String
    var seconds: Double
    /// Équivalent API, en dollars (nil si le CLI ne l'a pas donné).
    var cost: Double?
}

struct UsageTotals: Equatable {
    var turns = 0
    var seconds: Double = 0
    var cost: Double = 0

    mutating func add(_ record: UsageRecord) {
        turns += 1
        seconds += record.seconds
        cost += record.cost ?? 0
    }

    /// « 3 tours · 4 min · ≈ 1,20 $ éq. API »
    var label: String {
        guard turns > 0 else { return "" }
        let minutes = Int((seconds / 60).rounded())
        let time = seconds < 60 ? "\(Int(seconds)) s" : minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
        var parts = ["\(turns) tour\(turns > 1 ? "s" : "")", time]
        if cost > 0 { parts.append(String(format: "≈ %.2f $ éq. API", cost)) }
        return parts.joined(separator: " · ")
    }
}

@MainActor
final class UsageLog: ObservableObject {
    @Published private(set) var records: [UsageRecord] = []
    let fileURL: URL

    init(fileURL: URL = CapriSettings.supportDirectory.appendingPathComponent("usage.jsonl")) {
        self.fileURL = fileURL
        records = Self.load(fileURL)
    }

    func append(_ record: UsageRecord) {
        records.append(record)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var line = try? encoder.encode(record) else { return }
        line.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: fileURL)
        }
    }

    func totals(session: String?) -> UsageTotals {
        var totals = UsageTotals()
        guard let session else { return totals }
        for record in records where record.sessionID == session { totals.add(record) }
        return totals
    }

    func totals(day: Date, calendar: Calendar = .current) -> UsageTotals {
        var totals = UsageTotals()
        for record in records where calendar.isDate(record.date, inSameDayAs: day) { totals.add(record) }
        return totals
    }

    static func load(_ url: URL) -> [UsageRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(UsageRecord.self, from: Data($0)) }
    }

    /// Le coût d'UN tour. Dans un même programme `claude`, total_cost_usd est en général cumulé
    /// depuis son lancement : on soustrait le cumul précédent. S'il est plus petit (nouveau
    /// programme, ou CLI qui donne le coût du tour), on le prend tel quel.
    nonisolated static func turnCost(reported: Double?, previousCumulative: Double) -> Double? {
        guard let reported else { return nil }
        return reported >= previousCumulative ? reported - previousCumulative : reported
    }
}
