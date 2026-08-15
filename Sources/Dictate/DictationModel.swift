import Foundation
import Observation
import Speech

/// Main-actor observable state for the overlay + menu bar.
@MainActor
@Observable
final class DictationModel {
    enum Phase: Equatable {
        case idle
        case preparing(String)              // permissions / model asset install
        case listening
        case finalizing
        case pasted(String)
        case cancelled
        case failed(String)
    }

    var phase: Phase = .idle
    var finalizedText = ""
    var volatileText = ""
    var elapsedSeconds = 0.0
    var audioLevel = 0.0
    var assetProgress: Double?               // 0...1 while downloading the locale model

    var maxDuration: Double = 60
    var locale = Locale.current

    /// Seconds of quiet before auto-stop; 0 (default) disables auto-stop so the
    /// session only ends with ⌃⌥D (or the max-duration cap).
    private static let silenceTimeoutKey = "SilenceStopSeconds"
    var silenceTimeout: Double {
        get {
            guard UserDefaults.standard.object(forKey: Self.silenceTimeoutKey) != nil else { return 0 }
            return UserDefaults.standard.double(forKey: Self.silenceTimeoutKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.silenceTimeoutKey)
        }
    }

    // MARK: - Transcription engine

    enum TranscriptionEngine: String, CaseIterable {
        case appleSpeech = "appleSpeech"
        case mlxWhisper = "mlxWhisper"

        var displayName: String {
            switch self {
            case .appleSpeech: "Apple Speech (on-device)"
            case .mlxWhisper: "MLX Whisper (GPU)"
            }
        }
    }

    private static let engineKey = "TranscriptionEngine"
    private static let mlxModelKey = "MLXWhisperModel"

    var engine: TranscriptionEngine {
        get {
            let raw = UserDefaults.standard.string(forKey: Self.engineKey)
            return TranscriptionEngine(rawValue: raw ?? "") ?? .appleSpeech
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.engineKey)
        }
    }

    var mlxModel: String {
        get {
            UserDefaults.standard.string(forKey: Self.mlxModelKey) ?? "mlx-community/whisper-turbo"
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.mlxModelKey)
        }
    }

    private(set) var lastSpeechAt = CFAbsoluteTimeGetCurrent()
    private(set) var hasDetectedSpeech = false

    var displayText: String {
        let f = finalizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (f.isEmpty, v.isEmpty) {
        case (false, false): return f + " " + v
        case (false, true):  return f
        case (true, false):  return v
        case (true, true):   return ""
        }
    }

    var isRecording: Bool {
        if case .preparing = phase { return true }
        return phase == .listening
    }
    var isFinalizing: Bool { phase == .finalizing }

    // MARK: - Result accumulation (DictationTranscriber progressive preset)

    func append(result: DictationTranscriber.Result) {
        if result.isFinal {
            let seg = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            if !seg.isEmpty {
                finalizedText = finalizedText
                    + (finalizedText.isEmpty ? "" : " ")
                    + seg
            }
            volatileText = ""
        } else {
            volatileText = String(result.text.characters)
        }
    }

    func touchSpeech() {
        lastSpeechAt = CFAbsoluteTimeGetCurrent()
        hasDetectedSpeech = true
    }
    func touchSilence() { /* detection loop drives timer evaluation */ }

    /// Pushes rolling live-preview text (MLX sliding-window mode).
    func updateLivePreview(finalized: String, volatile: String) {
        finalizedText = finalized.trimmingCharacters(in: .whitespacesAndNewlines)
        volatileText = volatile.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func updateAudioLevel(_ rawLevel: Float) {
        let floor: Double = 0.002
        let ceiling: Double = 0.04
        let normalized = min(max((Double(rawLevel) - floor) / (ceiling - floor), 0), 1)
        audioLevel = audioLevel * 0.62 + normalized * 0.38
    }

    func reset() {
        phase = .idle
        finalizedText = ""
        volatileText = ""
        elapsedSeconds = 0
        audioLevel = 0
        assetProgress = nil
        lastSpeechAt = CFAbsoluteTimeGetCurrent()
        hasDetectedSpeech = false
    }

    func elapsedTick() { elapsedSeconds += 0.25 }
}
