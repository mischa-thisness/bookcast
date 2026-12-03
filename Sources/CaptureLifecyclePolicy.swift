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
