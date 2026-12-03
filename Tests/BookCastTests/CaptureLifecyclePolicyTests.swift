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

final class CaptureRecoveryPolicyTests: XCTestCase {
    func testRetryDelaysBackOffExponentiallyUpToTheCap() {
        XCTAssertNil(CaptureRecoveryPolicy.retryDelaySeconds(attempt: 0))
        XCTAssertEqual(CaptureRecoveryPolicy.retryDelaySeconds(attempt: 1), 1)
        XCTAssertEqual(CaptureRecoveryPolicy.retryDelaySeconds(attempt: 2), 2)
        XCTAssertEqual(CaptureRecoveryPolicy.retryDelaySeconds(attempt: 5), 16)
        XCTAssertEqual(CaptureRecoveryPolicy.retryDelaySeconds(attempt: 6), CaptureRecoveryPolicy.maxRetryDelaySeconds)
        XCTAssertEqual(CaptureRecoveryPolicy.retryDelaySeconds(attempt: CaptureRecoveryPolicy.maxRestartAttempts),
                       CaptureRecoveryPolicy.maxRetryDelaySeconds)
    }

    func testRetriesStopAfterTheAttemptLimit() {
        XCTAssertNil(CaptureRecoveryPolicy.retryDelaySeconds(attempt: CaptureRecoveryPolicy.maxRestartAttempts + 1))
    }

    private let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)

    private func action(wanted: Bool = true, running: Bool = true, present: Bool = true,
                        newBounds: CGRect? = nil, pinnedAppeared: Bool = false) -> CaptureRecoveryPolicy.DisplayChangeAction {
        CaptureRecoveryPolicy.displayChangeAction(
            captureWanted: wanted,
            running: running,
            activeDisplayPresent: present,
            oldBounds: bounds,
            newBounds: newBounds ?? bounds,
            pinnedDisplayAppeared: pinnedAppeared
        )
    }

    func testDisplayChangesAreIgnoredWhileCaptureIsNotWanted() {
        XCTAssertEqual(action(wanted: false, running: false, present: false), .ignore)
    }

    func testUnrelatedDisplayChangeLeavesCaptureAlone() {
        XCTAssertEqual(action(), .ignore)
    }

    func testCapturedDisplayRemovedRestarts() {
        XCTAssertEqual(action(present: false), .restart)
    }

    func testCapturedDisplayResizedRestarts() {
        XCTAssertEqual(action(newBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)), .restart)
    }

    func testCapturedDisplayMovedOnlyRefreshesBounds() {
        XCTAssertEqual(action(newBounds: CGRect(x: -1512, y: 0, width: 1512, height: 982)), .refreshBounds)
    }

    func testPinnedDisplayAppearingRestarts() {
        XCTAssertEqual(action(pinnedAppeared: true), .restart)
    }

    func testWantedButStoppedCaptureRestartsOnAnyDisplayChange() {
        XCTAssertEqual(action(running: false), .restart)
    }
}

final class CaptureExclusionPolicyTests: XCTestCase {
    func testBookCastIsExcludedAsAnApplicationWheneverItIsListed() {
        // Application exclusion also covers curtain windows created after capture started.
        XCTAssertEqual(CaptureExclusionPolicy.mode(ownAppListed: true, ownerExclusions: 0), .applications)
        XCTAssertEqual(CaptureExclusionPolicy.mode(ownAppListed: true, ownerExclusions: 2), .applications)
    }

    func testOwnerExclusionListNeedsTheApplicationFilter() {
        XCTAssertEqual(CaptureExclusionPolicy.mode(ownAppListed: false, ownerExclusions: 1), .applications)
    }

    func testWindowSnapshotIsOnlyTheFallback() {
        XCTAssertEqual(CaptureExclusionPolicy.mode(ownAppListed: false, ownerExclusions: 0), .windows)
    }
}
