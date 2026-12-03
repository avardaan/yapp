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

    /// Sharing only queues events after it starts, keeps one installation ID across stop and
    /// start, discards unsent events on stop, and sends snake_case batches with the key.
    @MainActor
    func testSharingQueuesOnlyWhileOnAndKeepsInstallationID() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DiagnosticsSharingTests"))
        defaults.removePersistentDomain(forName: "DiagnosticsSharingTests")
        var sent: [URLRequest] = []
        let sharing = DiagnosticsSharing(defaults: defaults, ingestKey: "test-key") { sent.append($0); return 202 }
        let event = Diagnostics.Event(timestamp: Date(timeIntervalSince1970: 1), elapsedMS: 5, appSession: UUID().uuidString,
                                      dictation: nil, category: "Test", event: "test.event", severity: .normal, fields: ["chars": "3"])

        sharing.enqueue(event)
        XCTAssertTrue(sharing.queue.isEmpty)
        sharing.start()
        let id = try XCTUnwrap(sharing.installationID)
        sharing.enqueue(event)
        sharing.stop()
        XCTAssertTrue(sharing.queue.isEmpty)
        sharing.start()
        XCTAssertEqual(sharing.installationID, id)
        XCTAssertEqual(DiagnosticsSharing(defaults: defaults, ingestKey: "test-key").installationID, id)

        sharing.enqueue(event)
        sharing.flush()
        for _ in 0..<50 where sent.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-yapp-key"), "test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["installation_id"] as? String, id.uuidString)
        let uploaded = try XCTUnwrap((body["events"] as? [[String: Any]])?.first)
        XCTAssertEqual(uploaded["timestamp"] as? Int, 1000)
        XCTAssertNotNil(uploaded["app_session"])
        XCTAssertNotNil(uploaded["elapsed_ms"])
        for _ in 0..<50 where !sharing.queue.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(sharing.queue.isEmpty)
        sharing.stop()
    }
}
