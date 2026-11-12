import AVFoundation
import Speech

/// Lui parler directement : reconnaissance vocale en français, ENTIÈREMENT sur le Mac.
///
/// On utilise SpeechAnalyzer + SpeechTranscriber (macOS 26) : le modèle de reconnaissance tourne
/// en local, aucun son ne quitte le Mac. Il faut seulement que le modèle français soit téléchargé
/// une fois (bouton dans la bulle, c'est Daniil qui décide).
///
/// Le texte reconnu remplit le champ de la bulle au fil de l'eau ; après un court silence
/// (ou un deuxième clic), le message part tout seul.
@MainActor
final class SpeechIn {
    enum Problem {
        case modelMissing          // le modèle français n'est pas encore téléchargé
        case micDenied             // micro refusé dans Réglages Système
        case unclear               // du son arrive, mais aucun mot reconnu
        case failed(String)
    }

    private(set) var isListening = false
    var onListeningChanged: (Bool) -> Void = { _ in }
    var onTranscript: (String) -> Void = { _ in }    // texte en cours (remplit le champ)
    var onFinished: (String) -> Void = { _ in }      // texte final (envoyé)
    var onProblem: (Problem) -> Void = { _ in }

    /// Après ce silence (sans nouveau mot), on envoie.
    var silence: TimeInterval = 1.6

    static let locale = Locale(identifier: "fr-FR")

    /// Ce qui arrive vraiment du micro (pour diagnostiquer « rien ne se passe »).
    final class Stats: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var buffers = 0
        private(set) var frames = 0
        private(set) var peak: Float = 0
        func add(frames count: Int, peak level: Float) {
            lock.lock(); buffers += 1; frames += count; peak = max(peak, level); lock.unlock()
        }
        func reset() { lock.lock(); buffers = 0; frames = 0; peak = 0; lock.unlock() }
    }
    let stats = Stats()
    private(set) var micDescription = ""
    /// Test : enregistre ce qui est envoyé à l'analyseur dans ce fichier (WAV).
    var recordURL: URL?
    private(set) var lastError: String?

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var inputBuilder: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var finalText = ""       // phrases déjà terminées
    private var volatileText = ""    // phrase en cours (peut encore changer)
    private var silenceWork: DispatchWorkItem?

    private func makeTranscriber() -> SpeechTranscriber {
        SpeechTranscriber(locale: Self.locale, transcriptionOptions: [],
                          reportingOptions: [.volatileResults], attributeOptions: [])
    }

    // MARK: - Le modèle français

    /// Le modèle de reconnaissance française est-il installé sur le Mac ?
    static func isModelInstalled() async -> Bool {
        let installed = await SpeechTranscriber.installedLocales
        return installed.contains { $0.identifier(.bcp47).hasPrefix("fr") }
    }

    /// Télécharge le modèle français (seulement quand Daniil clique sur le bouton).
    static func installModel() async throws {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    // MARK: - Écouter

    func toggle() {
        if isListening { stop(send: true) } else { Task { await start() } }
    }

    func start() async {
        guard !isListening else { return }
        lastError = nil
        stats.reset()
        guard await Self.isModelInstalled() else {
            log.notice("Micro : modèle français absent")
            onProblem(.modelMissing); return
        }
        // Micro : macOS demande l'autorisation la première fois.
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            log.notice("Micro : accès refusé (statut \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue))")
            onProblem(.micDenied); return
        }

        do {
            let transcriber = makeTranscriber()
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.analyzer = analyzer
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw NSError(domain: "Capri", code: 1, userInfo: [NSLocalizedDescriptionKey: "format audio introuvable"])
            }
            let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
            inputBuilder = builder
            try await analyzer.start(inputSequence: stream)

            finalText = ""
            volatileText = ""
            resultsTask = Task { @MainActor [weak self] in
                do {
                    for try await result in transcriber.results {
                        guard let self else { return }
                        let text = String(result.text.characters)
                        if result.isFinal {
                            self.finalText += (self.finalText.isEmpty ? "" : " ") + text
                            self.volatileText = ""
                        } else {
                            self.volatileText = text
                        }
                        self.onTranscript(self.currentText)
                        self.scheduleSilenceTimeout()
                    }
                } catch {
                    log.error("Micro : résultats en erreur \(error.localizedDescription, privacy: .public)")
                    self?.onProblem(.failed(error.localizedDescription))
                }
            }

            // Le micro → conversion au format du modèle → l'analyseur.
            let input = engine.inputNode
            let micFormat = input.outputFormat(forBus: 0)
            micDescription = "\(Int(micFormat.sampleRate)) Hz, \(micFormat.channelCount) canal(aux) → \(Int(format.sampleRate)) Hz"
            log.notice("Micro : format \(self.micDescription, privacy: .public)")
            guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
                throw NSError(domain: "Capri", code: 2, userInfo: [NSLocalizedDescriptionKey: "aucun micro disponible (format vide)"])
            }
            guard let converter = AVAudioConverter(from: micFormat, to: format) else {
                throw NSError(domain: "Capri", code: 3, userInfo: [NSLocalizedDescriptionKey: "conversion audio impossible (\(micDescription))"])
            }
            let stats = self.stats
            let gain = Gain()
            let recording = recordURL.flatMap { try? AVAudioFile(forWriting: $0, settings: format.settings,
                                                                 commonFormat: format.commonFormat, interleaved: format.isInterleaved) }
            nonisolated(unsafe) let recorder = recording
            input.removeTap(onBus: 0)
            // ⚠️ Ce bloc tourne sur le fil audio, pas sur le fil principal : il ne touche qu'à des valeurs sûres.
            input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { @Sendable buffer, _ in
                // Niveau du son (pour savoir si le micro entend quelque chose), puis gain automatique :
                // une voix faible ou un micro un peu loin est remontée (jusqu'à ×8), sans saturer.
                var level: Float = 0
                if let channels = buffer.floatChannelData {
                    let count = Int(buffer.frameLength)
                    for i in 0..<count { level = max(level, abs(channels[0][i])) }
                    let factor = gain.next(peak: level)
                    if factor > 1.01 {
                        for c in 0..<Int(buffer.format.channelCount) {
                            for i in 0..<count { channels[c][i] = max(-1, min(1, channels[c][i] * factor)) }
                        }
                    }
                }
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / micFormat.sampleRate) + 32
                guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
                var fed = false
                var error: NSError?
                converter.convert(to: converted, error: &error) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buffer
                }
                stats.add(frames: Int(converted.frameLength), peak: level)
                // Un tampon vide ferait râler l'analyseur : on ne l'envoie pas.
                guard error == nil, converted.frameLength > 0 else { return }
                try? recorder?.write(from: converted)
                builder.yield(AnalyzerInput(buffer: converted))
            }
            engine.prepare()
            try engine.start()
            log.notice("Micro : écoute démarrée")
            setListening(true)
            // Au bout de 4 s sans aucun son, on le dit au lieu de rester muet.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, self.isListening, self.currentText.isEmpty else { return }
                if self.stats.buffers == 0 {
                    self.lastError = "le micro n'envoie aucun son"
                    self.onProblem(.failed("le micro n'envoie aucun son (vérifie l'entrée dans Réglages Système → Son)."))
                    self.stop(send: false)
                } else if self.stats.peak < 0.01 {
                    self.lastError = "son très faible"
                    log.notice("Micro : son très faible (pic \(self.stats.peak))")
                }
            }
            // Du son mais toujours aucun mot au bout de 7 s : on le dit (sans arrêter d'écouter).
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
                guard let self, self.isListening, self.currentText.isEmpty, self.stats.buffers > 0 else { return }
                log.notice("Micro : du son mais aucun mot (pic \(self.stats.peak))")
                self.onProblem(.unclear)
            }
            // Jamais d'écoute sans fin : arrêt au bout de 30 s.
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, self.isListening else { return }
                self.stop(send: true)
            }
        } catch {
            lastError = error.localizedDescription
            log.error("Micro : échec \(error.localizedDescription, privacy: .public)")
            cleanUp()
            onProblem(.failed(error.localizedDescription))
        }
    }

    /// Arrête d'écouter ; `send` = envoyer ce qui a été dit.
    func stop(send: Bool) {
        guard isListening else { return }
        silenceWork?.cancel()
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanUp()
        if send && !text.isEmpty { onFinished(text) }
    }

    private var currentText: String {
        [finalText, volatileText].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func scheduleSilenceTimeout() {
        silenceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.stop(send: true) }
        silenceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + silence, execute: work)
    }

    private func cleanUp() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        inputBuilder?.finish()
        inputBuilder = nil
        let analyzer = self.analyzer
        self.analyzer = nil
        Task { try? await analyzer?.finalizeAndFinishThroughEndOfInput() }
        resultsTask?.cancel()
        resultsTask = nil
        setListening(false)
    }

    private func setListening(_ listening: Bool) {
        guard listening != isListening else { return }
        isListening = listening
        onListeningChanged(listening)
    }

    // MARK: - Test sur un fichier (sans micro)

    /// Transcrit un fichier audio (pour les tests : `say -v Flo -o test.aiff "…"`).
    static func transcribe(file url: URL) async throws -> String {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [], attributeOptions: [])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collect = Task { () -> String in
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
            return text
        }
        let file = try AVAudioFile(forReading: url)
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await collect.value
    }
}

/// Gain automatique tout simple : vise un pic d'environ 0,5, entre ×1 et ×8, sans à-coups.
final class Gain: @unchecked Sendable {
    private var current: Float = 1
    private var recentPeak: Float = 0.05
    func next(peak: Float) -> Float {
        recentPeak = max(peak, recentPeak * 0.95)   // suit le niveau, redescend lentement
        let target = min(8, max(1, 0.5 / max(recentPeak, 0.001)))
        current += (target - current) * 0.3
        return current
    }
}

extension SpeechIn {
    /// Test : envoie un fichier audio par le MÊME chemin que le micro (tampons convertis dans un flux),
    /// pour séparer un problème de micro d'un problème d'analyse.
    static func transcribeAsStream(file url: URL, volatile: Bool) async throws -> (final: String, volatile: String) {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: volatile ? [.volatileResults] : [], attributeOptions: [])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { return ("", "") }
        print("  format du modèle : \(format)")
        let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
        do { try await analyzer.start(inputSequence: stream) } catch { print("  ✗ start : \(error)"); throw error }
        let collect = Task { () -> (String, String) in
            var finals = "", last = ""
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal { finals += text } else { last = text }
            }
            return (finals, last)
        }
        let file = try AVAudioFile(forReading: url)
        let fileFormat = file.processingFormat
        guard let converter = AVAudioConverter(from: fileFormat, to: format) else { return ("", "") }
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: 4096) else { break }
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / fileFormat.sampleRate) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { break }
            var fed = false
            converter.convert(to: converted, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            if converted.frameLength > 0 { builder.yield(AnalyzerInput(buffer: converted)) }
        }
        builder.finish()
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch { print("  ✗ finalize : \(error)"); throw error }
        do { return try await collect.value } catch { print("  ✗ résultats : \(error)"); throw error }
    }
}
