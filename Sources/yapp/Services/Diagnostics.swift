import Foundation
import OSLog

/// One fixed, content-free event stream. Local only, unless the user turns on
/// Share Diagnostics, which uploads events recorded after that (see DiagnosticsSharing).
@MainActor
final class Diagnostics {
    static let shared = Diagnostics()
    enum Severity: String, Codable { case normal, error, fault }
    struct Event: Codable {
        let timestamp: Date
        let elapsedMS: Double
        let appSession: String
        let dictation: UUID?
        let category: String
        let event: String
        let severity: Severity
        let fields: [String: String]
    }
    private let started = ProcessInfo.processInfo.systemUptime
    private let appSession = UUID().uuidString
    private var loggers: [String: Logger] = [:]

    init(defaults: UserDefaults = .standard) {
        // Discard the obsolete verbosity preference from earlier local builds.
        defaults.removeObject(forKey: "diagnosticsMode")
    }

    /// Fields must be controlled metadata only: never user text, paths, or error descriptions.
    func record(_ event: String, category: String, dictation: UUID? = nil,
                severity: Severity = .normal, fields: [String: String] = [:]) {
        let entry = Event(timestamp: Date(), elapsedMS: Self.milliseconds(since: started),
                          appSession: appSession, dictation: dictation, category: category,
                          event: event, severity: severity, fields: fields)
        DiagnosticsSharing.shared.enqueue(entry)
        let logger = loggers[category] ?? Logger(subsystem: "com.zeroslop.yapp", category: category)
        loggers[category] = logger
        let metadata = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        let message = "\(event) app_session=\(appSession) dictation=\(dictation?.uuidString.lowercased() ?? "-") \(metadata)"
        switch severity {
        case .error: logger.error("\(message, privacy: .public)")
        case .fault: logger.fault("\(message, privacy: .public)")
        case .normal: logger.notice("\(message, privacy: .public)")
        }
    }

    static func milliseconds(since start: TimeInterval) -> Double {
        ((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded()
    }
}

extension UUID {
    /// RFC 9562 version 7: 48-bit Unix milliseconds then random bits, so IDs sort by time.
    static func v7(now: Date = Date()) -> UUID {
        var bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        let ms = UInt64(now.timeIntervalSince1970 * 1000)
        for i in 0..<6 { bytes[i] = UInt8(truncatingIfNeeded: ms >> (40 - 8 * i)) }
        bytes[6] = 0x70 | (bytes[6] & 0x0f)
        bytes[8] = 0x80 | (bytes[8] & 0x3f)
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
