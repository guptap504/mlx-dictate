import AppKit
import SwiftUI

/// Non-activating, borderless HUD. Keeps the frontmost app focused so ⌘V lands there.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    }
}

// MARK: - SwiftUI content

struct OverlayView: View {
    let model: DictationModel
    var onCommit: () -> Void
    var onCancel: () -> Void
    var onHeightChange: (CGFloat) -> Void

    private var statusDescription: String {
        switch model.phase {
        case .idle: return "MLX Dictate"
        case .preparing(let msg): return msg
        case .listening: return "Listening…  speak naturally"
        case .finalizing: return "Finishing transcription…"
        case .pasted: return "Pasted ✓  (2s to next dictation)"
        case .cancelled: return "Cancelled"
        case .failed(let msg): return msg
        }
    }

    private var indicator: some View {
        switch model.phase {
        case .listening:
            return AnyView(Circle().fill(.red.opacity(0.85)).frame(width: 9, height: 9))
        case .preparing:
            return AnyView(ProgressView().controlSize(.mini))
        case .pasted:
            return AnyView(Image(systemName: "checkmark.circle.fill").foregroundStyle(.green))
        case .failed:
            return AnyView(Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red))
        default:
            return AnyView(Circle().fill(.secondary).frame(width: 9, height: 9))
        }
    }

    private var transcriptLineCount: Int {
        let charsPerLine = 48
        let logicalLines = model.displayText.split(separator: "\n", omittingEmptySubsequences: false)
        let estimatedLines = logicalLines.reduce(0) { total, line in
            total + max(1, Int(ceil(Double(line.count) / Double(charsPerLine))))
        }
        return min(8, max(1, estimatedLines))
    }

    private var transcriptHeight: CGFloat {
        CGFloat(transcriptLineCount) * 18 + 2
    }

    private var panelHeight: CGFloat {
        max(112, 73 + transcriptHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                indicator
                    .frame(width: 12, height: 12)

                Text(statusDescription)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.78))

                Spacer(minLength: 8)

                LiveWaveform(level: model.audioLevel, isActive: model.isRecording)
                    .frame(width: 80, height: 22)

                Text(String(format: "%4.1fs", model.elapsedSeconds))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if let p = model.assetProgress, model.phase.assetPhase {
                ProgressView(value: p)
                    .progressViewStyle(.linear)
            } else {
                transcript
            }

            HStack(spacing: 7) {
                Text("⌃⌥D stop  ·  ⌃⌥X cancel")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Cancel", action: onCancel)
                    .disabled(!model.isRecording)
                Button("Done", action: onCommit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isFinalizing)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(width: 390, height: panelHeight, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .fixedSize(horizontal: false, vertical: false)
        .onChange(of: model.displayText, initial: true) { _, _ in
            onHeightChange(panelHeight)
        }
    }

    private var transcript: some View {
        ScrollView(.vertical) {
            Group {
                if model.displayText.isEmpty {
                    Text("Speak now…")
                        .foregroundStyle(.secondary)
                } else {
                    Text(transcriptAttributed)
                        .foregroundStyle(.primary)
                }
            }
            .font(.system(size: 13, weight: .regular))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: transcriptHeight, alignment: .topLeading)
        .textSelection(.enabled)
    }

    private var transcriptAttributed: AttributedString {
        var s = AttributedString(model.finalizedText)
        s.font = .system(size: 14, weight: .medium)
        s.foregroundColor = Color.primary
        if !model.volatileText.isEmpty {
            var v = AttributedString(" " + model.volatileText)
            v.font = .system(size: 14, weight: .regular)
            v.foregroundColor = Color.secondary
            s += v
        }
        return s
    }
}

private struct LiveWaveform: View {
    let level: Double
    let isActive: Bool

    private let profile = [0.35, 0.62, 0.46, 0.86, 0.58, 1.0, 0.7, 0.42, 0.78, 0.5, 0.9, 0.6, 0.38, 0.72, 0.52, 0.82]

    var body: some View {
        Canvas { context, size in
            let count = profile.count
            let gap: CGFloat = 2
            let width = max(1, (size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            let center = size.height / 2

            for index in 0..<count {
                let quiet = 0.2 + profile[index] * 0.12
                let voice = isActive ? level * profile[index] * 1.15 : 0
                let height = min(size.height, max(3, size.height * CGFloat(quiet + voice)))
                let x = CGFloat(index) * (width + gap)
                let rect = CGRect(
                    x: x,
                    y: center - height / 2,
                    width: width,
                    height: height
                )
                let color: Color = index.isMultiple(of: 2) ? .cyan : .mint
                context.fill(
                    Path(roundedRect: rect, cornerRadius: width / 2),
                    with: .color(color.opacity(isActive ? 0.9 : 0.35))
                )
            }
        }
        .animation(.easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }
}

private extension DictationModel.Phase {
    var assetPhase: Bool {
        switch self {
        case .preparing: return true
        default: return false
        }
    }
}
