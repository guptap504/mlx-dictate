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

/// Non-activating spinner HUD for Setup MLX Whisper…. A "Details" disclosure
/// expands a live monospaced log of the commands being run.
final class SetupProgressWindow: NSPanel {
    private let detailLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let detailsButton = NSButton()
    private let logTextView = NSTextView()
    private let logScroll = NSScrollView()

    private static let headerHeight: CGFloat = 48
    private static let expandedLogHeight: CGFloat = 230
    private var isExpanded = false

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: Self.headerHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        // statusBar level keeps the HUD above every regular and floating window.
        level = .statusBar
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        // The hudWindow material is dark — resolve all text colors against it.
        appearance = NSAppearance(named: .darkAqua)

        let hudTextColor = NSColor(white: 0.9, alpha: 1)

        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.textColor = hudTextColor

        spinner.style = .spinning
        spinner.controlSize = .regular

        detailsButton.title = "Details ▸"
        detailsButton.bezelStyle = .inline
        detailsButton.setButtonType(.momentaryPushIn)
        detailsButton.isBordered = false
        detailsButton.font = .systemFont(ofSize: 11)
        detailsButton.contentTintColor = NSColor(white: 0.8, alpha: 1)
        detailsButton.target = self
        detailsButton.action = #selector(toggleDetails)

        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        logTextView.textColor = hudTextColor
        logTextView.typingAttributes = [.font: logTextView.font!, .foregroundColor: hudTextColor]
        logTextView.backgroundColor = .clear
        logTextView.insertionPointColor = .white
        logTextView.textContainerInset = NSSize(width: 10, height: 8)
        logTextView.textContainer?.lineFragmentPadding = 0

        logScroll.documentView = logTextView
        logScroll.hasVerticalScroller = true
        logScroll.drawsBackground = true
        logScroll.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        logScroll.borderType = .noBorder
        logScroll.hasHorizontalScroller = false

        // Solid, always-visible backing surface with rounded corners.
        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        contentView = effectView

        for view in [spinner, detailLabel, detailsButton, logScroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            effectView.addSubview(view)
        }
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 14),
            spinner.centerYAnchor.constraint(equalTo: effectView.topAnchor, constant: Self.headerHeight / 2),
            spinner.widthAnchor.constraint(equalToConstant: 18),
            spinner.heightAnchor.constraint(equalToConstant: 18),

            detailLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 10),
            detailLabel.centerYAnchor.constraint(equalTo: spinner.centerYAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: detailsButton.leadingAnchor, constant: -8),

            detailsButton.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -10),
            detailsButton.centerYAnchor.constraint(equalTo: spinner.centerYAnchor),

            logScroll.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 10),
            logScroll.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -10),
            logScroll.topAnchor.constraint(equalTo: effectView.topAnchor, constant: Self.headerHeight),
            logScroll.heightAnchor.constraint(equalToConstant: Self.expandedLogHeight),
        ])
        logScroll.isHidden = true
    }

    func show(_ message: String) {
        detailLabel.stringValue = message
        logTextView.string = ""
        spinner.startAnimation(nil)
        center()
        orderFrontRegardless()
    }

    func setMessage(_ message: String) {
        detailLabel.stringValue = message
    }

    func appendDetail(_ line: String) {
        guard let storage = logTextView.textStorage else { return }
        guard !storage.string.contains("\(line)\n") else { return }
        let attributed = NSAttributedString(
            string: line + "\n",
            attributes: [
                .font: logTextView.font ?? .monospacedSystemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: NSColor(white: 0.9, alpha: 1),
            ]
        )
        storage.append(attributed)
        logTextView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
    }

    func hide() {
        spinner.stopAnimation(nil)
        orderOut(nil)
    }

    @objc private func toggleDetails() {
        isExpanded.toggle()
        detailsButton.title = isExpanded ? "Details ▾" : "Details ▸"
        logScroll.isHidden = !isExpanded
        let height = isExpanded
            ? Self.headerHeight + Self.expandedLogHeight
            : Self.headerHeight
        var frame = self.frame
        // Grow downward from the top edge.
        frame.origin.y += frame.height - height
        frame.size.height = height
        setFrame(frame, display: true, animate: true)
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
        case .pasted: return "Copied ✓  — press ⌘V to paste"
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
                Text("⌃⌥D stop  ·  ⌃⌥X cancel  ·  ⌘V paste")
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
