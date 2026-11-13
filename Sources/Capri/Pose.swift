import Foundation

/// Les 13 poses de la planche. La valeur brute est le nom du fichier PNG.
enum Pose: String, CaseIterable {
    case float
    case lounge
    case sleepy
    case sitSwing = "sit_swing"
    case sitCurious = "sit_curious"
    case confused
    case love
    case struggle
    case pull
    case peek
    case juggle
    case hacking
    case handstand
}

/// L'apparence de Capri : la nouvelle (pixel art, par défaut), l'originale, ou le modèle 3D.
enum Skin: String, CaseIterable {
    case new = "nouveau"
    case original
    case threeD = "3d"

    var menuTitle: String {
        switch self {
        case .new: return "Nouveau"
        case .original: return "Original"
        case .threeD: return "3D"
        }
    }
    /// Le dossier des PNG dans les ressources. Le skin 3D garde les PNG pixel art pour l'icône
    /// de la barre des menus (et comme roue de secours si le modèle 3D ne se charge pas).
    var folder: String { self == .original ? "SpritesOriginal" : "Sprites" }

    static var saved: Skin {
        get { Skin(rawValue: UserDefaults.standard.string(forKey: "skin") ?? "") ?? .new }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "skin") }
    }
}

/// Les quatre tailles proposées dans le menu. La valeur est la hauteur du sprite, en points.
enum PetSize: String, CaseIterable {
    case small, medium, large, xlarge

    var height: CGFloat {
        switch self {
        case .small: return 110
        case .medium: return 150
        case .large: return 210
        case .xlarge: return 300
        }
    }

    var menuTitle: String {
        switch self {
        case .small: return "Petite"
        case .medium: return "Moyenne"
        case .large: return "Grande"
        case .xlarge: return "Très grande"
        }
    }

    /// La taille choisie est gardée entre deux lancements (UserDefaults = petit stockage clé/valeur de macOS).
    static var saved: PetSize {
        get { PetSize(rawValue: UserDefaults.standard.string(forKey: "petSize") ?? "") ?? .medium }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "petSize") }
    }
}
