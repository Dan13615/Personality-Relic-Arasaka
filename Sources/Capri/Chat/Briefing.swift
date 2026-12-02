import Foundation
import EventKit

// MARK: - Le briefing du matin
//
// Une fois par jour, à l'heure choisie dans Réglages → Services (ou quand tu cliques
// « Lancer maintenant »), Capri ouvre sa bulle et te fait le point :
// - ton agenda du jour (lu par Capri sur ton Mac) ;
// - tes sessions et agents en cours (le HUB) ;
// - tes mails importants, si tu l'as coché : Claude les lit via tes connecteurs, en LECTURE
//   SEULE (la consigne l'interdit d'envoyer, archiver ou modifier quoi que ce soit, et le portier
//   des connecteurs demande de toute façon avant toute action qui écrit).
//
// Automatique : seulement si tu es devant ton Mac (pas en veille) et une seule fois par jour.

enum Briefing {
    private static let lastKey = "briefingLastDay"

    /// Faut-il le lancer maintenant ? (activé, l'heure est passée, pas encore fait aujourd'hui)
    static func isDue(settings: CapriSettings, now: Date = Date(), lastDay: String?, calendar: Calendar = .current) -> Bool {
        guard settings.briefingEnabled else { return false }
        let minutes = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        // Pas après 14 h : un « briefing du matin » l'après-midi n'a plus de sens.
        return minutes >= settings.briefingMinutes && minutes < max(settings.briefingMinutes, 14 * 60) && lastDay != dayKey(now)
    }

    static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static var lastDay: String? { UserDefaults.standard.string(forKey: lastKey) }
    static func markDone(_ now: Date = Date()) { UserDefaults.standard.set(dayKey(now), forKey: lastKey) }

    /// « 8 h 30 »
    static func label(minutes: Int) -> String { "\(minutes / 60) h \(String(format: "%02d", minutes % 60))" }

    /// La consigne envoyée à Capri.
    static func prompt(events: [(time: String, title: String)], sessions: [String], includeMail: Bool) -> String {
        var lines = ["Fais-moi mon briefing du matin, court et vivant (6 à 10 lignes), en commençant par le plus important."]
        lines.append("")
        lines.append("Mon agenda aujourd'hui :")
        lines += events.isEmpty ? ["- rien de prévu"] : events.map { "- \($0.time) : \($0.title)" }
        lines.append("")
        lines.append("Mes sessions de code en cours :")
        lines += sessions.isEmpty ? ["- aucune"] : sessions.map { "- " + $0 }
        if includeMail {
            lines.append("")
            lines.append("Regarde aussi mes mails importants non lus des dernières 24 h avec mon connecteur Gmail, en LECTURE SEULE : "
                         + "n'envoie, ne réponds, n'archive, ne marque et ne modifie rien. Cite seulement l'expéditeur et le sujet des 3 à 5 plus importants.")
        }
        return lines.joined(separator: "\n")
    }

    /// Les événements du jour (si l'accès à l'agenda est accordé).
    @MainActor
    static func todayEvents(_ calendar: CalendarService, now: Date = Date()) -> [(time: String, title: String)] {
        guard calendar.hasAccess else { return [] }
        let start = Calendar.current.startOfDay(for: now)
        let end = start.addingTimeInterval(24 * 3600)
        return calendar.events(from: start, to: end).map { event in
            (event.isAllDay ? "toute la journée" : CalendarService.french(event.startDate, withDay: false), event.title ?? "(sans titre)")
        }
    }
}
