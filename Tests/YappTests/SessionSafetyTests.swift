import XCTest
@testable import yapp

final class SessionSafetyTests: XCTestCase {
    @MainActor
    func testReleaseOrCancelBeforeReadyNeverStartsCapture() async throws {
        for interrupt in [{ (s: DictationSession) in s.shortcutReleased() }, { $0.cancelShortcut() }] {
            let session = DictationSession()
            session.shortcutPressed()
            interrupt(session)
            session.modelBecameReady()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(session.phase, .ready)
            XCTAssertFalse(session.waitingForModel)
            session.shutdown()
        }
    }

    @MainActor
    func testQuickTapDoesNotRecord() async throws {
        let session = DictationSession()
        session.phase = .ready
        session.shortcutPressed()
        session.shortcutReleased()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.phase, .ready)
        XCTAssertTrue(session.transcript.isEmpty)
        session.shutdown()
    }

    /// Without a focused text field (here: the test runner has no Accessibility access, so no field
    /// can be found), a press records nothing and the pill says what to do.
    @MainActor
    func testPressWithoutTextFieldIsRefused() async throws {
        let session = DictationSession()
        session.phase = .ready
        session.shortcutPressed()
        // The focus check can take its 250 ms query cap plus a retry; CI runners are slow.
        for _ in 0..<40 where session.refusals == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(session.phase, .ready)
        XCTAssertFalse(session.shortcutOwnsRecording)
        XCTAssertEqual(session.notice, DictationSession.noFieldNotice)
        XCTAssertEqual(session.refusals, 1)
        session.shortcutReleased()
        XCTAssertEqual(session.phase, .ready)
        session.shutdown()
    }
}
