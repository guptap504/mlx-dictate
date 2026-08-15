import AppKit
@preconcurrency import ApplicationServices
import AVFoundation
import Carbon
import Speech
import SwiftUI

/// Heatsink for the menu bar, global hotkey, overlay panel, and paste delivery.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let shared = AppDelegate()

    private let model = DictationModel()
    private var session: (any DictationSessionLike)?
    private var statusItem: NSStatusItem!
    private var panel: OverlayPanel!
    private var inFlight = false

    private var hotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var escMonitor: Any?
    private var setupProgressWindow: SetupProgressWindow?

    // MARK: - Application lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installStatusItem()
        installGlobalHotKey()
        installEscMonitor()
        updateStatusUI()

        let args = ProcessInfo.processInfo.arguments
        let isSelfTest = args.contains("--selftest")
        if isSelfTest {
            let i = args.firstIndex(of: "--selftest")!
            let secs = (i + 1 < args.count) ? (Double(args[i + 1]) ?? 4) : 4
            Task { @MainActor [weak self] in self?.runSelfTest(seconds: secs) }
        } else {
            requestStartupPermissions()
        }
    }

    // MARK: - Startup permissions

    /// Surface every TCC prompt up front instead of during first dictation.
    private func requestStartupPermissions() {
        // TCC calls these completions on a background thread — route through
        // nonisolated handlers so region-based isolation can't mark them
        // @MainActor (that mis-inference crashes the reply callback).
        AVCaptureDevice.requestAccess(for: .audio, completionHandler: Self.micPermissionHandler)
        SFSpeechRecognizer.requestAuthorization(Self.speechPermissionHandler)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.6))
            guard let self, !AXIsProcessTrusted() else { return }
            guard !UserDefaults.standard.bool(forKey: Self.accessibilityPromptKey) else { return }
            self.promptAccessibility()
        }
    }

    private static let accessibilityPromptKey = "DidShowAccessibilityPrompt"

    private nonisolated static func micPermissionHandler(_ granted: Bool) {
        if !granted {
            NSLog("[mlx-dictate] microphone permission denied")
        }
    }

    private nonisolated static func speechPermissionHandler(_ status: SFSpeechRecognizerAuthorizationStatus) {
        if status == .denied || status == .restricted {
            NSLog("[mlx-dictate] speech recognition permission: %d", status.rawValue)
        }
    }

    private func promptAccessibility() {
        UserDefaults.standard.set(true, forKey: Self.accessibilityPromptKey)
        let alert = NSAlert()
        alert.messageText = "MLX Dictate needs Accessibility permission"
        alert.informativeText =
            "Automatic pasting sends ⌘V into the focused app while you look at it. "
            + "Grant Accessibility in System Settings to enable it."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Later")
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openAccessibilitySettings()
        }
    }

    /// Headless pipeline test: record mic → SpeechAnalyzer → finalize → log transcript.
    /// Runs the exact session code path; prints progress to stderr so it can be run
    /// directly from a terminal: `MLXDictate --selftest 4`
    private func runSelfTest(seconds: Double) {
        model.autoPaste = false
        NSLog("[mlx-dictate] selftest: recording for %.1fs — speak now", seconds)
        presentOverlay()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let s = try await DictationSession.start(model: model) { text in
                    if text.isEmpty {
                        NSLog("[mlx-dictate] selftest: no speech captured")
                    } else {
                        NSLog("[mlx-dictate] selftest transcript: %@", text)
                    }
                }
                self.session = s
                try await Task.sleep(for: .seconds(seconds))
                NSLog("[mlx-dictate] selftest: finalizing…")
                s.finish(commit: true)
            } catch {
                NSLog("[mlx-dictate] selftest failed: %@", String(describing: error))
            }

            let deadline = seconds + 4
            DispatchQueue.main.asyncAfter(deadline: .now() + deadline) {
                NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let cancelHotKeyRef { UnregisterEventHotKey(cancelHotKeyRef) }
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: - Status item + menu

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.behavior = [.removalAllowed, .terminationOnRemoval]
        item.menu = buildMenu()
        statusItem = item
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let toggle = NSMenuItem(title: "Start Dictation  ⌃⌥D", action: #selector(toggleAction), keyEquivalent: "")
        toggle.target = self
        toggle.tag = 10
        menu.addItem(toggle)

        let cancel = NSMenuItem(title: "Cancel  ⌃⌥X  (or Esc)", action: #selector(cancelAction), keyEquivalent: "")
        cancel.target = self
        cancel.tag = 11
        menu.addItem(cancel)

        menu.addItem(.separator())

        let autoPaste = NSMenuItem(title: "Auto-paste after dictation", action: #selector(autoPasteAction), keyEquivalent: "")
        autoPaste.target = self
        autoPaste.tag = 12
        menu.addItem(autoPaste)

        let copyLast = NSMenuItem(title: "Copy Last Transcript", action: #selector(copyLastAction), keyEquivalent: "")
        copyLast.target = self
        copyLast.tag = 13
        menu.addItem(copyLast)

        menu.addItem(.separator())

        let engineHeader = NSMenuItem(title: "Transcription Engine", action: nil, keyEquivalent: "")
        engineHeader.isEnabled = false
        menu.addItem(engineHeader)

        let appleEngine = NSMenuItem(
            title: DictationModel.TranscriptionEngine.appleSpeech.displayName,
            action: #selector(useAppleSpeechEngine),
            keyEquivalent: ""
        )
        appleEngine.target = self
        appleEngine.tag = 20
        menu.addItem(appleEngine)

        let mlxEngine = NSMenuItem(
            title: DictationModel.TranscriptionEngine.mlxWhisper.displayName,
            action: #selector(useMLXWhisperEngine),
            keyEquivalent: ""
        )
        mlxEngine.target = self
        mlxEngine.tag = 21
        menu.addItem(mlxEngine)

        let setupMlx = NSMenuItem(title: "Setup MLX Whisper…", action: #selector(setupMlxWhisper), keyEquivalent: "")
        setupMlx.target = self
        setupMlx.tag = 22
        menu.addItem(setupMlx)

        menu.addItem(.separator())

        let perms = NSMenuItem(title: "Permissions…", action: nil, keyEquivalent: "")
        let permSub = NSMenu()
        let mic = NSMenuItem(title: "Microphone", action: #selector(openMicrophoneSettings), keyEquivalent: "")
        mic.target = self
        permSub.addItem(mic)
        let ax = NSMenuItem(title: "Accessibility (auto-paste)", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        ax.target = self
        permSub.addItem(ax)
        perms.submenu = permSub
        menu.addItem(perms)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit MLX Dictate", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    private func updateStatusUI() {
        guard let statusItem else { return }
        let sym = model.isRecording ? "waveform" : "mic.fill"
        let image = NSImage(systemSymbolName: sym, accessibilityDescription: "MLX Dictate")
        image?.isTemplate = true
        statusItem.button?.image = image

        if let toggle = statusItem.menu?.item(withTag: 10) {
            toggle.title = model.isRecording ? "Stop & Paste  ⌃⌥D" : "Start Dictation  ⌃⌥D"
        }
        if let cancel = statusItem.menu?.item(withTag: 11) {
            cancel.isEnabled = model.isRecording
        }
        if let autoPaste = statusItem.menu?.item(withTag: 12) {
            autoPaste.state = model.autoPaste ? .on : .off
        }
        if let appleItem = statusItem.menu?.item(withTag: 20) {
            appleItem.state = model.engine == .appleSpeech ? .on : .off
        }
        if let mlxItem = statusItem.menu?.item(withTag: 21) {
            mlxItem.state = model.engine == .mlxWhisper ? .on : .off
            let ready = MLXWhisper.prerequisitesAvailable
            mlxItem.isEnabled = ready
            mlxItem.title = ready
                ? DictationModel.TranscriptionEngine.mlxWhisper.displayName
                : "MLX Whisper (GPU) — setup required"
        }
    }

    @objc private func useAppleSpeechEngine() {
        model.engine = .appleSpeech
        updateStatusUI()
    }
    @objc private func useMLXWhisperEngine() {
        guard MLXWhisper.prerequisitesAvailable else {
            setupMlxWhisper()
            return
        }
        model.engine = .mlxWhisper
        updateStatusUI()
    }

    @objc private func setupMlxWhisper() {
        presentAlert(
            title: "Set up MLX Whisper?",
            message: "One-time setup. It downloads ffmpeg (~19 MB), creates a private Python environment, and installs mlx-whisper (a few hundred MB). The Whisper model (~1.6 GB) downloads on your first dictation. No command line needed.",
            buttons: ["Set Up", "Cancel"]
        ) { [weak self] go in
            guard go else { return }
            self?.runMlxWhisperSetup()
        }
    }

    private func runMlxWhisperSetup() {
        let progressWindow = SetupProgressWindow()
        progressWindow.show("Starting…")
        setupProgressWindow = progressWindow

        Task.detached(priority: .userInitiated) { [weak self] in
            let app = self
            do {
                try await MLXWhisper.setup(
                    progress: { message in
                        Task { @MainActor in app?.updateSetupProgress(message) }
                    },
                    detail: { line in
                        Task { @MainActor in app?.setupProgressWindow?.appendDetail(line) }
                    }
                )
                await MainActor.run {
                    app?.finishMlxSetup(success: true, message: nil)
                }
            } catch {
                await MainActor.run {
                    app?.finishMlxSetup(success: false, message: error.localizedDescription)
                }
            }
        }
    }

    private func updateSetupProgress(_ message: String) {
        setupProgressWindow?.setMessage(message)
    }

    private func finishMlxSetup(success: Bool, message: String?) {
        setupProgressWindow?.hide()
        setupProgressWindow = nil
        updateStatusUI()
        if success {
            presentAlert(
                title: "MLX Whisper is ready",
                message: "Choose the MLX Whisper engine in the menu and dictate. The model downloads on first use.",
                completion: { _ in }
            )
        } else {
            presentAlert(
                title: "MLX Whisper setup failed",
                message: message ?? "Unknown error.",
                completion: { _ in }
            )
        }
    }

    private func presentAlert(
        title: String,
        message: String,
        buttons: [String] = ["OK"],
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for (index, button) in buttons.enumerated() {
            alert.addButton(withTitle: button)
            if index > 0 {
                alert.buttons[index].keyEquivalent = "\u{1B}"   // Esc = cancel
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        let first = alert.runModal() == .alertFirstButtonReturn
        completion(first)
    }

    @objc private func toggleAction() { toggleDictation() }
    @objc private func cancelAction() { cancelDictation() }
    @objc private func autoPasteAction() {
        model.autoPaste.toggle()
        if let item = statusItem.menu?.item(withTag: 12) { item.state = model.autoPaste ? .on : .off }
    }
    @objc private func copyLastAction() {
        let text = model.displayText
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
    @objc private func openMicrophoneSettings() {
        openSettingsPane("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }
    @objc private func openAccessibilitySettings() {
        openSettingsPane("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
    private func openSettingsPane(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    // MARK: - Global hotkey (Carbon, zero permission)

    private func installGlobalHotKey() {
        let signature: OSType = 0x44564F43   // "DOVC"
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var pressedID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &pressedID
                )
                guard status == noErr else { return status }
                let keyID = pressedID.id
                DispatchQueue.main.async {
                    if keyID == 1 {
                        AppDelegate.shared.toggleDictation()
                    } else if keyID == 2 {
                        AppDelegate.shared.cancelDictation()
                    }
                }
                return noErr
            },
            1,
            &spec,
            nil,
            nil
        )
        let modifiers: UInt32 = UInt32(controlKey) | UInt32(optionKey)
        let toggleStatus = RegisterEventHotKey(
            UInt32(Carbon.kVK_ANSI_D),
            modifiers,
            EventHotKeyID(signature: signature, id: 1),
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        let cancelStatus = RegisterEventHotKey(
            UInt32(Carbon.kVK_ANSI_X),
            modifiers,
            EventHotKeyID(signature: signature, id: 2),
            GetApplicationEventTarget(),
            0,
            &cancelHotKeyRef
        )
        if toggleStatus != noErr { NSLog("[mlx-dictate] toggle hotkey registration failed: %d", toggleStatus) }
        if cancelStatus != noErr { NSLog("[mlx-dictate] cancel hotkey registration failed: %d", cancelStatus) }
    }

    private func installEscMonitor() {
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, self.model.isRecording else { return }
            self.cancelDictation()
        }
    }

    // MARK: - Dictation flow

    func toggleDictation() {
        guard !inFlight else { return }
        if session != nil, model.isRecording {
            session?.finish(commit: true)          // second press = stop & paste
            return
        }
        if model.isFinalizing { return }
        startDictation()
    }

    private func startDictation() {
        guard session == nil, !inFlight else { return }
        inFlight = true
        presentOverlay()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if model.engine == .mlxWhisper {
                    guard MLXWhisper.prerequisitesAvailable else {
                        self.inFlight = false
                        self.model.phase = .failed(
                            "MLX Whisper isn't ready — run Setup MLX Whisper… from the menu bar first."
                        )
                        self.presentOverlay()
                        self.updateStatusUI()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                            MainActor.assumeIsolated {
                                self.dismissOverlay()
                                self.model.reset()
                                self.updateStatusUI()
                            }
                        }
                        return
                    }
                    self.session = try await WhisperSession.start(model: model) { [weak self] text in
                        self?.sessionDidFinish(text: text)
                    }
                } else {
                    self.session = try await DictationSession.start(model: model) { [weak self] text in
                        self?.sessionDidFinish(text: text)
                    }
                }
                self.inFlight = false
                self.updateStatusUI()
            } catch {
                self.inFlight = false
                self.dismissOverlay(delay: 1.6)
                self.updateStatusUI()
            }
        }
    }

    private func cancelDictation() {
        guard let session, model.isRecording else { return }
        session.finish(commit: false)
    }

    /// Single completion point for both silence-stop and hotkey-stop.
    func sessionDidFinish(text: String) {
        inFlight = false
        if text.isEmpty {
            dismissOverlay()
            session = nil
            model.reset()
            updateStatusUI()
            return
        }
        commitAndSettle(text: text)
    }

    private func commitAndSettle(text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)

        if model.autoPaste {
            if AXIsProcessTrusted() {
                postCommandV()
                model.phase = .pasted(text)
            } else {
                requestAccessibilityPermission()
                model.phase = .pasted("Copied — enable Accessibility for auto-paste.")
            }
        } else {
            model.phase = .pasted(text)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.dismissOverlay()
                self.session = nil
                self.model.reset()
                self.updateStatusUI()
            }
        }
    }

    private func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)   // 'v'
        down?.flags = .maskCommand
        down?.post(tap: .cgSessionEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        up?.flags = .maskCommand
        up?.post(tap: .cgSessionEventTap)
    }

    private func requestAccessibilityPermission() {
        let k = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([k: true] as CFDictionary)
    }

    // MARK: - Overlay

    private func presentOverlay() {
        if panel == nil {
            panel = OverlayPanel(
                contentRect: .init(origin: .zero, size: .init(width: 390, height: 112))
            )
            panel.contentView = NSHostingView(
                rootView: OverlayView(
                    model: model,
                    onCommit: { [weak self] in self?.toggleDictation() },
                    onCancel: { [weak self] in self?.cancelDictation() },
                    onHeightChange: { [weak self] height in self?.resizeOverlay(to: height) }
                )
            )
        }
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(
                x: vf.midX - size.width / 2,
                y: vf.maxY - size.height - 24
            ))
        }
        panel.orderFrontRegardless()
    }

    private func resizeOverlay(to height: CGFloat) {
        guard let panel else { return }
        var frame = panel.frame
        frame.origin.y += frame.height - height
        frame.size.height = height
        panel.setFrame(frame, display: true, animate: false)
    }

    private func dismissOverlay(delay: Double = 0) {
        guard delay > 0 else {
            panel?.orderOut(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.panel?.orderOut(nil) }
        }
    }
}
