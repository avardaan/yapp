import Foundation

/// Opt-in upload of the diagnostics event stream to the yapp-diagnostics Worker.
/// Off by default. When on, only events recorded after enabling are queued, then sent
/// in batches. Stopping sends what is already queued, then stops. Events carry the same
/// controlled metadata as local diagnostics: never audio, transcripts, or clipboard text.
@MainActor
final class DiagnosticsSharing: ObservableObject {
    static let shared = DiagnosticsSharing()

    static let endpoint = URL(string: "https://yapp-diagnostics.yappbyzeroslop.workers.dev/v1/events")!
    static let batchSize = 50
    static let flushInterval: TimeInterval = 30
    static let queueCapacity = 500

    @Published private(set) var isOn: Bool
    /// Anonymous ID for this installation, created the first time sharing is turned on and
    /// kept across launches, updates, and turning sharing off and on.
    @Published private(set) var installationID: UUID?

    /// The ingest key is injected into Info.plist by the release script, never committed.
    /// Builds without it (local development) cannot share.
    let ingestKey: String?
    var isAvailable: Bool { ingestKey != nil }

    private let defaults: UserDefaults
    private let send: (URLRequest) async -> Int?
    private(set) var queue: [Diagnostics.Event] = []
    private var timer: Timer?
    private var uploading = false

    private enum Key {
        static let on = "diagnosticsSharingOn"
        static let installationID = "diagnosticsInstallationID"
    }

    init(defaults: UserDefaults = .standard,
         ingestKey: String? = Bundle.main.object(forInfoDictionaryKey: "YappDiagnosticsKey") as? String,
         send: @escaping (URLRequest) async -> Int? = DiagnosticsSharing.post) {
        self.defaults = defaults
        self.ingestKey = ingestKey.flatMap { $0.isEmpty ? nil : $0 }
        self.send = send
        let savedID = defaults.string(forKey: Key.installationID).flatMap(UUID.init(uuidString:))
        installationID = savedID
        isOn = self.ingestKey != nil && defaults.bool(forKey: Key.on) && savedID != nil
        if isOn { startTimer() }
    }

    func start() {
        guard isAvailable, !isOn else { return }
        if installationID == nil {
            let id = UUID()
            defaults.set(id.uuidString, forKey: Key.installationID)
            installationID = id
        }
        defaults.set(true, forKey: Key.on)
        isOn = true
        startTimer()
    }

    /// Sends everything already queued (one attempt, no retries), then stops. Events
    /// recorded after this point are not queued.
    func stop() {
        guard isOn else { return }
        defaults.set(false, forKey: Key.on)
        isOn = false
        timer?.invalidate()
        timer = nil
        let pending = queue
        queue.removeAll()
        guard let installationID, let ingestKey else { return }
        let requests = stride(from: 0, to: pending.count, by: Self.batchSize).compactMap {
            try? Self.request(batch: Array(pending[$0..<min($0 + Self.batchSize, pending.count)]),
                              installationID: installationID, key: ingestKey)
        }
        let send = self.send
        Task { for request in requests { _ = await send(request) } }
    }

    /// Called by `Diagnostics.record` for every event; ignored unless sharing is on.
    func enqueue(_ event: Diagnostics.Event) {
        guard isOn else { return }
        if queue.count == Self.queueCapacity { queue.removeFirst() }
        queue.append(event)
        if queue.count >= Self.batchSize { flush() }
    }

    func flush() {
        guard isOn, !uploading, !queue.isEmpty, let installationID, let ingestKey else { return }
        let batch = Array(queue.prefix(Self.batchSize))
        guard let request = try? Self.request(batch: batch, installationID: installationID, key: ingestKey) else {
            queue.removeFirst(batch.count)
            return
        }
        uploading = true
        Task {
            let status = await send(request)
            uploading = false
            // Sent, or rejected for good (bad shape, key, size): drop the batch. Rate limits,
            // server errors, and network failures keep it for the next attempt.
            let retry = status == nil || status == 429 || (500...599).contains(status!)
            if !retry, isOn, queue.count >= batch.count { queue.removeFirst(batch.count) }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.flushInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.flush() }
        }
    }

    struct Batch: Encodable {
        let installationID: UUID
        let appVersion, build, os: String
        let events: [Upload]
        enum CodingKeys: String, CodingKey {
            case installationID = "installation_id", appVersion = "app_version", build, os, events
        }
    }

    struct Upload: Encodable {
        let timestamp: Int64
        let elapsedMS: Double
        let appSession: String
        let dictation: UUID?
        let category, event: String
        let severity: Diagnostics.Severity
        let fields: [String: String]
        enum CodingKeys: String, CodingKey {
            case timestamp, elapsedMS = "elapsed_ms", appSession = "app_session", dictation, category, event, severity, fields
        }
    }

    static func request(batch: [Diagnostics.Event], installationID: UUID, key: String) throws -> URLRequest {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let body = Batch(
            installationID: installationID,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "unknown",
            build: info["CFBundleVersion"] as? String ?? "unknown",
            os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            events: batch.map {
                Upload(timestamp: Int64($0.timestamp.timeIntervalSince1970 * 1000), elapsedMS: $0.elapsedMS,
                       appSession: $0.appSession, dictation: $0.dictation, category: $0.category,
                       event: $0.event, severity: $0.severity, fields: $0.fields)
            })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-yapp-key")
        request.httpBody = try encoder.encode(body)
        return request
    }

    /// Ephemeral session: no cookies, cache, or credentials persisted.
    nonisolated static func post(_ request: URLRequest) async -> Int? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}
