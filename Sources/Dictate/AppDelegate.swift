import AppKit
import AVFoundation
import Carbon
import Speech
import SwiftUI

/// Heatsink for the menu bar, global hotkey, overlay panel, and clipboard delivery.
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
    /// Copying to the clipboard needs no permission — only Microphone and Speech
    /// Recognition are required.
    private func requestStartupPermissions() {
        // TCC calls these completions on a background thread — route through
        // nonisolated handlers so region-based isolation can't mark them
        // @MainActor (that mis-inference crashes the reply callback).
        AVCaptureDevice.requestAccess(for: .audio, completionHandler: Self.micPermissionHandler)
        SFSpeechRecognizer.requestAuthorization(Self.speechPermissionHandler)
    }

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

    /// Headless pipeline test: record mic → SpeechAnalyzer → finalize → log transcript.
    /// Runs the exact session code path; prints progress to stderr so it can be run
    /// directly from a terminal: `MLXDictate --selftest 4`
    private func runSelfTest(seconds: Double) {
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

        let removeMlx = NSMenuItem(title: "Remove MLX Whisper…", action: #selector(removeMlxWhisper), keyEquivalent: "")
        removeMlx.target = self
        removeMlx.tag = 23
        menu.addItem(removeMlx)

        let modelMenu = NSMenuItem(title: "Whisper Model", action: nil, keyEquivalent: "")
        let modelSub = NSMenu()
        for (index, choice) in MLXWhisper.modelChoices.enumerated() {
            let item = NSMenuItem(title: choice.display, action: #selector(selectWhisperModel(_:)), keyEquivalent: "")
            item.target = self
            item.tag = 30 + index
            item.representedObject = choice.repo
            modelSub.addItem(item)
        }
        modelMenu.submenu = modelSub
        modelMenu.tag = 29
        menu.addItem(modelMenu)

        let silenceMenu = NSMenuItem(title: "Auto-stop After Silence", action: nil, keyEquivalent: "")
        let silenceSub = NSMenu()
        let silenceChoices: [(String, Double)] = [
            ("Off — stop only with ⌃⌥D", 0),
            ("3 seconds", 3),
            ("5 seconds", 5),
            ("10 seconds", 10),
            ("15 seconds", 15),
        ]
        for (index, choice) in silenceChoices.enumerated() {
            let item = NSMenuItem(title: choice.0, action: #selector(setSilenceStop(_:)), keyEquivalent: "")
            item.target = self
            item.tag = 50 + index
            item.representedObject = choice.1
            silenceSub.addItem(item)
        }
        silenceMenu.submenu = silenceSub
        silenceMenu.tag = 49
        menu.addItem(silenceMenu)

        menu.addItem(.separator())

        let perms = NSMenuItem(title: "Permissions…", action: nil, keyEquivalent: "")
        let permSub = NSMenu()
        let mic = NSMenuItem(title: "Microphone", action: #selector(openMicrophoneSettings), keyEquivalent: "")
        mic.target = self
        permSub.addItem(mic)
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
            toggle.title = model.isRecording ? "Stop  ⌃⌥D  (copies to clipboard)" : "Start Dictation  ⌃⌥D"
        }
        if let cancel = statusItem.menu?.item(withTag: 11) {
            cancel.isEnabled = model.isRecording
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
        // Setup is only meaningful when the runtime isn't installed yet.
        if let setupItem = statusItem.menu?.item(withTag: 22) {
            setupItem.isHidden = MLXWhisper.prerequisitesAvailable
        }
        // And removing only makes sense when the app actually installed something.
        if let removeItem = statusItem.menu?.item(withTag: 23) {
            removeItem.isHidden = !MLXWhisper.hasManagedArtifacts
        }
        // Model picker is always available so the choice can be made before Setup.
        if let modelMenu = statusItem.menu?.item(withTag: 29) {
            modelMenu.isHidden = false
            for (index, choice) in MLXWhisper.modelChoices.enumerated() {
                if let item = modelMenu.submenu?.item(withTag: 30 + index) {
                    item.state = model.mlxModel == choice.repo ? .on : .off
                }
            }
        }
        if let silenceMenu = statusItem.menu?.item(withTag: 49) {
            for (index, choice) in [(0.0 as Double), 3, 5, 10, 15].enumerated() {
                if let item = silenceMenu.submenu?.item(withTag: 50 + index) {
                    item.state = model.silenceTimeout == choice ? .on : .off
                }
            }
        }
    }

    @objc private func setSilenceStop(_ sender: NSMenuItem) {
        model.silenceTimeout = (sender.representedObject as? Double) ?? 5
        updateStatusUI()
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

    @objc private func selectWhisperModel(_ sender: NSMenuItem) {
        guard let repo = sender.representedObject as? String else { return }
        if model.mlxModel == repo { return }
        // Persist the choice first so Setup uses it when not yet installed.
        model.mlxModel = repo

        guard MLXWhisper.installed else {
            updateStatusUI()
            return
        }
        if !MLXWhisper.isModelCached(repo) {
            runModelDownload(repo) { [weak self] in
                self?.updateStatusUI()
            }
        } else {
            updateStatusUI()
        }
    }

    @objc private func setupMlxWhisper() {
        let modelName = MLXWhisper.displayName(for: model.mlxModel)
        presentAlert(
            title: "Set up MLX Whisper?",
            message: "One-time setup. It downloads ffmpeg (~19 MB), creates a private Python environment, installs mlx-whisper (a few hundred MB), then downloads your selected model:\n\n  • \(modelName)\n\nso your first dictation starts instantly. You can change the model any time via Menu → Whisper Model. No command line needed.",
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

        let modelName = model.mlxModel
        Task.detached(priority: .userInitiated) { [weak self] in
            let app = self
            do {
                try await MLXWhisper.setup(
                    model: modelName,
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

    /// Downloads the selected Whisper model with the Setup HUD, then runs `then`.
    private func runModelDownload(_ repo: String, then completion: @escaping @MainActor () -> Void) {
        guard MLXWhisper.installed else { return }
        let progressWindow = SetupProgressWindow()
        progressWindow.show("Preparing…")
        setupProgressWindow = progressWindow

        Task.detached(priority: .userInitiated) { [weak self] in
            let app = self
            do {
                try await MLXWhisper.downloadModel(
                    repo,
                    venvPython: MLXWhisper.venvPython.path,
                    progress: { message in
                        Task { @MainActor in app?.updateSetupProgress(message) }
                    },
                    detail: { line in
                        Task { @MainActor in app?.setupProgressWindow?.appendDetail(line) }
                    }
                )
                await MainActor.run {
                    app?.setupProgressWindow?.hide()
                    app?.setupProgressWindow = nil
                    completion()
                }
            } catch {
                await MainActor.run {
                    app?.setupProgressWindow?.hide()
                    app?.setupProgressWindow = nil
                    app?.presentAlert(
                        title: "Model download failed",
                        message: error.localizedDescription,
                        completion: { _ in }
                    )
                }
            }
        }
    }

    @objc private func removeMlxWhisper() {
        presentAlert(
            title: "Remove MLX Whisper?",
            message: "This deletes ~/.mlx-dictate — the private Python environment and the ffmpeg downloaded by the app. ffmpeg you have elsewhere on PATH and the Whisper model cache are kept. Apple Speech stays the default engine.",
            buttons: ["Remove", "Cancel"]
        ) { [weak self] go in
            guard go else { return }
            self?.runMlxWhisperRemoval()
        }
    }

    private func runMlxWhisperRemoval() {
        let progressWindow = SetupProgressWindow()
        progressWindow.show("Removing…")
        setupProgressWindow = progressWindow

        Task.detached(priority: .userInitiated) { [weak self] in
            let app = self
            do {
                try MLXWhisper.removeAll { line in
                    Task { @MainActor in app?.setupProgressWindow?.appendDetail(line) }
                }
                await MainActor.run {
                    app?.setupProgressWindow?.hide()
                    app?.setupProgressWindow = nil
                    app?.model.engine = .appleSpeech
                    app?.updateStatusUI()
                    app?.presentAlert(
                        title: "MLX Whisper removed",
                        message: "The MLX Whisper runtime was deleted. Apple Speech remains active.",
                        completion: { _ in }
                    )
                }
            } catch {
                await MainActor.run {
                    app?.setupProgressWindow?.hide()
                    app?.setupProgressWindow = nil
                    app?.presentAlert(
                        title: "Could not remove MLX Whisper",
                        message: error.localizedDescription,
                        completion: { _ in }
                    )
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
                    // Model first — dictation never stalls on a download.
                    if !MLXWhisper.isModelCached(model.mlxModel) {
                        self.inFlight = false
                        self.updateStatusUI()
                        self.runModelDownload(model.mlxModel) { [weak self] in
                            self?.toggleDictation()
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

    /// Dictation always resolves to a clipboard copy — no paste, so no
    /// Accessibility permission is needed (writing the pasteboard is permission-free).
    private func commitAndSettle(text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        model.phase = .pasted(text)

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
