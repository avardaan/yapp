import XCTest
@testable import yapp

final class DiagnosticsTests: XCTestCase {
    /// Copy covers a contiguous window: app events between and after the latest N
    /// dictations are kept; everything up to the end of dictation N+1 is dropped.
    @MainActor
    func testRecentCopyKeepsContiguousWindowOfLatestDictations() throws {
        let diagnostics = Diagnostics(capacity: 100)
        let ids = (0..<4).map { _ in UUID.v7() }
        diagnostics.record("app.before", category: "Test")
        for (n, id) in ids.enumerated() {
            diagnostics.record("dictation.started", category: "Test", dictation: id)
            diagnostics.record("dictation.completed", category: "Test", dictation: id)
            diagnostics.record("app.after.\(n)", category: "Test")
        }
        let lines = try XCTUnwrap(String(data: diagnostics.recentData(dictations: 2), encoding: .utf8))
            .split(separator: "\n").dropFirst()
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])["event"] as? String }
        XCTAssertEqual(lines, ["app.after.1", "dictation.started", "dictation.completed", "app.after.2",
                               "dictation.started", "dictation.completed", "app.after.3"])
        let all = try XCTUnwrap(String(data: diagnostics.recentData(dictations: 10), encoding: .utf8)).split(separator: "\n")
        XCTAssertEqual(all.count, 1 + diagnostics.events.count)
    }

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
