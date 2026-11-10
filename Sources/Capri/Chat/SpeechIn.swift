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
        guard await Self.isModelInstalled() else { onProblem(.modelMissing); return }
        // Micro : macOS demande l'autorisation la première fois.
        guard await AVCaptureDevice.requestAccess(for: .audio) else { onProblem(.micDenied); return }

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
                    self?.onProblem(.failed(error.localizedDescription))
                }
            }

            // Le micro → conversion au format du modèle → l'analyseur.
            let input = engine.inputNode
            let micFormat = input.outputFormat(forBus: 0)
            let converter = AVAudioConverter(from: micFormat, to: format)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { buffer, _ in
                guard let converter,
                      let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(
                        Double(buffer.frameLength) * format.sampleRate / micFormat.sampleRate) + 1) else { return }
                var fed = false
                converter.convert(to: converted, error: nil) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buffer
                }
                builder.yield(AnalyzerInput(buffer: converted))
            }
            engine.prepare()
            try engine.start()
            setListening(true)
        } catch {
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
