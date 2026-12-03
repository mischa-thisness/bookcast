import XCTest
@testable import BookCast

final class PrivacyCurtainPolicyTests: XCTestCase {
    func testLastViewerLeavingHoldsAnActiveCurtain() {
        XCTAssertTrue(PrivacyCurtainDisconnectPolicy.shouldHoldCurtain(curtainActive: true, remainingViewers: 0))
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldHoldCurtain(curtainActive: false, remainingViewers: 0))
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldHoldCurtain(curtainActive: true, remainingViewers: 1))
    }

    func testGraceEndLocksOnlyWhenNothingChanged() {
        XCTAssertTrue(PrivacyCurtainDisconnectPolicy.shouldLockWhenGraceEnds(
            curtainActive: true, remainingViewers: 0, armedGeneration: 4, currentGeneration: 4))
        // A viewer came back (generation moved on), even if it has left again since.
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldLockWhenGraceEnds(
            curtainActive: true, remainingViewers: 0, armedGeneration: 4, currentGeneration: 6))
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldLockWhenGraceEnds(
            curtainActive: true, remainingViewers: 1, armedGeneration: 4, currentGeneration: 4))
        // The curtain was switched off during the grace period.
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldLockWhenGraceEnds(
            curtainActive: false, remainingViewers: 0, armedGeneration: 4, currentGeneration: 4))
    }

    func testCurtainStaysUpUnlessTheLockIsConfirmed() {
        XCTAssertTrue(PrivacyCurtainDisconnectPolicy.shouldLowerCurtainAfterLock(sessionLocked: true))
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldLowerCurtainAfterLock(sessionLocked: false))
        // A viewer reconnected while the lock was being confirmed: unlocking from the phone must
        // not reveal the desktop on the Mac, so the curtain stays up.
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldLowerCurtainAfterLock(sessionLocked: true, remainingViewers: 1))
    }

    func testUnconfirmedLockIsRetriedABoundedNumberOfTimes() {
        let maxAttempts = PrivacyCurtainDisconnectPolicy.maxLockAttempts
        XCTAssertGreaterThanOrEqual(maxAttempts, 2)
        XCTAssertTrue(PrivacyCurtainDisconnectPolicy.shouldRetryLock(sessionLocked: false, attempt: 1, curtainRequested: true))
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldRetryLock(sessionLocked: false, attempt: maxAttempts, curtainRequested: true))
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldRetryLock(sessionLocked: true, attempt: 1, curtainRequested: true))
        // Curtain switched off meanwhile: nothing left to protect.
        XCTAssertFalse(PrivacyCurtainDisconnectPolicy.shouldRetryLock(sessionLocked: false, attempt: 1, curtainRequested: false))
    }

    func testLocalSessionLockLowersACurtainNobodyIsWatching() {
        XCTAssertTrue(PrivacyCurtainLocalEscapePolicy.shouldLowerCurtainOnSessionLock(
            sessionLocked: true, curtainRequested: true, remainingViewers: 0))
        // The lock notification arrived but macOS does not report the session locked: fail closed.
        XCTAssertFalse(PrivacyCurtainLocalEscapePolicy.shouldLowerCurtainOnSessionLock(
            sessionLocked: false, curtainRequested: true, remainingViewers: 0))
        // A connected viewer owns the curtain; a local lock does not lower it.
        XCTAssertFalse(PrivacyCurtainLocalEscapePolicy.shouldLowerCurtainOnSessionLock(
            sessionLocked: true, curtainRequested: true, remainingViewers: 1))
        XCTAssertFalse(PrivacyCurtainLocalEscapePolicy.shouldLowerCurtainOnSessionLock(
            sessionLocked: true, curtainRequested: false, remainingViewers: 0))
    }

    func testGracePeriodIsShortButAllowsAReconnect() {
        XCTAssertGreaterThanOrEqual(PrivacyCurtainDisconnectPolicy.graceSeconds, 10)
        XCTAssertLessThanOrEqual(PrivacyCurtainDisconnectPolicy.graceSeconds, 120)
    }
}
