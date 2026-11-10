import AVFoundation

/// La voix de Capri (synthèse vocale de macOS : rien à installer, marche hors ligne).
///
/// Elle lit la réponse PHRASE PAR PHRASE pendant qu'elle arrive, et ne lit jamais :
/// la balise d'humeur (déjà retirée avant), les lignes d'action, les emoji, les symboles markdown,
/// les adresses web ni les blocs de code.
@MainActor
final class SpeechOut: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var buffer = ""
    /// Choix de voix (identifiant), vide = automatique.
    var voiceID: () -> String = { "" }
    /// Elle parle en ce moment (pour ne pas écouter le micro pendant ce temps).
    private(set) var isSpeaking = false
    var onSpeakingChanged: (Bool) -> Void = { _ in }

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - Les voix installées

    /// Les voix françaises installées sur le Mac, de la meilleure à la moins bonne.
    static func frenchVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("fr") }
            .sorted { score($0) > score($1) }
    }

    /// Note d'une voix pour Capri : qualité d'abord (Premium, puis Améliorée), puis français de France,
    /// puis une voix féminine, et on évite les voix « gadget » (Grand-mère, Rocko…).
    private static func score(_ voice: AVSpeechSynthesisVoice) -> Int {
        var score = 0
        switch voice.quality {
        case .premium: score += 300
        case .enhanced: score += 200
        default: break
        }
        if voice.language == "fr-FR" { score += 20 }
        if voice.gender == .female { score += 15 }
        let gimmicks = ["Grandma", "Grandpa", "Rocko", "Eddy", "Reed", "Jacques"]
        if gimmicks.contains(voice.name) { score -= 50 }
        if ["Flo", "Sandy", "Shelley", "Amélie", "Audrey", "Marie", "Aurélie"].contains(voice.name) { score += 10 }
        return score
    }

    static func qualityLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: return "Premium"
        case .enhanced: return "Améliorée"
        default: return "Standard"
        }
    }

    private var voice: AVSpeechSynthesisVoice? {
        let id = voiceID()
        if !id.isEmpty, let chosen = AVSpeechSynthesisVoice(identifier: id) { return chosen }
        return Self.frenchVoices().first
    }

    // MARK: - Parler

    /// Reçoit un morceau de la réponse ; dit chaque phrase dès qu'elle est complète.
    func feed(_ text: String) {
        buffer += text
        while let end = sentenceEnd(in: buffer) {
            let sentence = String(buffer[..<end])
            buffer = String(buffer[end...])
            speak(sentence)
        }
    }

    /// Fin de la réponse : on dit ce qui reste.
    func finish() {
        speak(buffer)
        buffer = ""
    }

    /// Stop immédiat (bouton ■, nouveau message, voix coupée, Daniil qui parle).
    func stop() {
        buffer = ""
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// La fin de la première phrase complète (après . ! ? … ou un retour à la ligne),
    /// en ignorant ce qui est dans un bloc de code pas encore fermé.
    private func sentenceEnd(in text: String) -> String.Index? {
        var insideCode = false
        var index = text.startIndex
        while index < text.endIndex {
            if text[index...].hasPrefix("```") {
                insideCode.toggle()
                index = text.index(index, offsetBy: 3)
                continue
            }
            let char = text[index]
            if !insideCode && (".!?…\n".contains(char)) {
                // Le caractère suivant doit exister (on ne coupe pas « 3.14 » ni « … » en cours d'arrivée).
                let next = text.index(after: index)
                guard next < text.endIndex else { return nil }
                if text[next].isWhitespace || char == "\n" { return next }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private func speak(_ raw: String) {
        let text = Self.speakable(raw)
        guard !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        // Un peu plus aiguë et vive que la normale : c'est Capri, pas un GPS.
        utterance.pitchMultiplier = 1.15
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.06
        synthesizer.speak(utterance)
    }

    /// Ce qui mérite d'être lu à voix haute.
    nonisolated static func speakable(_ text: String) -> String {
        var s = text
        // Blocs de code (complets) et code en ligne.
        s = s.replacingOccurrences(of: "```[\\s\\S]*?```", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "```[\\s\\S]*$", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "`[^`]*`", with: " ", options: .regularExpression)
        // Liens markdown : on garde le texte, pas l'adresse. Puis les adresses seules.
        s = s.replacingOccurrences(of: "\\[([^\\]]*)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: "https?://\\S+", with: " ", options: .regularExpression)
        // Balise d'humeur (au cas où), symboles markdown.
        s = s.replacingOccurrences(of: "\\[humeur[^\\]]*\\]", with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "[*_#>|~]", with: "", options: .regularExpression)
        // Emoji et pictogrammes.
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { scalar in
            !(scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && scalar.value > 0x2000)
              || scalar.value == 0xFE0F || scalar.value == 0x200D)
        }))
        return s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.setSpeaking(true) }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.setSpeaking(self.synthesizer.isSpeaking) }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.setSpeaking(false) }
    }

    private func setSpeaking(_ speaking: Bool) {
        guard speaking != isSpeaking else { return }
        isSpeaking = speaking
        onSpeakingChanged(speaking)
    }
}
