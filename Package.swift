// swift-tools-version:5.10
// Le « manifeste » du projet : SwiftPM lit ce fichier pour savoir quoi compiler.
// Outils 5.10 = mode de langage Swift 5 : moins de contraintes de concurrence, plus simple pour apprendre.
import PackageDescription

let package = Package(
    name: "Capri",
    platforms: [.macOS("26.0")],   // macOS 26 : reconnaissance vocale locale (SpeechAnalyzer)
    targets: [
        .executableTarget(
            name: "Capri",
            path: "Sources/Capri",
            // On copie le dossier des sprites tel quel dans le bundle de ressources.
            // Trois « skins » : la nouvelle (Sprites, pixel art), l'originale (SpritesOriginal) et la 3D (Model3D).
            resources: [.copy("Resources/Sprites"), .copy("Resources/SpritesOriginal"), .copy("Resources/Model3D")]
        )
    ]
)
