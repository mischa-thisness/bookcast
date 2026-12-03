import Foundation

/// What happens to an active Privacy Curtain when the last remote viewer goes away.
///
/// The curtain hides an unlocked desktop from people near the Mac. A viewer can disappear
/// because the owner closed the PWA or because the phone lost signal, and BookCast cannot
/// tell the two apart, so both are handled the same way:
///
/// 1. The curtain stays up for `graceSeconds`, so a viewer that reconnects finds it unchanged.
/// 2. If no viewer is back by then and the curtain is still up, the login session is locked.
/// 3. The curtain is lowered only once the session is confirmed locked (the lock screen now
///    protects the desktop) and no viewer has come back meanwhile. An unconfirmed lock is
///    requested again, up to `maxLockAttempts` times; if it is never confirmed, the curtain
///    stays up.
///
/// The decisions are pure functions so they can be unit-tested without AppKit.
enum PrivacyCurtainDisconnectPolicy {
    /// Time a disconnected viewer has to come back before the session is locked.
    static let graceSeconds: Double = 30
    /// Time allowed for a lock request to take effect before it is checked.
    static let lockConfirmSeconds: Double = 2
    /// Lock requests made before giving up (the curtain then stays up).
    static let maxLockAttempts = 3

    /// Whether the last viewer leaving should start the grace period.
    static func shouldHoldCurtain(curtainActive: Bool, remainingViewers: Int) -> Bool {
        curtainActive && remainingViewers == 0
    }

    /// Whether to lock the session when the grace period ends. `armedGeneration` is the value
    /// the grace timer captured; `currentGeneration` changes whenever a viewer connects or a
    /// newer hold starts, which cancels a pending lock. A curtain switched off during the grace
    /// period is caught by `curtainActive`.
    static func shouldLockWhenGraceEnds(
        curtainActive: Bool,
        remainingViewers: Int,
        armedGeneration: UInt64,
        currentGeneration: UInt64
    ) -> Bool {
        curtainActive && remainingViewers == 0 && armedGeneration == currentGeneration
    }

    /// Whether the curtain may come down after a lock attempt. A viewer that reconnected keeps
    /// it up, so unlocking from the phone does not reveal the desktop on the Mac's screens.
    static func shouldLowerCurtainAfterLock(sessionLocked: Bool, remainingViewers: Int = 0) -> Bool {
        sessionLocked && remainingViewers == 0
    }

    /// Whether to request the lock again after an attempt that macOS did not confirm.
    static func shouldRetryLock(sessionLocked: Bool, attempt: Int, curtainRequested: Bool) -> Bool {
        !sessionLocked && curtainRequested && attempt < maxLockAttempts
    }
}
