import AVFoundation
import Foundation

/// MLX Whisper transcription backend: records the microphone to a WAV file,
/// runs the local `mlx_whisper` binary (GPU via Apple's MLX), and hands the
/// transcript to the same overlay/paste lifecycle as the Apple Speech path.
@MainActor
final class WhisperSession: DictationSessionLike {
    private static let whisperModelDefault = "mlx-community/whisper-turbo"

    // MARK: - Recorder

    /// Writes the mic tap to a WAV file on the real-time thread.
    final class Recorder: @unchecked Sendable {
        private let engine = AVAudioEngine()
        private var audioFile: AVAudioFile?
        private let meter: AudioMeter
        private var stopped = false
        private let url: URL

        init(meter: AudioMeter, url: URL) throws {
            self.meter = meter
            self.url = url
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            audioFile = try AVAudioFile(forWriting: url, settings: format.settings)
        }

        func start() throws {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(
                onBus: 0,
                bufferSize: 2048,
                format: format,
                block: recorderTapHandler(self)
            )
            try engine.start()
        }

        func write(_ buffer: AVAudioPCMBuffer) {
            meter.update(rms(buffer))
            guard !stopped else { return }
            try? audioFile?.write(from: buffer)
        }

        func stop() {
            guard !stopped else { return }
            stopped = true
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioFile = nil          // release the handle so mlx_whisper can read it
            _ = url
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
    }

    // MARK: - Members

    let model: DictationModel
    private var recorder: Recorder?
    private let meter = AudioMeter()
    private var silenceTimer: Timer?
    private var clockTimer: Timer?
    private var stopInFlight = false
    private var onStopped: (String) -> Void = { _ in }
    private var workingDir: URL?

    private init(model: DictationModel) {
        self.model = model
    }

    static func start(model: DictationModel, onStopped: @escaping (String) -> Void) async throws -> WhisperSession {
        model.phase = .preparing("Requesting microphone…")
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            model.phase = .failed("Microphone access denied. Enable it in System Settings → Privacy & Security → Microphone.")
            throw DictateError.microphoneDenied
        }
        let session = WhisperSession(model: model)
        session.onStopped = onStopped
        try session.beginRecording()
        return session
    }

    private func beginRecording() throws {
        workingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-dictate-\(UUID().uuidString)", isDirectory: true)
        guard let workingDir else { throw DictateError.noAudioFormat }
        try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
        let recorder = try Recorder(meter: meter, url: workingDir.appendingPathComponent("record.wav"))
        try recorder.start()
        self.recorder = recorder

        scheduleTimers()
        model.reset()
        model.phase = .listening
    }

    // MARK: - Timers

    private var baseline: Float = 0
    private var calibrating = true
    private var silentMs: Int = 0

    private func scheduleTimers() {
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopInFlight, self.model.isRecording else { return }
                let level = self.meter.read()
                if self.calibrating {
                    self.baseline = max(self.baseline, level)
                    if self.baseline > 0 { self.calibrating = false }
                    return
                }
                let threshold = max(self.baseline * 3, 0.008)
                if level < threshold {
                    self.silentMs += 100
                    if self.silentMs > Int(self.model.silenceTimeout * 1000) {
                        self.finish(commit: true)
                    }
                } else {
                    self.silentMs = 0
                }
            }
        }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopInFlight, self.model.isRecording else { return }
                self.model.elapsedTick()
                if self.model.elapsedSeconds > self.model.maxDuration {
                    self.finish(commit: true)
                }
            }
        }
    }

    private func invalidateTimers() {
        silenceTimer?.invalidate(); silenceTimer = nil
        clockTimer?.invalidate(); clockTimer = nil
    }

    // MARK: - Completion

    func finish(commit: Bool) {
        guard !stopInFlight else { return }
        stopInFlight = true
        invalidateTimers()
        recorder?.stop()

        guard commit else {
            model.phase = .cancelled
            onStopped("")
            return
        }

        model.phase = .preparing("Transcribing with MLX Whisper…")
        let audioURL = workingDir?.appendingPathComponent("record.wav")
        guard let audioURL, FileManager.default.fileExists(atPath: audioURL.path) else {
            model.phase = .failed("No audio captured.")
            let text = ""
            self.model.phase = .cancelled
            onStopped(text)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let outputDir = self.workingDir!
            let modelName = self.model.mlxModel
            let text = await Task.detached(priority: .userInitiated) {
                runMLXWhisper(audio: audioURL, outDir: outputDir, model: modelName)
            }.value

            if let text, !text.isEmpty {
                self.model.phase = .pasted(text)
                self.onStopped(text)
            } else {
                self.model.phase = .failed(
                    "MLX Whisper failed. Check the model is installed — menu bar → Setup MLX Whisper…"
                )
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    MainActor.assumeIsolated {
                        self?.model.phase = .cancelled
                        self?.onStopped("")
                    }
                }
            }
        }
    }
}

// MARK: - MLX Whisper runtime

/// Locates, downloads, and installs the MLX Whisper runtime into a per-user
/// folder — no Homebrew or Python setup required from the user.
///
/// Everything lives under `~/.mlx-dictate/`:
///   - `mlx-whisper/`   a venv created with the system `python3`, then
///                      `pip install mlx-whisper`
///   - `bin/ffmpeg`     a prebuilt static ffmpeg (LGPL), downloaded on demand
///
/// The Whisper model itself downloads automatically on first dictation.
enum MLXWhisper {
    static let homeDir = FileManager.default.homeDirectoryForCurrentUser

    /// Everything the app creates/installs lives under this one folder.
    static let systemRoot = homeDir.appendingPathComponent(".mlx-dictate", isDirectory: true)

    static let venvURL = systemRoot.appendingPathComponent("mlx-whisper", isDirectory: true)
    static let consoleScript = venvURL.appendingPathComponent("bin/mlx_whisper")
    static let venvPython = venvURL.appendingPathComponent("bin/python")

    static let ffmpegDir = systemRoot.appendingPathComponent("bin", isDirectory: true)
    static let ffmpegPath = ffmpegDir.appendingPathComponent("ffmpeg")

    #if arch(arm64)
    private static let ffmpegArch = "arm64"
    #else
    private static let ffmpegArch = "x64"
    #endif
    private static let ffmpegDownloadURL =
        "https://github.com/eugeneware/ffmpeg-static/releases/latest/download/ffmpeg-darwin-\(ffmpegArch).gz"

    static var installed: Bool {
        FileManager.default.isExecutableFile(atPath: consoleScript.path)
    }

    /// True if anything was set up by the app (venv and/or downloaded ffmpeg).
    static var hasManagedArtifacts: Bool {
        FileManager.default.fileExists(atPath: systemRoot.path)
    }

    /// Deletes everything the app created under ~/.mlx-dictate. ffmpeg installed
    /// separately on PATH is never touched.
    static func removeAll(detail: @escaping @Sendable (String) -> Void) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: systemRoot.path) else { return }

        if fm.fileExists(atPath: venvURL.path) {
            detail("$ rm -rf \(venvURL.path)")
        }
        if fm.isExecutableFile(atPath: ffmpegPath.path) {
            detail("$ rm -f \(ffmpegPath.path)")
        }
        try fm.removeItem(at: systemRoot)
        detail("✓ Removed \(systemRoot.path)")
    }

    /// ffmpeg is required by mlx-whisper for audio decoding. Resolve any usable
    /// one: first our own managed copy, then anything already on PATH, then the
    /// common Homebrew locations. Setup only downloads when this comes back nil.
    static var ffmpegExecutable: URL? {
        let fm = FileManager.default

        if fm.isExecutableFile(atPath: ffmpegPath.path) {
            return ffmpegPath
        }

        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for directory in pathEnv.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("ffmpeg")
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }

        for fixed in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        where fm.isExecutableFile(atPath: fixed) {
            return URL(fileURLWithPath: fixed)
        }

        return nil
    }

    static var prerequisitesAvailable: Bool {
        installed && ffmpegExecutable != nil
    }

    static var systemPython: String? {
        let candidates = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: candidate)
            check.arguments = ["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"]
            do {
                try check.run()
                check.waitUntilExit()
                if check.terminationStatus == 0 { return candidate }
            } catch { continue }
        }
        return nil
    }

    /// Downloads ffmpeg, creates/installs the venv, then fetches the chosen
    /// Whisper model so the first dictation is instant. Call from a detached task.
    /// `progress` receives stage summaries; `detail` receives each command line.
    static func setup(
        model: String,
        progress: @escaping @Sendable (String) -> Void,
        detail: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default

        // 1. ffmpeg — download the prebuilt static binary if none is on PATH yet.
        if ffmpegExecutable == nil {
            progress("Downloading ffmpeg (~19 MB)…")
            try fm.createDirectory(at: ffmpegDir, withIntermediateDirectories: true)
            detail("$ mkdir -p \(ffmpegDir.path)")

            let archive = ffmpegDir.appendingPathComponent("ffmpeg-\(ffmpegArch).gz")
            detail("$ curl -fSL -o \(archive.path) \(ffmpegDownloadURL)")
            try await run("/usr/bin/curl", ["-fSL", "-o", archive.path, ffmpegDownloadURL], detail: detail)

            detail("$ gzip -df \(archive.path)")
            try await run("/usr/bin/gzip", ["-df", archive.path], detail: detail)

            let extracted = ffmpegDir.appendingPathComponent("ffmpeg-\(ffmpegArch)")
            detail("$ mv \(extracted.path) \(ffmpegPath.path)")
            try fm.removeItemIfExists(at: ffmpegPath)
            try fm.moveItem(at: extracted, to: ffmpegPath)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ffmpegPath.path)
            detail("$ chmod +x \(ffmpegPath.path)")
        }

        // 2. Python venv with the user's own interpreter, then mlx-whisper.
        guard let python = systemPython else {
            throw DictateError.pythonUnavailable
        }
        try fm.createDirectory(at: venvURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.isExecutableFile(atPath: venvPython.path) {
            progress("Creating Python environment…")
            detail("$ \(python) -m venv \(venvURL.path)")
            try await run(python, ["-m", "venv", venvURL.path], detail: detail)
        }
        progress("Installing MLX Whisper… (a few hundred MB)")
        detail("$ \(venvPython.path) -m pip install --upgrade pip")
        try await run(venvPython.path, ["-m", "pip", "install", "--quiet", "--upgrade", "pip"], detail: detail)
        detail("$ \(venvPython.path) -m pip install mlx-whisper")
        try await run(venvPython.path, ["-m", "pip", "install", "--quiet", "mlx-whisper"], detail: detail)

        // 3. Whisper model — fetch now so the first dictation starts instantly.
        if !isModelCached(model) {
            try await downloadModel(model, venvPython: venvPython.path, progress: progress, detail: detail)
        } else {
            detail("✓ \(displayName(for: model)) already cached")
        }
        progress("Done.")
    }

    // MARK: - Models

    /// Selectable Whisper variants (all MLX-converted, quantized).
    static var modelChoices: [(repo: String, display: String)] {
        [
            ("mlx-community/whisper-turbo", "Whisper Turbo — fast, recommended"),
            ("mlx-community/whisper-large-v3", "Whisper Large v3 — most accurate"),
            ("mlx-community/whisper-medium", "Whisper Medium — balanced"),
            ("mlx-community/whisper-small", "Whisper Small — light"),
        ]
    }

    static func displayName(for repo: String) -> String {
        modelChoices.first(where: { $0.repo == repo })?.display ?? repo
    }

    static func isModelCached(_ repo: String) -> Bool {
        let slug = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        let cache = homeDir.appendingPathComponent(".cache/huggingface/hub/\(slug)")
        return FileManager.default.fileExists(atPath: cache.path)
    }

    /// Snapshots the model into the shared HF cache (~/.cache/huggingface/hub).
    static func downloadModel(
        _ repo: String,
        venvPython: String,
        progress: @escaping @Sendable (String) -> Void,
        detail: @escaping @Sendable (String) -> Void
    ) async throws {
        let name = displayName(for: repo)
        guard !isModelCached(repo) else {
            detail("✓ \(name) already downloaded")
            return
        }
        progress("Downloading \(name)…")
        let script = "from huggingface_hub import logging, snapshot_download; logging.set_verbosity_error(); snapshot_download('\(repo)')"
        detail("$ \(venvPython) -c \"\(script)\"")
        try await run(venvPython, ["-c", script], detail: detail)
        progress("Installed.")
    }

    private static func run(
        _ executable: String,
        _ arguments: [String],
        detail: (@Sendable (String) -> Void)?
    ) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        detail?("→ exit \(process.terminationStatus)")
        guard process.terminationStatus == 0 else {
            throw DictateError.setupFailed(executable, process.terminationStatus)
        }
    }
}

extension FileManager {
    fileprivate func removeItemIfExists(at url: URL) throws {
        if fileExists(atPath: url.path) {
            try removeItem(at: url)
        }
    }
}

private func runMLXWhisper(audio: URL, outDir: URL, model: String) -> String? {
    guard FileManager.default.isExecutableFile(atPath: MLXWhisper.consoleScript.path) else {
        return nil
    }
    let process = Process()
    process.executableURL = MLXWhisper.consoleScript
    process.arguments = [
        audio.path,
        "--model", model,
        "--output-format", "txt",
        "--output-dir", outDir.path,
        "--verbose", "False",
    ]
    // First PATH entry is the downloaded static ffmpeg so mlx-whisper never needs Homebrew.
    var environment = ProcessInfo.processInfo.environment
    var paths: [String] = ["/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin"]
    if let ffmpeg = MLXWhisper.ffmpegExecutable {
        paths.insert(ffmpeg.deletingLastPathComponent().path, at: 0)
    }
    environment["PATH"] = paths.joined(separator: ":")
    process.environment = environment

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return nil
    }
    guard process.terminationStatus == 0 else { return nil }

    let transcriptFile = outDir.appendingPathComponent("record.txt")
    guard let data = try? Data(contentsOf: transcriptFile) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// Nonisolated factory for the recorder tap block (see DictationSession for why).
private func recorderTapHandler(_ recorder: WhisperSession.Recorder)
    -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { buffer, _ in recorder.write(buffer) }
}
