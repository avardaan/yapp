import AppKit
import AVFoundation
import OSLog

@MainActor
final class DictationSession: ObservableObject {
    static let shared = DictationSession()
    enum Phase { case loading, ready, requestingPermission, recording, transcribing, failed }
    private var activeDictation: UUID?
    private var dictationStarted: TimeInterval = 0
    private var captureStarted: TimeInterval?
    private var captureMS: Double = 0
    private var processingStarted: TimeInterval?
    @Published var phase: Phase = .loading {
        didSet { if oldValue != phase { Diagnostics.shared.record("phase.changed", category: "Dictation", dictation: activeDictation, fields: ["phase": String(describing: phase)]) } }
    }
    @Published var status = "Loading English model…"
    @Published var transcript = ""
    @Published var inputLevel: Double = 0
    @Published private(set) var waitingForModel = false
    /// Brief failure message for the activity pill. The transcript itself is never kept.
    @Published private(set) var notice: String?
    private var noticeTask: Task<Void, Never>?
    private var meterTimer: Timer?
    /// The default bundled model, or Live Dictation's streaming model. Only one is in memory.
    private enum Engine { case standard(FileTranscriber), live(LiveTranscriber) }
    private var engine: Engine?
    private var liveCapture: LiveCapture?
    /// Live Dictation: words forming while the shortcut is held. Never logged or kept.
    @Published private(set) var livePreview = ""
    /// Behind Features.experimentalModels: with the flag off this is always false and nothing
    /// of Live Dictation runs. The saved preference is kept for when the flag is on.
    @Published private(set) var liveDictation = Features.experimentalModels && UserDefaults.standard.bool(forKey: "liveDictation")
    /// Download or load progress while switching models, shown in the menu.
    @Published private(set) var modelActivity: String?
    private var recorder: AVAudioRecorder?
    private var audioURL: URL?
    private var initialized = false
    private var permissionRequest = UUID()
    @Published private(set) var shortcutOwnsRecording = false
    private var pendingShortcut: Task<Void, Never>?
    private var insertionTarget: TextInsertion.Target?
    private var tutorialID: UUID?

    func shortcutPressed() {
        guard (phase == .ready || phase == .loading), !shortcutOwnsRecording else {
            Diagnostics.shared.record("shortcut.ignored", category: "Shortcut", fields: ["reason": shortcutOwnsRecording ? "already_held" : String(describing: phase)])
            return
        }
        activeDictation = UUID.v7()
        dictationStarted = ProcessInfo.processInfo.systemUptime
        captureMS = 0; captureStarted = nil; processingStarted = nil
        trace("dictation.started")
        shortcutOwnsRecording = true
        tutorialID = FirstLaunchGuide.shared.practiceID
        insertionTarget = tutorialID == nil ? TextInsertion.captureTarget() : nil
        trace("target.captured", fields: insertionTarget?.fields ?? ["target_app": tutorialID == nil ? "none" : "tutorial"])
        if phase == .loading {
            waitingForModel = true
            trace("dictation.waiting_for_model")
            return
        }
        scheduleShortcutStart()
    }

    private func scheduleShortcutStart() {
        // Keep capture out of keyboard callbacks and allow a release to cancel startup.
        pendingShortcut = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard let self, self.shortcutOwnsRecording, self.phase == .ready else { return }
            self.start()
            self.waitingForModel = false
        }
    }

    func shortcutReleased() {
        guard shortcutOwnsRecording else { return }
        pendingShortcut?.cancel(); pendingShortcut = nil
        shortcutOwnsRecording = false
        waitingForModel = false
        if phase == .requestingPermission { cancelRecording() }
        else if phase == .recording { Task { await stop() } }
        else { finish("cancelled_before_capture") }
    }

    func cancelShortcut() {
        guard shortcutOwnsRecording else { return }
        pendingShortcut?.cancel(); pendingShortcut = nil
        shortcutOwnsRecording = false
        waitingForModel = false
        cancelRecording()
    }

    func prepare() async {
        guard !initialized else { return }
        initialized = true
        let loadStarted = ProcessInfo.processInfo.systemUptime
        Diagnostics.shared.record("model.loading", category: "Model")
        do {
            // Live Dictation stays on across launches, but never downloads at launch.
            if liveDictation && !LiveTranscriber.isDownloaded { setLiveDictationPreference(false) }
            engine = try await loadEngine(live: liveDictation)
            Diagnostics.shared.record("model.ready", category: "Model", fields: ["duration_ms": String(Diagnostics.milliseconds(since: loadStarted)), "model": modelName])
            modelBecameReady()
            if let index = CommandLine.arguments.firstIndex(of: "--smoke-audio"), CommandLine.arguments.count > index + 1,
               case .standard(let transcriber) = engine {
                let text = try await transcriber.transcribe(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                try text.write(toFile: "/tmp/yapp-smoke-result.txt", atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        } catch {
            Diagnostics.shared.record("model.failed", category: "Model", severity: .error, fields: ["duration_ms": String(Diagnostics.milliseconds(since: loadStarted)), "error_code": String((error as NSError).code)])
            fail(error)
        }
    }

    private var modelName: String {
        switch engine {
        case .standard(let transcriber): return transcriber.modelName
        case .live: return LiveTranscriber.modelName
        case nil: return "none"
        }
    }

    private func loadEngine(live: Bool) async throws -> Engine {
        if live { return .live(try await LiveTranscriber.load()) }
        // Parakeet only behind the flag, and only if its files are present; otherwise Whisper.
        if Features.experimentalModels, ParakeetTranscriber.location != nil {
            do { return .standard(try await ParakeetTranscriber.load()) }
            catch { Diagnostics.shared.record("model.fallback", category: "Model", severity: .error, fields: ["model": ParakeetTranscriber.modelName, "error_code": String((error as NSError).code)]) }
        }
        return .standard(try await Transcriber.load())
    }

    private func setLiveDictationPreference(_ on: Bool) {
        liveDictation = on
        UserDefaults.standard.set(on, forKey: "liveDictation")
    }

    /// Unloads the current model, downloads Live Dictation's model the first time, and loads
    /// the other one, as one step with one message and percentage. A hold during the switch
    /// waits for the new model, as at launch. On failure, yapp goes back to the default model.
    func setLiveDictation(_ on: Bool) {
        guard Features.experimentalModels, on != liveDictation, phase == .ready || phase == .failed, modelActivity == nil else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let title = on ? "Preparing Live Dictation" : "Preparing dictation"
        let downloading = on && !LiveTranscriber.isDownloaded
        Diagnostics.shared.record("model.switching", category: "Model", fields: ["live": String(on), "download": String(downloading)])
        engine = nil
        phase = .loading
        status = "\(title)…"
        // Download fills 0–90%; loading has no progress of its own, so it eases toward 99%.
        var percent = 0
        func report(_ value: Int) {
            percent = max(percent, min(99, value))
            modelActivity = "\(title)… \(percent)%"
        }
        report(0)
        let easing = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                let floor = downloading ? 0 : percent
                if !downloading || percent >= 90 { report(floor + max(1, (99 - floor) / 12)) }
            }
        }
        Task {
            do {
                let next: Engine
                if downloading {
                    next = .live(try await LiveTranscriber.downloadAndLoad { fraction in
                        Task { @MainActor [weak self] in
                            guard self?.modelActivity != nil else { return }
                            report(Int(fraction * 90))
                        }
                    })
                } else {
                    next = try await loadEngine(live: on)
                }
                engine = next
                setLiveDictationPreference(on)
                Diagnostics.shared.record("model.ready", category: "Model", fields: ["duration_ms": String(Diagnostics.milliseconds(since: started)), "model": modelName])
            } catch {
                Diagnostics.shared.record("model.switch_failed", category: "Model", severity: .error, fields: ["live": String(on), "error_code": String((error as NSError).code)])
                setLiveDictationPreference(false)
                engine = try? await loadEngine(live: false)
            }
            easing.cancel()
            modelActivity = nil
            if !liveDictation && on { show(notice: "Couldn't turn on Live Dictation") }
            if engine == nil { fail(NSError(domain: "yapp", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not load a speech model."])) }
            else { modelBecameReady() }
        }
    }

    /// A pending hold may continue only while it is still owned by the shortcut.
    func modelBecameReady() {
        phase = .ready
        status = "Ready · English · On-device"
        if waitingForModel && shortcutOwnsRecording { scheduleShortcutStart() }
    }

    func start() {
        guard phase == .ready else { return }
        if !shortcutOwnsRecording { insertionTarget = TextInsertion.captureTarget() }
        permissionRequest = UUID()
        let request = permissionRequest
        phase = .requestingPermission
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            beginRecording()
            return
        }
        status = "Checking microphone access…"
        // Use the callback API directly: the SDK-generated async Bool bridge
        // crashed in CheckedContinuation.resume on this Mac after TCC replied.
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .requestingPermission, self.permissionRequest == request else { return }
                guard granted else {
                    self.finish("microphone_denied", severity: .error)
                    self.phase = .ready
                    self.status = "Allow microphone access in System Settings → Privacy & Security → Microphone."
                    return
                }
                self.beginRecording()
            }
        }
    }

    private func beginRecording() {
        guard phase == .requestingPermission else { return }
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("yapp-\(UUID().uuidString).wav")
            audioURL = url
            if case .live(let transcriber) = engine {
                try beginLiveRecording(to: url, with: transcriber)
                return
            }
            let capture = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            capture.isMeteringEnabled = true
            guard capture.record() else { throw NSError(domain: "yapp", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not start the microphone."]) }
            recorder = capture
            captureStarted = ProcessInfo.processInfo.systemUptime
            trace("capture.started")
            meterTimer?.invalidate()
            meterTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let recorder = self.recorder else { return }
                    recorder.updateMeters()
                    self.inputLevel = min(1, max(0, (Double(recorder.averagePower(forChannel: 0)) + 55) / 50))
                }
            }
            clearNotice()
            phase = .recording
            status = "Recording · Release shortcut to finish"
        } catch {
            finish("capture_failed", severity: .error, error: error)
            cleanup(); phase = .ready; status = error.localizedDescription
        }
    }

    private func beginLiveRecording(to url: URL, with transcriber: LiveTranscriber) throws {
        livePreview = ""
        let capture = LiveCapture()
        liveCapture = capture
        captureStarted = ProcessInfo.processInfo.systemUptime
        Task {
            await transcriber.begin()
            // A quick tap can end recording before the microphone starts; don't start it late.
            guard self.liveCapture === capture else { return }
            do {
                try capture.start(writingTo: url, into: transcriber,
                                  level: { level in Task { @MainActor [weak self] in self?.inputLevel = level } },
                                  partial: { text in Task { @MainActor [weak self] in
                                      guard self?.phase == .recording else { return }
                                      self?.livePreview = DictationText.clean(text)
                                  } })
                trace("capture.started", fields: ["mode": "live"])
            } catch {
                finish("capture_failed", severity: .error, error: error)
                cleanup(); phase = .ready; status = error.localizedDescription
            }
        }
        clearNotice()
        phase = .recording
        status = "Recording · Release shortcut to finish"
    }

    func stop() async {
        guard phase == .recording, let url = audioURL, let engine else { return }
        meterTimer?.invalidate(); meterTimer = nil; inputLevel = 0
        recorder?.stop()
        recorder = nil
        let liveCapture = self.liveCapture
        self.liveCapture = nil
        await liveCapture?.stop()
        if let stats = liveCapture?.stats {
            trace("live.capture", fields: ["format": stats.format, "buffers": String(stats.buffers),
                                           "failures": String(stats.failures), "first_error": stats.firstError,
                                           "preview_chars": String(livePreview.count)])
        }
        livePreview = ""
        if let captureStarted { captureMS = Diagnostics.milliseconds(since: captureStarted) }
        captureStarted = nil
        trace("capture.stopped")
        processingStarted = ProcessInfo.processInfo.systemUptime
        phase = .transcribing
        status = "Transcribing on your Mac…"
        defer { cleanup() }
        do {
            let hasActivity = try await Task.detached(priority: .userInitiated) {
                try AudioActivityCheck.hasActivity(at: url)
            }.value
            guard hasActivity else {
                finish("silence_rejected")
                transcript = ""
                phase = .ready
                status = "No speech detected"
                return
            }
            trace("transcription.started")
            let transcriptionStarted = ProcessInfo.processInfo.systemUptime
            let raw: String
            switch engine {
            case .standard(let transcriber): raw = try await transcriber.transcribe(url)
            case .live(let transcriber): raw = try await transcriber.finish()
            }
            transcript = DictationText.clean(raw)
            // Shape only, never words: lengths and whether the model repeated itself.
            trace("transcription.completed", fields: [
                "duration_ms": String(Diagnostics.milliseconds(since: transcriptionStarted)),
                "raw_chars": String(raw.count), "chars": String(transcript.count),
                "words": String(transcript.split(whereSeparator: \.isWhitespace).count),
                "repeated": String(DictationText.repeatsItself(transcript))
            ])
            guard !transcript.isEmpty else {
                finish("empty_or_annotation_rejected")
                phase = .ready
                status = "No speech detected"
                return
            }
            if let tutorialID {
                let delivered = FirstLaunchGuide.shared.receivePracticeText(transcript, for: tutorialID)
                finish(delivered ? "tutorial_displayed" : "tutorial_closed")
                transcript = ""
                phase = .ready
                status = "Ready · English · On-device"
                return
            }
            trace("insertion.started")
            let insertionStatus = await TextInsertion.insert(transcript, into: insertionTarget, dictation: activeDictation)
            finish(insertionStatus == nil ? "paste_sent" : "insertion_skipped")
            if insertionStatus != nil { show(notice: "Couldn't insert") }
            phase = .ready
            status = insertionStatus ?? "Ready · English · On-device"
        } catch {
            finish("processing_failed", severity: .error, error: error)
            phase = .ready; status = error.localizedDescription
            show(notice: "Couldn't transcribe")
        }
    }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript, forType: .string)
    }
    func cancelRecording() {
        guard phase == .recording || phase == .requestingPermission else {
            finish("cancelled_before_capture"); return
        }
        if let captureStarted { captureMS = Diagnostics.milliseconds(since: captureStarted) }
        finish("cancelled")
        permissionRequest = UUID()
        cleanup()
        phase = .ready
        status = "Recording discarded"
    }

    func cancelTutorial(id: UUID) {
        guard tutorialID == id else { return }
        // Processing can finish locally, but its invalidated tutorial token prevents delivery.
        if phase != .transcribing { cancelShortcut() }
        transcript = ""
    }

    func retryLoading() {
        guard phase == .failed else { return }
        initialized = false
        phase = .loading
        status = "Loading English model…"
        Task { await prepare() }
    }

    func shutdown() {
        pendingShortcut?.cancel()
        waitingForModel = false
        shortcutOwnsRecording = false
        if let captureStarted { captureMS = Diagnostics.milliseconds(since: captureStarted) }
        finish("app_terminated")
        cleanup()
        if engine != nil {
            engine = nil
            Diagnostics.shared.record("model.reference_released", category: "Model")
        }
    }

    private func show(notice text: String) {
        noticeTask?.cancel()
        notice = text
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    private func clearNotice() {
        noticeTask?.cancel()
        notice = nil
    }

    private func trace(_ event: String, fields: [String: String] = [:]) {
        Diagnostics.shared.record(event, category: "Dictation", dictation: activeDictation, fields: fields)
    }

    private func finish(_ outcome: String, severity: Diagnostics.Severity = .normal, error: Error? = nil) {
        guard let id = activeDictation else { return }
        var fields = ["outcome": outcome,
                      "duration_ms": String(Diagnostics.milliseconds(since: dictationStarted)),
                      "capture_ms": String(captureMS)]
        if let processingStarted { fields["processing_ms"] = String(Diagnostics.milliseconds(since: processingStarted)) }
        if let error { fields["error_code"] = String((error as NSError).code) }
        Diagnostics.shared.record("dictation.completed", category: "Dictation", dictation: id, severity: severity, fields: fields)
        activeDictation = nil
    }

    private func cleanup() {
        meterTimer?.invalidate(); meterTimer = nil; inputLevel = 0
        recorder?.stop(); recorder = nil
        if let liveCapture { self.liveCapture = nil; Task { await liveCapture.stop() } }
        livePreview = ""
        if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
        audioURL = nil
        insertionTarget = nil
        tutorialID = nil
    }
    private func fail(_ error: Error) {
        waitingForModel = false
        shortcutOwnsRecording = false
        finish("model_failed", severity: .error, error: error)
        phase = .failed; status = error.localizedDescription
    }
}
