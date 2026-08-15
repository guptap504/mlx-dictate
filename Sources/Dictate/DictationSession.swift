@preconcurrency import AVFoundation
import Foundation
import Speech

/// Lock-protected RMS level shared by the realtime audio tap and the main-actor UI.
final class AudioMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0

    func update(_ value: Float) {
        lock.lock(); defer { lock.unlock() }
        self.value = value
    }

    func read() -> Float {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Common surface for both transcription backends (Apple Speech, MLX Whisper).
@MainActor
protocol DictationSessionLike: AnyObject {
    func finish(commit: Bool)
}

extension DictationSession: DictationSessionLike {}

/// One dictation run: mic capture → SpeechAnalyzer(DictationTranscriber + SpeechDetector)
/// → live transcript into `model`. All session control happens on the main actor;
/// heavy work runs inside `SpeechAnalyzer` (an actor) and async sequences.
@MainActor
final class DictationSession {
    // MARK: - Real-time input bridge
    //
    // The audio tap fires on a real-time thread. This box forwards buffers to the
    // analyzer input stream from there, converting sample rates as needed. It is
    // deliberately `@unchecked Sendable` with an internal lock — no actor hopping
    // on the render path.
    fileprivate final class InputBridge: @unchecked Sendable {
        private final class ConversionState: @unchecked Sendable {
            let source: AVAudioPCMBuffer
            var served = false

            init(source: AVAudioPCMBuffer) {
                self.source = source
            }
        }

        private let lock = NSLock()
        private var builder: AsyncStream<AnalyzerInput>.Continuation?
        private let inputFormat: AVAudioFormat
        private let targetFormat: AVAudioFormat
        private let converter: AVAudioConverter?
        private let meter: AudioMeter

        init(inputFormat: AVAudioFormat, targetFormat: AVAudioFormat, meter: AudioMeter) {
            self.inputFormat = inputFormat
            self.targetFormat = targetFormat
            self.converter = AVAudioConverter(from: inputFormat, to: targetFormat)
            self.meter = meter
        }

        func attach(builder: AsyncStream<AnalyzerInput>.Continuation) {
            lock.lock(); defer { lock.unlock() }
            self.builder = builder
        }

        func push(_ source: AVAudioPCMBuffer) {
            meter.update(rms(source))
            lock.lock(); defer { lock.unlock() }
            guard let builder else { return }
            guard let converter else { return }
            let capacity = AVAudioFrameCount(
                ceil(Double(source.frameLength) * targetFormat.sampleRate / inputFormat.sampleRate) + 1
            )
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            let state = ConversionState(source: source)
            var convertError: NSError?
            converter.convert(to: output, error: &convertError) { _, status in
                if state.served {
                    status.pointee = .noDataNow
                    return nil
                }
                state.served = true
                status.pointee = .haveData
                return state.source
            }
            guard output.frameLength > 0 else { return }
            builder.yield(AnalyzerInput(buffer: output))
        }

        private func rms(_ buffer: AVAudioPCMBuffer) -> Float {
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
            var sum: Float = 0
            for index in 0..<Int(buffer.frameLength) {
                let sample = channel[index]
                sum += sample * sample
            }
            return sqrt(sum / Float(buffer.frameLength))
        }

        func finish() {
            lock.lock(); defer { lock.unlock() }
            builder?.finish()
            builder = nil
        }
    }

    // MARK: - Members

    let model: DictationModel
    let transcriber: DictationTranscriber
    let detector: SpeechDetector
    let analyzer: SpeechAnalyzer
    let locale: Locale

    private let engine = AVAudioEngine()
    private let inputNode: AVAudioInputNode
    private var bridge: InputBridge?
    private let meter = AudioMeter()
    private var resultsTask: Task<Void, Never>?
    private var detectorTask: Task<Void, Never>?
    private var silenceTimer: Timer?
    private var clockTimer: Timer?
    private var meterTimer: Timer?
    private var stopInFlight = false

    /// Stops the session and returns the final transcript (empty when cancelled).
    private var onStopped: (String) -> Void = { _ in }

    private init(model: DictationModel, locale: Locale) {
        self.model = model
        self.locale = locale
        self.transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        self.detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: .medium),
            reportResults: true
        )
        self.analyzer = SpeechAnalyzer(modules: [transcriber, detector])
        self.inputNode = engine.inputNode
    }

    // MARK: - Lifecycle

    /// Prepare everything and start listening. Publishes model-asset install progress
    /// to `model.assetProgress`. Only returns once the analyzer is live.
    static func start(model: DictationModel, onStopped: @escaping (String) -> Void) async throws -> DictationSession {
        model.phase = .preparing("Requesting microphone…")
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            model.phase = .failed("Microphone access denied. Enable it in System Settings → Privacy & Security → Microphone.")
            throw DictateError.microphoneDenied
        }

        model.phase = .preparing("Preparing speech model…")
        let locale = await DictationTranscriber.supportedLocale(equivalentTo: model.locale) ?? model.locale
        _ = try? await AssetInventory.reserve(locale: locale)
        try await installAssetsIfNeeded(model: model, modules: [DictationTranscriber(locale: locale, preset: .progressiveLongDictation)])

        let session = DictationSession(model: model, locale: locale)
        session.setup(onStopped: onStopped)
        try await session.run()
        return session
    }

    private static func installAssetsIfNeeded(model: DictationModel, modules: [any SpeechModule]) async throws {
        let installed = await DictationTranscriber.installedLocales
        let locale = await DictationTranscriber.supportedLocale(equivalentTo: model.locale) ?? model.locale
        guard !installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else { return }
        model.phase = .preparing("Downloading speech model…")
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: modules) else {
            model.phase = .failed("Speech model unavailable — check network and try again.")
            throw DictateError.assetUnavailable
        }
        let progress = request.progress
        let poll = Task {
            while !progress.isFinished && !Task.isCancelled {
                model.assetProgress = progress.fractionCompleted
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { poll.cancel() }
        try await request.downloadAndInstall()
        model.assetProgress = 1.0
    }

    private func setup(onStopped: @escaping (String) -> Void) {
        self.onStopped = onStopped
    }

    private func run() async throws {
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            model.phase = .failed("No compatible audio format for the speech model.")
            throw DictateError.noAudioFormat
        }
        try await analyzer.prepareToAnalyze(in: targetFormat)

        let inputFormat = inputNode.outputFormat(forBus: 0)
        let (inputSequence, inputBuilder) = AsyncStream<AnalyzerInput>.makeStream()
        let bridge = InputBridge(inputFormat: inputFormat, targetFormat: targetFormat, meter: meter)
        bridge.attach(builder: inputBuilder)
        self.bridge = bridge

        // The tap fires on an audio real-time thread. Consult the nonisolated
        // factory (below) rather than writing a closure here: inference from an
        // @MainActor context would make this block MainActor-isolated and crash
        // the realtime thread with an isolation assertion.
        inputNode.installTap(
            onBus: 0,
            bufferSize: 2048,
            format: inputFormat,
            block: microphoneTapHandler(bridge)
        )

        try await analyzer.start(inputSequence: inputSequence)
        try engine.start()

        resultsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for try await result in transcriber.results {
                    model.append(result: result)
                }
            } catch {
                if !stopInFlight {
                    model.phase = .failed("Transcription error: \(error.localizedDescription)")
                }
            }
        }

        detectorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for try await detection in detector.results {
                    if detection.speechDetected { model.touchSpeech() }
                }
            } catch { }
        }

        model.reset()
        model.phase = .listening
        scheduleTimers()
    }

    // MARK: - Timers

    private func scheduleTimers() {
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopInFlight, self.model.isRecording else { return }
                let silence = CFAbsoluteTimeGetCurrent() - self.model.lastSpeechAt
                if self.model.silenceTimeout > 0,
                   self.model.hasDetectedSpeech,
                   silence > self.model.silenceTimeout {
                    self.finish(commit: true)
                } else if self.model.elapsedSeconds > self.model.maxDuration {
                    self.finish(commit: true)
                }
            }
        }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.elapsedTick() }
        }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.updateAudioLevel(self.meter.read())
            }
        }
    }

    private func invalidateTimers() {
        silenceTimer?.invalidate(); silenceTimer = nil
        clockTimer?.invalidate(); clockTimer = nil
        meterTimer?.invalidate(); meterTimer = nil
    }

    // MARK: - Completion

    /// Commit (paste) or cancel, then tear down.
    func finish(commit: Bool) {
        guard !stopInFlight else { return }
        stopInFlight = true
        invalidateTimers()
        model.phase = .finalizing

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.stopEngineAndAnalyzer()

            let text = commit ? model.displayText : ""
            model.phase = commit
                ? (text.isEmpty ? .cancelled : .pasted(text))
                : .cancelled

            onStopped(text)
        }
    }

    private func stopEngineAndAnalyzer() async {
        inputNode.removeTap(onBus: 0)
        engine.stop()
        bridge?.finish()
        bridge = nil

        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            NSLog("[mlx-dictate] analyzer finalization failed: %@", String(describing: error))
        }
        await resultsTask?.value
        await detectorTask?.value
        _ = await AssetInventory.release(reservedLocale: locale)
    }
}

/// Nonisolated factory for the audio-tap block. File-private to keep the
/// `InputBridge` type encapsulated.
private func microphoneTapHandler(_ bridge: DictationSession.InputBridge)
    -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { buffer, _ in bridge.push(buffer) }
}

enum DictateError: LocalizedError {
    case microphoneDenied
    case assetUnavailable
    case noAudioFormat
    case pythonUnavailable
    case setupFailed(String, Int32)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Microphone access was denied."
        case .assetUnavailable: "The speech model asset could not be obtained."
        case .noAudioFormat: "No compatible audio format exists for the speech analyzer."
        case .pythonUnavailable:
            "Python 3.9+ is required for MLX Whisper, but it was not found. "
            + "Install the Xcode Command Line Tools when prompted, then try again."
        case .setupFailed(let tool, let code):
            "\(tool) failed with exit code \(code). Check your network connection and try again."
        }
    }
}
