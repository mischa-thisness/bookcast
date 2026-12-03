import CoreGraphics
import Foundation

/// When capture that nobody is watching gets stopped.
///
/// Capture normally starts when the first WebSocket viewer connects and stops when the last
/// one leaves. An agent (`bookcast_stream start`/`restart`) or the legacy REST API can also
/// start it with no viewer connected; without a limit the Mac would then record and encode
/// the screen indefinitely. Such capture is stopped once no viewer has been connected for
/// `idleStopSeconds`. Pure functions so they can be unit-tested without ScreenCaptureKit.
enum CaptureIdlePolicy {
    /// Time capture may run with no WebSocket viewer before it is stopped.
    static let idleStopSeconds: Double = 60
    /// How often the server checks for idle capture.
    static let checkIntervalSeconds: Double = 5

    /// Returns the new "idle since" time (nil when capture is not idle) and whether capture
    /// should be stopped now. `now` and `idleSince` are seconds on a monotonic clock.
    static func evaluate(captureWanted: Bool, viewers: Int, idleSince: Double?, now: Double) -> (idleSince: Double?, stop: Bool) {
        guard captureWanted, viewers == 0 else { return (nil, false) }
        guard let since = idleSince else { return (now, false) }
        if now - since >= idleStopSeconds {
            return (nil, true)
        }
        return (since, false)
    }
}

/// How capture recovers when ScreenCaptureKit stops the stream or the displays change.
///
/// While capture is wanted (a viewer is connected or an agent started it), a stream that
/// stopped with an error or failed to start is restarted with exponential backoff, up to
/// `maxRestartAttempts` times; a display change, a viewer action or waking from sleep starts
/// a fresh round. A stop the user made with macOS "Stop Sharing" is honoured, not retried.
enum CaptureRecoveryPolicy {
    static let maxRestartAttempts = 8
    static let maxRetryDelaySeconds: Double = 30
    /// A stream that ran this long before stopping starts a fresh round of attempts.
    static let healthyRunSeconds: Double = 60
    /// Display reconfiguration arrives as a burst of callbacks; act once it has settled.
    static let displayChangeDebounceSeconds: Double = 0.5
    /// A display that was just created (virtual display) can take a moment to appear in
    /// ScreenCaptureKit's list: how often and how long to look again before falling back.
    static let displayLookupAttempts = 5
    static let displayLookupDelaySeconds: Double = 0.25

    /// Delay before restart attempt `attempt` (1-based), or nil once attempts are used up.
    static func retryDelaySeconds(attempt: Int) -> Double? {
        guard attempt >= 1, attempt <= maxRestartAttempts else { return nil }
        return min(maxRetryDelaySeconds, pow(2.0, Double(attempt - 1)))
    }

    enum DisplayChangeAction: Equatable {
        case ignore
        /// Only the captured display's position moved: refresh the bounds used for input.
        case refreshBounds
        /// The captured display went away, changed size, or the pinned display appeared.
        case restart
    }

    static func displayChangeAction(
        captureWanted: Bool,
        running: Bool,
        activeDisplayPresent: Bool,
        oldBounds: CGRect,
        newBounds: CGRect,
        pinnedDisplayAppeared: Bool
    ) -> DisplayChangeAction {
        guard captureWanted else { return .ignore }
        if !running || !activeDisplayPresent || pinnedDisplayAppeared { return .restart }
        if oldBounds.size != newBounds.size { return .restart }
        if oldBounds.origin != newBounds.origin { return .refreshBounds }
        return .ignore
    }
}

/// How BookCast keeps its own windows (the Privacy Curtain) out of the stream.
///
/// Excluding BookCast as an application covers every window it owns, including curtain
/// windows created after capture started. Excluding a snapshot of its windows does not, so
/// that is only the fallback for when ScreenCaptureKit does not list BookCast as an
/// application; the stream's filter is then refreshed whenever the curtain windows change.
/// An owner exclusion list (`capture_excluded_bundle_ids`) always needs the application form.
enum CaptureExclusionPolicy {
    enum Mode: Equatable {
        case applications
        case windows
    }

    static func mode(ownAppListed: Bool, ownerExclusions: Int) -> Mode {
        (ownAppListed || ownerExclusions > 0) ? .applications : .windows
    }
}
