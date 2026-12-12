import Foundation
import Speech
import AVFoundation

/// Handles all speech recognition and audio capture logic.
///
/// Built on `SpeechAnalyzer`, which analyzes one continuous audio stream for the
/// lifetime of the session. There is no session length limit, so there is no
/// restart loop, no stitching of text across sessions, and no window in which
/// speech is dropped while a new request spins up.
@MainActor
final class SpeechRecognizer: ObservableObject {

    // MARK: - Published Properties

    @Published private(set) var transcript: String = ""
    @Published private(set) var isListening: Bool = false

    /// True while the on-device language model downloads. First launch on a new
    /// device can take a while, so the UI says so rather than looking hung.
    @Published private(set) var isPreparingModel: Bool = false

    @Published private(set) var authorizationStatus: AuthorizationStatus = .notDetermined

    /// Set when transcription fails to start, so the UI can say what went wrong
    /// instead of sitting on a placeholder forever.
    @Published private(set) var errorMessage: String?

    enum AuthorizationStatus {
        case notDetermined
        case authorized
        case denied
        case restricted
    }

    enum RecognizerError: LocalizedError {
        case transcriberUnavailable
        case unsupportedLocale(Locale)
        case noCompatibleAudioFormat

        var errorDescription: String? {
            switch self {
            case .transcriberUnavailable:
                return "Speech transcription is unavailable on this device."
            case .unsupportedLocale(let locale):
                return "Speech transcription is not supported for \(locale.identifier)."
            case .noCompatibleAudioFormat:
                return "No audio format compatible with the transcriber is available."
            }
        }
    }

    // MARK: - Private Properties

    private let requestedLocale = Locale(identifier: "en-US")
    private var audioEngine = AVAudioEngine()

    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var transcriptionTask: Task<Void, Never>?
    private var silenceTask: Task<Void, Never>?

    /// How long speech must pause before the next utterance starts a new turn.
    private let silenceGap: Duration = .seconds(1.5)

    /// Upper bound on the text kept for one turn. Well beyond what fits on the
    /// largest screen at the smallest caption size.
    private let maxTurnCharacters = 4000

    /// Text the analyzer has finalized in the current turn, plus the in-flight
    /// text it may still revise. Finalized text accumulates; volatile text is
    /// replaced wholesale each time a new estimate arrives.
    private var finalizedText = AttributedString()
    private var volatileText = AttributedString()

    /// Set once speech has paused, so the next utterance starts a fresh turn
    /// instead of appending to the previous one forever.
    private var isTurnFrozen = false

    /// Whether the app wants captions running. Stays true across interruptions,
    /// so the recognizer knows to bring itself back up afterwards.
    private var wantsListening = false

    /// `reconcile` is the only place that starts or stops the pipeline. These
    /// flags keep overlapping requests from running it twice at once.
    private var isReconciling = false
    private var reconcileAgain = false
    private var restartRequested = false

    /// Tracks what has been done to `audioEngine`, since the system can stop
    /// the engine behind our back and `isRunning` alone can't tell us why.
    private var tapInstalled = false
    private var engineIsLive = false

    private let maxStartAttempts = 5
    private var notificationObservers: [NSObjectProtocol] = []

    init() {
        observeAudioEvents()
    }

    // MARK: - Authorization

    /// Request both microphone and speech recognition permissions
    func requestAuthorization() async {
        // Request microphone permission first
        let microphoneGranted = await requestMicrophoneAccess()

        guard microphoneGranted else {
            authorizationStatus = .denied
            return
        }

        // Then request speech recognition permission
        await requestSpeechRecognitionAccess()
    }

    private func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func requestSpeechRecognitionAccess() async {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }

        switch status {
        case .authorized:
            authorizationStatus = .authorized
        case .denied:
            authorizationStatus = .denied
        case .restricted:
            authorizationStatus = .restricted
        case .notDetermined:
            authorizationStatus = .notDetermined
        @unknown default:
            authorizationStatus = .denied
        }
    }

    // MARK: - Transcription Control

    /// Start real-time speech transcription. Once started, the recognizer
    /// restarts itself after interruptions until `cleanup()` is called.
    func startTranscribing() async {
        guard authorizationStatus == .authorized else { return }
        wantsListening = true
        await reconcile()
    }

    /// Tear the pipeline down and bring it back up, if captions are wanted.
    private func requestRestart() {
        guard wantsListening else { return }
        restartRequested = true
        Task { await reconcile() }
    }

    /// Drive the pipeline toward what `wantsListening` asks for. Only one copy
    /// runs at a time; requests that arrive mid-run are picked up by another
    /// pass of the loop rather than starting a second, overlapping run.
    private func reconcile() async {
        guard !isReconciling else {
            reconcileAgain = true
            return
        }
        isReconciling = true
        defer { isReconciling = false }

        var failures = 0

        while true {
            reconcileAgain = false

            if !wantsListening {
                restartRequested = false
                await stopTranscribing()
                await deactivateAudioSession()
            } else if restartRequested || !isListening {
                if restartRequested {
                    restartRequested = false
                    await stopTranscribing()
                    // Give the audio hardware a moment to settle after a change.
                    try? await Task.sleep(for: .milliseconds(300))
                }

                if wantsListening {
                    do {
                        try await beginAnalysis()
                        isListening = true
                        errorMessage = nil
                    } catch {
                        print("Failed to start transcription: \(error.localizedDescription)")
                        await stopTranscribing()
                        errorMessage = error.localizedDescription

                        // The microphone may be briefly unavailable (a call, Siri),
                        // so try again a few times before giving up.
                        failures += 1
                        if failures < maxStartAttempts {
                            try? await Task.sleep(for: .seconds(failures))
                            reconcileAgain = true
                        }
                    }
                }
            }

            guard reconcileAgain || (restartRequested && wantsListening) else { break }
        }
    }

    /// Stop the audio engine and the analyzer. Leaves `wantsListening` alone.
    private func stopTranscribing() async {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        silenceTask?.cancel()
        silenceTask = nil

        audioEngine.stop()
        engineIsLive = false
        // The tap outlives a system-initiated stop, and installing a second one
        // on the same bus crashes, so remove it whether or not the engine ran.
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }

        // Close the input stream first so the analyzer sees a clean end of input.
        inputContinuation?.finish()
        inputContinuation = nil

        let finishing = analyzer
        analyzer = nil
        isListening = false

        try? await finishing?.finalizeAndFinishThroughEndOfInput()
    }

    // MARK: - Interruption Recovery

    private func observeAudioEvents() {
        let center = NotificationCenter.default

        // Another app, a call, or Siri took the microphone and has given it back.
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard rawType == AVAudioSession.InterruptionType.ended.rawValue else { return }
            MainActor.assumeIsolated { self?.requestRestart() }
        })

        // The input hardware changed (headphones, AirPods), which stops the engine.
        notificationObservers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engineIsLive, !self.audioEngine.isRunning else { return }
                self.requestRestart()
            }
        })

        // The system audio service restarted; existing engines are dead.
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.audioEngine = AVAudioEngine()
                self.tapInstalled = false
                self.engineIsLive = false
                self.requestRestart()
            }
        })
    }

    // MARK: - Analysis Setup

    private func beginAnalysis() async throws {
        guard SpeechTranscriber.isAvailable else {
            throw RecognizerError.transcriberUnavailable
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
            throw RecognizerError.unsupportedLocale(requestedLocale)
        }

        // .progressiveTranscription reports volatile results as speech arrives and
        // finalizes them behind, which is the shape a live caption wants.
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)

        let modules: [any SpeechModule] = [transcriber]
        try await prepareModel(for: modules, locale: locale)

        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw RecognizerError.noCompatibleAudioFormat
        }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        self.analyzer = analyzer

        resetTurn()
        consumeResults(from: transcriber)

        try await activateAudioSession()
        let inputSequence = try startAudioEngine(analyzerFormat: analyzerFormat)
        try await analyzer.start(inputSequence: inputSequence)
    }

    /// Download and reserve the on-device model for `locale` if it isn't ready.
    private func prepareModel(for modules: [any SpeechModule], locale: Locale) async throws {
        if await AssetInventory.status(forModules: modules) != .installed {
            isPreparingModel = true
            defer { isPreparingModel = false }

            if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                try await request.downloadAndInstall()
            }
        }

        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(where: { $0.identifier == locale.identifier }) {
            try await AssetInventory.reserve(locale: locale)
        }
    }

    // MARK: - Results

    private func consumeResults(from transcriber: SpeechTranscriber) {
        transcriptionTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    self?.apply(result)
                }
            } catch {
                print("Transcription stream ended: \(error.localizedDescription)")
            }

            // Cancelled means we stopped it ourselves. Otherwise the stream died
            // underneath us, so bring the whole pipeline back up.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.requestRestart()
        }
    }

    private func apply(_ result: SpeechTranscriber.Result) {
        // A silence closed the previous turn, so this speech starts a new one.
        if isTurnFrozen {
            resetTurn()
        }

        if result.isFinal {
            finalizedText += result.text
            volatileText = AttributedString()
            trimFinalizedText()
        } else {
            volatileText = result.text
        }

        var combined = finalizedText
        combined += volatileText
        let updated = String(combined.characters)

        // Only restart the countdown when the text actually changed, so repeated
        // volatile updates during a pause can't keep the turn alive forever.
        guard updated != transcript else { return }
        transcript = updated
        scheduleTurnFreeze()
    }

    /// Close the current turn once speech has paused for `silenceGap`. The text
    /// stays on screen until the next utterance, which then replaces it.
    private func scheduleTurnFreeze() {
        silenceTask?.cancel()
        silenceTask = Task { [weak self] in
            guard let gap = self?.silenceGap else { return }
            try? await Task.sleep(for: gap)
            guard !Task.isCancelled else { return }
            self?.isTurnFrozen = true
        }
    }

    /// Speech with no pauses (a TV, a lecture) never ends the turn, so drop the
    /// oldest words once the turn is far longer than any screen can show.
    private func trimFinalizedText() {
        let characters = finalizedText.characters
        guard characters.count > maxTurnCharacters else { return }

        let cut = characters.index(characters.endIndex, offsetBy: -maxTurnCharacters)
        // Start at a word boundary rather than mid-word.
        let start = characters[cut...].firstIndex(of: " ").map { characters.index(after: $0) } ?? cut
        finalizedText = AttributedString(finalizedText[start...])
    }

    private func resetTurn() {
        finalizedText = AttributedString()
        volatileText = AttributedString()
        isTurnFrozen = false
    }

    // MARK: - Private Audio Setup

    /// Activating the session blocks until the audio system responds, which can
    /// take seconds, so it runs off the main thread.
    private nonisolated func activateAudioSession() async throws {
        try await Task.detached(priority: .userInitiated) {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        }.value
    }

    private nonisolated func deactivateAudioSession() async {
        await Task.detached(priority: .userInitiated) {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                print("Failed to deactivate audio session: \(error.localizedDescription)")
            }
        }.value
    }

    private func startAudioEngine(analyzerFormat: AVAudioFormat) throws -> AsyncStream<AnalyzerInput> {
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        inputContinuation = continuation

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        let converter = AudioFormatConverter(from: recordingFormat, to: analyzerFormat)

        // This tap runs on a realtime audio thread, so it only touches the
        // converter and the Sendable stream continuation.
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { buffer, _ in
            guard let converted = converter.convert(buffer) else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        }
        tapInstalled = true

        audioEngine.prepare()
        try audioEngine.start()
        engineIsLive = true

        return stream
    }

    // MARK: - Cleanup

    /// Stop captions and release the microphone until `startTranscribing()`.
    func cleanup() async {
        wantsListening = false
        await reconcile()
    }
}

// MARK: - Audio Format Conversion

/// Reformats microphone buffers into the format the analyzer asked for.
///
/// Only ever called from the realtime audio tap, which is why it is not
/// main-actor isolated and why `@unchecked Sendable` holds: that tap is the
/// single caller and delivers buffers serially.
private final class AudioFormatConverter: @unchecked Sendable {

    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
        // No converter needed when the engine already hands us the right format.
        self.converter = inputFormat == outputFormat
            ? nil
            : AVAudioConverter(from: inputFormat, to: outputFormat)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
        guard capacity > 0,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        var didProvideInput = false
        let status = converter.convert(to: output, error: nil) { _, inputStatus in
            if didProvideInput {
                inputStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            inputStatus.pointee = .haveData
            return buffer
        }

        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}
