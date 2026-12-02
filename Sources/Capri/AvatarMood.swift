import Foundation

// MARK: - L'avatar réagit au HUB, et suit le rythme de la journée
//
// Rien de nouveau à dessiner : on réutilise les poses qui existent déjà (love, confused,
// sit_curious…) et la machine à états (`emote`, `sleepNow`, `setCalm`).

/// Ce qui se passe dans le HUB et qui mérite une réaction de l'avatar.
enum AvatarReaction: Equatable {
    case agentFinished     // un agent (ou une session suivie par les hooks) a fini
    case agentFailed       // il s'est arrêté sur une erreur
    case needsAnswer       // il attend une réponse ou une permission

    var pose: Pose {
        switch self {
        case .agentFinished: return .love
        case .agentFailed: return .confused
        case .needsAnswer: return .sitCurious
        }
    }

    /// Ses petites répliques ({titre} = le titre de la session).
    var lines: [String] {
        switch self {
        case .agentFinished:
            return ["« {titre} » est fini ! On fête ça ?", "Mission accomplie : « {titre} ». Je suis fière de nous.",
                    "Et voilà, « {titre} » a terminé. Applaudissements, s'il vous plaît."]
        case .agentFailed:
            return ["Aïe… « {titre} » s'est arrêté sur une erreur.", "Oh non, « {titre} » a trébuché. Tu jettes un œil ?"]
        case .needsAnswer:
            return ["« {titre} » attend ta réponse.", "Psst, « {titre} » a une question pour toi."]
        }
    }

    func line(title: String) -> String {
        (lines.randomElement() ?? "").replacingOccurrences(of: "{titre}", with: title)
    }

    /// Elle ne réagit que si on la voit : pas en mode HUB (avatar caché), pas pendant qu'elle dort,
    /// pas quand la bulle est ouverte (elle parle déjà), pas pendant une réunion (discrète).
    static func shouldShow(avatarVisible: Bool, sleeping: Bool, chatOpen: Bool, discreet: Bool) -> Bool {
        avatarVisible && !sleeping && !chatOpen && !discreet
    }
}

/// Le moment de la journée, pour l'avatar.
enum DayPhase: Equatable {
    case day
    case night      // elle dort
    case meeting    // une réunion est en cours : elle reste tranquille et ne commente rien

    /// `nightStart` / `nightEnd` en minutes depuis minuit (23 h = 1380, 7 h = 420) ; la nuit peut
    /// passer minuit. La réunion passe avant la nuit (rare, mais on reste discrète).
    static func at(minutes: Int, nightStart: Int, nightEnd: Int, inMeeting: Bool) -> DayPhase {
        if inMeeting { return .meeting }
        let isNight = nightStart > nightEnd
            ? (minutes >= nightStart || minutes < nightEnd)     // ex. 23 h → 7 h
            : (minutes >= nightStart && minutes < nightEnd)     // ex. 1 h → 6 h
        return isNight ? .night : .day
    }
}
