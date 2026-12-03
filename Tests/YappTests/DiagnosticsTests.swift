import XCTest
@testable import yapp

final class DiagnosticsTests: XCTestCase {
    /// Privacy contract: nothing is queued before sharing starts, Stop sends what was
    /// queued and nothing after, and the installation ID survives stop and start.
    @MainActor
    func testSharingSendsOnlyEventsRecordedWhileOn() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DiagnosticsSharingTests"))
        defaults.removePersistentDomain(forName: "DiagnosticsSharingTests")
        var sent: [[String: Any]] = []
        let sharing = DiagnosticsSharing(defaults: defaults, ingestKey: "key") {
            sent.append(try! JSONSerialization.jsonObject(with: $0.httpBody!) as! [String: Any]); return 202
        }
        func event(_ name: String) -> Diagnostics.Event {
            Diagnostics.Event(timestamp: Date(), elapsedMS: 0, appSession: UUID().uuidString, dictation: nil,
                              category: "Test", event: name, severity: .normal, fields: [:])
        }

        sharing.enqueue(event("before"))
        sharing.start()
        let id = try XCTUnwrap(sharing.installationID)
        sharing.enqueue(event("during"))
        sharing.stop()
        sharing.enqueue(event("after"))
        for _ in 0..<50 where sent.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }

        XCTAssertEqual(sent.flatMap { ($0["events"] as! [[String: Any]]).map { $0["event"] as! String } }, ["during"])
        XCTAssertEqual(sent.first?["installation_id"] as? String, id.uuidString)
        sharing.start()
        XCTAssertEqual(sharing.installationID, id)
        sharing.stop()
    }
}
