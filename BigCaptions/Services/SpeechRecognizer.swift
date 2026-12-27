import Foundation
import Speech
import AVFoundation

/// Handles all speech recognition and audio capture logic.
///
/// Built on `SpeechAnalyzer`, which analyzes one continuous audio stream for the
/// lifetime of the session. There is no session length limit, so there is no
/// restart loop, no stitching of text across sessions, and no window in which
/// speech is dropped while a new request spins up.
///
/// Everything runs on the device, so the microphone is the only permission
/// needed. The speech recognition prompt applies only to `SFSpeechRecognizer`.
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
    }

    enum RecognizerError: LocalizedError {
        case unsupportedDevice
        case modelDownloadFailed
        case microphoneUnavailable
        case couldNotStart

        var errorDescription: String? {
            switch self {
            case .unsupportedDevice:
                return "This device does not support live captions in English."
            case .modelDownloadFailed:
                return "Could not download the speech model. Check your internet connection. Trying again..."
            case .microphoneUnavailable:
                return "The microphone is not available. Trying again..."
            case .couldNotStart:
                return "Captions could not start. Trying again..."
            }
        }

        /// Whether trying again could help.
        var isPermanent: Bool { self == .unsupportedDevice }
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

    /// Consecutive failed starts, which set how long to wait before the next.
    private var failures = 0
    private let maxRetryDelay = 10
    private var retryTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?

    private var notificationObservers: [NSObjectProtocol] = []

    init() {
        observeAudioEvents()
    }

    // MARK: - Authorization

    func requestAuthorization() async {
        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        authorizationStatus = granted ? .authorized : .denied
    }

    // MARK: - Transcription Control

    /// Start real-time speech transcription. Once started, the recognizer
    /// restarts itself after interruptions until `cleanup()` is called.
    func startTranscribing() async {
        guard authorizationStatus == .authorized else { return }
        wantsListening = true
        // A fresh request should not sit out a retry delay left from earlier.
        retryTask?.cancel()
        failures = 0
        startWatchdog()
        await reconcile()
    }

    /// Tear the pipeline down and bring it back up, if captions are wanted.
    private func requestRestart() {
        guard wantsListening else { return }
        retryTask?.cancel()
        restartRequested = true
        Task { await reconcile() }
    }

    /// Try again after `seconds`, for as long as captions are wanted. Whoever is
    /// reading the screen may not know how to restart the app, so never give up.
    private func scheduleRetry(after seconds: Int) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.requestRestart()
        }
    }

    /// The system can stop the engine without sending a notification we can act
    /// on, so check that it is really running whenever we claim to be listening.
    private func startWatchdog() {
        guard watchdogTask == nil else { return }
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                if self.isListening, !self.isReconciling, !self.audioEngine.isRunning {
                    self.isListening = false
                    self.requestRestart()
                }
            }
        }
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

        repeat {
            reconcileAgain = false

            if !wantsListening {
                restartRequested = false
                stopTranscribing()
                await deactivateAudioSession()
            } else if restartRequested || !isListening {
                let isRestart = restartRequested
                restartRequested = false
                // Always clear out the last attempt: an interruption can leave
                // the tap installed, and installing a second one crashes.
                stopTranscribing()
                if isRestart {
                    // Give the audio hardware a moment to settle after a change.
                    try? await Task.sleep(for: .milliseconds(300))
                }
                if wantsListening {
                    await attemptStart()
                }
            }
        } while reconcileAgain || (restartRequested && wantsListening)
    }

    private func attemptStart() async {
        do {
            try await beginAnalysis()
            isListening = true
            errorMessage = nil
            failures = 0
        } catch {
            print("Failed to start transcription: \(error)")
            stopTranscribing()

            let known = error as? RecognizerError
            errorMessage = (known ?? .couldNotStart).localizedDescription
            guard known?.isPermanent != true, wantsListening else { return }

            // The microphone may be in use (a call, Siri) or the network down.
            failures += 1
            scheduleRetry(after: min(failures, maxRetryDelay))
        }
    }

    /// Stop the audio engine and the analyzer. Leaves `wantsListening` alone.
    private func stopTranscribing() {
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
            // An engine remembers the input format it started with. Use a new one
            // next time, since the microphone may have changed.
            audioEngine = AVAudioEngine()
        }

        inputContinuation?.finish()
        inputContinuation = nil
        isListening = false

        // Cancel rather than finalize. Finalizing waits for an input sequence to
        // end, so it never returns if the microphone failed before one started
        // (Siri or a call still had it), and that would block every retry.
        // Nothing reads the last results anyway, and nothing waits on this.
        if let finishing = analyzer {
            analyzer = nil
            Task { await finishing.cancelAndFinishNow() }
        }
    }

    // MARK: - Interruption Recovery

    private func observeAudioEvents() {
        let center = NotificationCenter.default

        // Another app, a call, or Siri took the microphone or gave it back.
        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = rawType == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated {
                guard let self, self.wantsListening else { return }
                if began {
                    self.isListening = false
                    // The end of an interruption is not always announced.
                    self.scheduleRetry(after: self.maxRetryDelay)
                } else {
                    self.requestRestart()
                }
            }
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
        // .progressiveTranscription reports volatile results as speech arrives and
        // finalizes them behind, which is the shape a live caption wants.
        if SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            try await run(transcriber, locale: locale) { ($0.text, $0.isFinal) }
        } else if let locale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            // Older devices can't run SpeechTranscriber. This one uses the same
            // models as keyboard dictation.
            // Finalizing often keeps old words from reappearing in a new turn.
            let transcriber = DictationTranscriber(
                locale: locale,
                contentHints: [],
                transcriptionOptions: [.punctuation],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: []
            )
            try await run(transcriber, locale: locale) { ($0.text, $0.isFinal) }
        } else {
            throw RecognizerError.unsupportedDevice
        }
    }

    /// Start analyzing the microphone with `transcriber`. `read` pulls out the
    /// text, and whether it is final, from that transcriber's own result type.
    private func run<Transcriber: SpeechModule>(
        _ transcriber: Transcriber,
        locale: Locale,
        read: @escaping (Transcriber.Result) -> (text: AttributedString, isFinal: Bool)
    ) async throws {
        let modules: [any SpeechModule] = [transcriber]
        do {
            try await prepareModel(for: modules, locale: locale)
        } catch {
            print("Failed to prepare the speech model: \(error)")
            throw RecognizerError.modelDownloadFailed
        }

        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw RecognizerError.couldNotStart
        }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        self.analyzer = analyzer

        resetTurn()
        consumeResults(from: transcriber, read: read)

        do {
            try await activateAudioSession()
        } catch {
            throw RecognizerError.microphoneUnavailable
        }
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

    private func consumeResults<Transcriber: SpeechModule>(
        from transcriber: Transcriber,
        read: @escaping (Transcriber.Result) -> (text: AttributedString, isFinal: Bool)
    ) {
        transcriptionTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    // A result already on its way when captions stopped must not
                    // put text back on a screen that was just cleared.
                    guard !Task.isCancelled else { break }
                    let (text, isFinal) = read(result)
                    self?.apply(text, isFinal: isFinal)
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

    private func apply(_ text: AttributedString, isFinal: Bool) {
        if isTurnFrozen {
            // A final result that arrives after the pause, while unfinished text
            // is still on screen, settles that text. It is not new speech, so it
            // must not start a turn. Anything else is the next utterance.
            let settlesShownText = isFinal && !volatileText.characters.isEmpty
            if !settlesShownText {
                resetTurn()
            }
        }

        if isFinal {
            finalizedText += text
            volatileText = AttributedString()
            trimFinalizedText()
        } else {
            volatileText = text
        }

        var combined = finalizedText
        combined += volatileText
        let updated = String(combined.characters)

        // Only restart the countdown when the text actually changed, so repeated
        // volatile updates during a pause can't keep the turn alive forever.
        guard updated != transcript else {
            // An open turn always needs a countdown, or it would never close and
            // the next utterance would be added to this one.
            if !isTurnFrozen && silenceTask == nil {
                scheduleTurnFreeze()
            }
            return
        }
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
            self?.silenceTask = nil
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
            try audioSession.setCategory(.record, mode: .measurement)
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
        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        // With no working microphone the format is empty, and tapping it crashes.
        guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
            throw RecognizerError.microphoneUnavailable
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        inputContinuation = continuation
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
        retryTask?.cancel()
        watchdogTask?.cancel()
        watchdogTask = nil
        // Captions can be private. Don't keep the last conversation around for
        // the app switcher or for whoever picks the device up next.
        transcript = ""
        resetTurn()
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
