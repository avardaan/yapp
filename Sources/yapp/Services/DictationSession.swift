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
    /// The default bundled model, or Live Captions's streaming model. Only one is in memory.
    private enum Engine { case standard(FileTranscriber), live(LiveTranscriber) }
    private var engine: Engine?
    private var liveCapture: LiveCapture?
    /// Live Captions: words forming while the shortcut is held. Never logged or kept.
    @Published private(set) var livePreview = ""
    /// Behind the liveCaptions feature: with it off this is always false and nothing
    /// of Live Captions runs. The saved preference is kept for when the flag is on.
    @Published private(set) var liveCaptions = Features.isOn(.liveCaptions) && UserDefaults.standard.bool(forKey: "liveCaptions")
    /// Download or load progress while switching models, shown in the menu.
    @Published private(set) var modelActivity: String?
    private var recorder: AVAudioRecorder?
    private var audioURL: URL?
    private var initialized = false
    private var permissionRequest = UUID()
    @Published private(set) var shortcutOwnsRecording = false
    private var pendingShortcut: Task<Void, Never>?
    private var insertionTarget: TextInsertion.Target?
    /// True when dictation started with Sonoscope in front: the result is shown there, not pasted.
    private var intoSonoscope = false
    private var tutorialID: UUID?

    /// Counts presses made while a model is being prepared; the pill hops on each.
    @Published private(set) var nudges = 0
    /// Counts presses refused because no text field has focus; the pill shakes "no" on each.
    @Published private(set) var refusals = 0
    static let noFieldNotice = "Click into a text field first"

    func shortcutPressed() {
        // While "Preparing… N%" is showing, dictation isn't available yet: don't start or queue
        // one, just shake the pill so it's clear why.
        if modelActivity != nil {
            nudges += 1
            Diagnostics.shared.record("shortcut.ignored", category: "Shortcut", fields: ["reason": "preparing"])
            return
        }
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
        // Out of the keyboard callback: find the field first, and only then record. A release
        // meanwhile cancels this task.
        pendingShortcut = Task { [weak self] in await self?.startIfFieldFocused() }
    }

    /// Dictation only starts with a text field to paste into, the same check in every app.
    /// Without one the pill shakes and says what to do, and nothing is recorded.
    private func startIfFieldFocused() async {
        let blocked = await captureInsertionTarget()
        guard !Task.isCancelled, shortcutOwnsRecording else { return }
        if let blocked {
            shortcutOwnsRecording = false
            finish("no_text_field", fields: ["reason": blocked])
            show(notice: Self.noFieldNotice)
            // Shake once the message pill is on screen (at once if it already is).
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                self?.refusals += 1
            }
            return
        }
        if phase == .loading {
            waitingForModel = true
            trace("dictation.waiting_for_model")
            return
        }
        guard phase == .ready else { return }
        start()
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

    /// Loads the default model, downloading it first if needed. `showProgress` shows the
    /// "Preparing Dictation… N%" pill even when no download is needed (onboarding).
    func prepare(showProgress: Bool = false) async {
        guard !initialized else { return }
        initialized = true
        let loadStarted = ProcessInfo.processInfo.systemUptime
        Diagnostics.shared.record("model.loading", category: "Model")
        do {
            // Live Captions stays on across launches, but its model only downloads on request.
            // (--smoke-live, for testing only, lets the smoke check download it.)
            let smokeLive = Features.isOn(.liveCaptions) && CommandLine.arguments.contains("--smoke-live")
            if smokeLive { liveCaptions = true }
            else if liveCaptions && ModelStore.shared.location(of: ModelStore.catalog.defaults.liveCaptions) == nil { setLiveCaptionsPreference(false) }
            engine = try await loadEngine(live: liveCaptions, title: "Preparing Dictation", alwaysShowProgress: showProgress)
            recordModelReady(since: loadStarted)
            modelBecameReady()
            if let index = CommandLine.arguments.firstIndex(of: "--smoke-audio"), CommandLine.arguments.count > index + 1 {
                let audio = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                let text: String
                switch engine {
                case .standard(let transcriber): text = try await transcriber.transcribe(audio)
                case .live(let transcriber): text = try await transcriber.transcribe(file: audio)
                case nil: text = ""
                }
                try text.write(toFile: "/tmp/yapp-smoke-result.txt", atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        } catch {
            Diagnostics.shared.record("model.failed", category: "Model", severity: .error, fields: ["duration_ms": String(Diagnostics.milliseconds(since: loadStarted)), "error_code": String((error as NSError).code), "error_domain": (error as NSError).domain])
            show(notice: "Couldn't prepare dictation")
            fail(error)
            if CommandLine.arguments.contains("--smoke-audio") { NSApp.terminate(nil) }
        }
    }

    /// Which model and version are in use, and where it came from, for diagnostics.
    private var modelInUse = (id: "none", version: "none", source: "none") {
        didSet { currentModel = modelInUse.id }
    }
    /// The model loaded now, for Sonoscope.
    @Published private(set) var currentModel = "none"
    /// The last transcript, shown in Sonoscope. Memory only; cleared when its window closes.
    @Published var scopeTranscript = ""

    /// Which file model dictation uses: the catalog default, or Sonoscope's choice when its model
    /// selector is on.
    var dictationModelID: String {
        if Features.isOn(.sonoscope), let chosen = UserDefaults.standard.string(forKey: "dictationModel"),
           ModelStore.entry(chosen) != nil { return chosen }
        return ModelStore.catalog.defaults.dictation
    }

    /// Sonoscope's model selector: switches the dictation model as one "Preparing… N%" step.
    func setDictationModel(_ id: String) {
        guard Features.isOn(.sonoscope), id != dictationModelID,
              phase == .ready || phase == .failed, modelActivity == nil else { return }
        UserDefaults.standard.set(id, forKey: "dictationModel")
        guard !liveCaptions else { return }   // Applies when Live Captions is off.
        let started = ProcessInfo.processInfo.systemUptime
        Diagnostics.shared.record("model.switching", category: "Model", fields: ["model": id])
        engine = nil
        phase = .loading
        status = "Preparing Dictation…"
        Task {
            do {
                engine = try await loadEngine(live: false, title: "Preparing Dictation", alwaysShowProgress: true)
                recordModelReady(since: started)
                modelBecameReady()
            } catch {
                Diagnostics.shared.record("model.switch_failed", category: "Model", severity: .error, fields: ["model": id, "error_code": String((error as NSError).code)])
                show(notice: "Couldn't prepare dictation")
                fail(error)
            }
        }
    }

    private func recordModelReady(since started: TimeInterval) {
        Diagnostics.shared.record("model.ready", category: "Model", fields: [
            "duration_ms": String(Diagnostics.milliseconds(since: started)),
            "model": modelInUse.id, "model_version": modelInUse.version, "model_source": modelInUse.source
        ])
    }

    /// Ready to load: the model's folder, downloading it first if needed.
    private func modelFolder(_ id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let started = ProcessInfo.processInfo.systemUptime
        let location: ModelStore.Location
        if let ready = ModelStore.shared.location(of: id) {
            location = ready
        } else {
            Diagnostics.shared.record("model.download_started", category: "Model", fields: ["model": id])
            do { location = try await ModelStore.shared.install(id, progress: progress) }
            catch {
                Diagnostics.shared.record("model.download_failed", category: "Model", severity: .error, fields: [
                    "model": id, "duration_ms": String(Diagnostics.milliseconds(since: started)),
                    "error_code": String((error as NSError).code), "error_domain": (error as NSError).domain])
                throw error
            }
            Diagnostics.shared.record("model.downloaded", category: "Model", fields: [
                "model": id, "model_version": location.version, "duration_ms": String(Diagnostics.milliseconds(since: started))])
        }
        modelInUse = (id, location.version, location.source)
        return location.url
    }

    /// One user-facing step, "<title>… N%" with the spinning logo: downloading fills 0–90%, and
    /// loading, which has no progress of its own, eases toward 99%. Shown only when a download is
    /// needed, or always when the user asked for the change.
    private func loadEngine(live: Bool, title: String, alwaysShowProgress: Bool) async throws -> Engine {
        // Which model each role uses is set in Resources/models.json ("defaults").
        let id = live ? ModelStore.catalog.defaults.liveCaptions : dictationModelID
        return try await loadEngine(id: id, live: live, title: title, alwaysShowProgress: alwaysShowProgress)
    }

    private func loadEngine(id: String, live: Bool, title: String, alwaysShowProgress: Bool) async throws -> Engine {
        let downloading = ModelStore.shared.location(of: id) == nil
        guard downloading || alwaysShowProgress else { return try await load(id, live: live) { _ in } }
        var percent = 0
        var finished = false
        // Progress callbacks and the easing timer can arrive after loading ends; ignore them then,
        // or the pill would be left showing "Preparing… 99%".
        func report(_ value: Int) {
            guard !finished else { return }
            percent = max(percent, min(99, value))
            modelActivity = "\(title)… \(percent)%"
        }
        report(0)
        let easing = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                if !downloading || percent >= 90 { report(percent + max(1, (99 - percent) / 12)) }
            }
        }
        defer { finished = true; easing.cancel(); modelActivity = nil }
        return try await load(id, live: live) { fraction in
            Task { @MainActor in if downloading { report(Int(fraction * 90)) } }
        }
    }

    /// `live`: Live Captions streams through the model while recording; otherwise every model,
    /// streaming ones included, transcribes the finished recording.
    private func load(_ id: String, live: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> Engine {
        // Don't download a model this Mac can't run.
        if ModelStore.entry(id)?.engine == "fluidaudio-lfm3-audio", !LFM3Transcriber.isSupported {
            throw LFM3TranscriberError.unsupportedSystem
        }
        let folder = try await modelFolder(id, progress: progress)
        do {
            let entry = ModelStore.entry(id)
            switch entry?.engine {
            case "fluidaudio-nemotron-streaming":
                let transcriber = try await LiveTranscriber.load(from: folder)
                return live ? .live(transcriber) : .standard(transcriber)
            case "fluidaudio-parakeet": return .standard(try await ParakeetTranscriber.load(id, variant: entry?.variant, from: folder))
            case "fluidaudio-lfm3-audio": return .standard(try await LFM3Transcriber.load(id, from: folder))
            default: throw ModelStore.StoreError.unknownModel(id)
            }
        } catch {
            // A downloaded model that won't load is discarded, so the next attempt downloads it again
            // (not when the failure was something else, like too little disk for a first load).
            if modelInUse.source == "downloaded", !LFM3Transcriber.isLowDisk(error) { await ModelStore.shared.discard(id) }
            throw error
        }
    }

    private func setLiveCaptionsPreference(_ on: Bool) {
        liveCaptions = on
        UserDefaults.standard.set(on, forKey: "liveCaptions")
    }

    /// Unloads the current model, downloads Live Captions's model the first time, and loads
    /// the other one, as one "Preparing…" step. A hold during the switch waits for the new
    /// model, as at launch. On failure, yapp goes back to the default model.
    func setLiveCaptions(_ on: Bool) {
        guard Features.isOn(.liveCaptions), on != liveCaptions, phase == .ready || phase == .failed, modelActivity == nil else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let title = on ? "Preparing Live Captions" : "Preparing Dictation"
        Diagnostics.shared.record("model.switching", category: "Model", fields: ["live": String(on)])
        engine = nil
        phase = .loading
        status = "\(title)…"
        Task {
            do {
                engine = try await loadEngine(live: on, title: title, alwaysShowProgress: true)
                setLiveCaptionsPreference(on)
                recordModelReady(since: started)
            } catch {
                Diagnostics.shared.record("model.switch_failed", category: "Model", severity: .error, fields: ["live": String(on), "error_code": String((error as NSError).code)])
                setLiveCaptionsPreference(false)
                engine = try? await loadEngine(live: false, title: "Preparing Dictation", alwaysShowProgress: false)
                if engine != nil { recordModelReady(since: started) }
            }
            if !liveCaptions && on { show(notice: "Couldn't turn on Live Captions") }
            if engine == nil { fail(NSError(domain: "yapp", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not load a speech model."])) }
            else { modelBecameReady() }
        }
    }

    /// A pending hold may continue only while it is still owned by the shortcut.
    func modelBecameReady() {
        warmUpRecorder()
        phase = .ready
        status = "Ready · English · On-device"
        if waitingForModel && shortcutOwnsRecording { scheduleShortcutStart() }
    }

    func start() {
        guard phase == .ready else { return }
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
                AudioScope.shared.dictationStarted()
                return
            }
            // Start the microphone first: anything said before it runs is lost.
            let capture = try AVAudioRecorder(url: url, settings: Self.recordingSettings)
            capture.isMeteringEnabled = true
            guard capture.record() else { throw NSError(domain: "yapp", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not start the microphone."]) }
            recorder = capture
            captureStarted = ProcessInfo.processInfo.systemUptime
            trace("capture.started")
            AudioScope.shared.dictationStarted()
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

    /// Remembers the field dictation will paste into, or returns why there is none. The tutorial's
    /// practice box and Sonoscope show the text themselves, so they need no field.
    private func captureInsertionTarget() async -> String? {
        insertionTarget = nil
        intoSonoscope = false
        if tutorialID != nil {
            trace("target.captured", fields: ["target_app": "tutorial"])
            return nil
        }
        var focus = TextInsertion.focusedField()
        if case .none = focus, TextInsertion.frontmostAppJustExposed {
            // An app asked a moment ago to build its accessibility tree may not report its field yet.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return nil }
            focus = TextInsertion.focusedField()
        }
        switch focus {
        case .field(let target):
            insertionTarget = target
            trace("target.captured", fields: target.fields)
            return nil
        case .none(let reason, let app, let role):
            if reason == "yapp_frontmost", AudioScope.shared.isWatching {
                intoSonoscope = true
                trace("target.captured", fields: ["target_app": "sonoscope"])
                return nil
            }
            trace("target.missing", fields: ["reason": reason, "target_app": app, "target_role": role])
            return reason
        }
    }

    /// The first recorder an app session sets up takes ~80 ms longer (Core Audio's one-time setup).
    /// Pay that once when the model is ready instead of at the start of the first dictation.
    /// Preparing doesn't turn the microphone on, and the empty file is removed at once.
    private var recorderWarmedUp = false
    private func warmUpRecorder() {
        guard !recorderWarmedUp, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        recorderWarmedUp = true
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yapp-warmup-\(UUID().uuidString).wav")
        if let recorder = try? AVAudioRecorder(url: url, settings: Self.recordingSettings) { _ = recorder.prepareToRecord() }
        try? FileManager.default.removeItem(at: url)
    }

    private static let recordingSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
    ]

    func stop() async {
        guard phase == .recording, let url = audioURL, let engine else { return }
        meterTimer?.invalidate(); meterTimer = nil; inputLevel = 0
        recorder?.stop()
        recorder = nil
        AudioScope.shared.dictationEnded()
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
            // Sonoscope shows it; kept in memory only, and only while its window is open.
            if AudioScope.shared.isWatching { scopeTranscript = transcript }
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
            if intoSonoscope {
                finish("sonoscope_displayed")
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

    private func finish(_ outcome: String, severity: Diagnostics.Severity = .normal, error: Error? = nil,
                        fields extra: [String: String] = [:]) {
        guard let id = activeDictation else { return }
        var fields = extra.merging(["outcome": outcome]) { $1 }
        fields["duration_ms"] = String(Diagnostics.milliseconds(since: dictationStarted))
        fields["capture_ms"] = String(captureMS)
        if let processingStarted { fields["processing_ms"] = String(Diagnostics.milliseconds(since: processingStarted)) }
        if let error { fields["error_code"] = String((error as NSError).code) }
        Diagnostics.shared.record("dictation.completed", category: "Dictation", dictation: id, severity: severity, fields: fields)
        activeDictation = nil
    }

    private func cleanup() {
        meterTimer?.invalidate(); meterTimer = nil; inputLevel = 0
        recorder?.stop(); recorder = nil
        AudioScope.shared.dictationEnded()
        if let liveCapture { self.liveCapture = nil; Task { await liveCapture.stop() } }
        livePreview = ""
        if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
        audioURL = nil
        insertionTarget = nil
        intoSonoscope = false
        tutorialID = nil
    }
    private func fail(_ error: Error) {
        waitingForModel = false
        shortcutOwnsRecording = false
        finish("model_failed", severity: .error, error: error)
        phase = .failed; status = error.localizedDescription
    }
}
