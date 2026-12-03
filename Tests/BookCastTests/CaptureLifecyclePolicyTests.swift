import XCTest
@testable import BookCast

/// Lifecycle decisions for capture that have no ScreenCaptureKit dependency.
final class CaptureIdlePolicyTests: XCTestCase {
    func testNotIdleWhileAViewerIsConnected() {
        let d = CaptureIdlePolicy.evaluate(captureWanted: true, viewers: 1, idleSince: 10, now: 1000)
        XCTAssertNil(d.idleSince, "a connected viewer resets the idle clock")
        XCTAssertFalse(d.stop)
    }

    func testNotIdleWhileCaptureIsStopped() {
        let d = CaptureIdlePolicy.evaluate(captureWanted: false, viewers: 0, idleSince: 10, now: 1000)
        XCTAssertNil(d.idleSince)
        XCTAssertFalse(d.stop)
    }

    func testViewerlessCaptureStartsTheIdleClock() {
        let d = CaptureIdlePolicy.evaluate(captureWanted: true, viewers: 0, idleSince: nil, now: 500)
        XCTAssertEqual(d.idleSince, 500)
        XCTAssertFalse(d.stop)
    }

    func testViewerlessCaptureStopsAfterTheLimit() {
        let start = 500.0
        let before = CaptureIdlePolicy.evaluate(captureWanted: true, viewers: 0, idleSince: start,
                                                now: start + CaptureIdlePolicy.idleStopSeconds - 1)
        XCTAssertEqual(before.idleSince, start)
        XCTAssertFalse(before.stop)

        let after = CaptureIdlePolicy.evaluate(captureWanted: true, viewers: 0, idleSince: start,
                                               now: start + CaptureIdlePolicy.idleStopSeconds)
        XCTAssertTrue(after.stop)
        XCTAssertNil(after.idleSince)
    }

    func testStreamConfigEqualityCoversEveryField() {
        var changed = StreamConfig()
        XCTAssertEqual(changed, StreamConfig())
        changed.codec = "hevc"
        XCTAssertNotEqual(changed, StreamConfig(), "an in-flight start must notice a codec change")
    }
}
