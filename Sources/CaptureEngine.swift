import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

struct DisplayInfo: Codable {
    let index: Int
    let id: UInt32
    let name: String
    let width: Int
    let height: Int
    let originX: Double
    let originY: Double
    let isMain: Bool
}

/// An explicit display choice from a viewer or an agent. `index` counts positions in the
/// list `listDisplays()` returns (the one status reports); `id` is a CGDirectDisplayID and
/// stays valid when displays are added or reordered.
enum DisplaySelection: Equatable {
    case unchanged
    case index(Int)
    case id(CGDirectDisplayID)
}

struct StreamConfig: Codable, Equatable {
    var displayIndex: Int = 0
    var width: Int = 1600
    var height: Int = 900
    var fps: Int = 60
    var bitrateMbps: Double = 10.0
    var audioEnabled: Bool = false
    var codec: String = "h264"     // "h264" | "hevc"
    var sharpText: Bool = false    // Retina 2x full-range sharp text capture
}

extension StreamConfig {
    /// Clamps fps and bitrate to the supported range and canonicalises the codec name.
    func normalized() -> StreamConfig {
        var c = self
        c.fps = max(15, min(120, c.fps))
        c.bitrateMbps = max(1.5, min(50.0, c.bitrateMbps))
        c.codec = c.codec.lowercased() == "hevc" ? "hevc" : "h264"
        return c
    }

    /// Sharp Text needs headroom for full-range 2x text edges, so it never runs below 20 Mbps.
    var effectiveBitrateMbps: Double {
        sharpText ? max(bitrateMbps, 20.0) : bitrateMbps
    }
}

/// Which parts of the capture pipeline a configuration change touches, so a change can be
/// applied to the live stream instead of rebuilding it. Pure logic so it can be unit-tested.
struct StreamConfigChange: Equatable {
    var display = false
    var sharpText = false
    var dimensions = false
    var codec = false
    var fps = false
    var bitrate = false
    var audio = false

    init(from old: StreamConfig, to new: StreamConfig) {
        display = old.displayIndex != new.displayIndex
        sharpText = old.sharpText != new.sharpText
        dimensions = old.width != new.width || old.height != new.height
        codec = old.codec != new.codec
        fps = old.fps != new.fps
        bitrate = old.bitrateMbps != new.bitrateMbps
        audio = old.audioEnabled != new.audioEnabled
    }

    var isEmpty: Bool {
        !(display || sharpText || dimensions || codec || fps || bitrate || audio)
    }

    /// A different display needs a new content filter, and Sharp Text changes the capture
    /// pixel format, size and encoder quality together: both rebuild the stream.
    var needsFullRestart: Bool { display || sharpText }

    /// Output size and codec are fixed when a compression session is created.
    var needsNewEncoder: Bool { dimensions || codec }

    /// Size, frame interval and audio capture live in the SCStream configuration.
    var needsStreamUpdate: Bool { dimensions || fps || audio }
}

/// Congestion controller for the encoder bitrate (additive increase, multiplicative
/// decrease). The user-selected bitrate is a ceiling, not a target: congestion reports cut
/// the live bitrate by 30% (at most once a second), and after a few clean seconds it climbs
/// back in steps of 10% of the ceiling. Pure logic with an injected clock so it can be
/// unit-tested.
struct AdaptiveBitrateController {
    /// A frame arriving this much later than the viewer's best case counts as congestion.
    static let lagThresholdMs = 150.0
    /// So does a viewer whose decoder has this many frames queued.
    static let decodeQueueThreshold = 6
    static let decreaseFactor = 0.7
    static let decreaseHoldSeconds = 1.0
    static let cleanSecondsBeforeIncrease = 4.0
    static let increaseIntervalSeconds = 2.0
    static let minimumBps = 750_000

    private(set) var ceilingBps: Int
    private(set) var targetBps: Int
    private var lastCongestion: Double?
    private var lastDecrease: Double?
    private var lastIncrease: Double?

    init(ceilingBps: Int) {
        let ceiling = max(1, ceilingBps)
        self.ceilingBps = ceiling
        self.targetBps = ceiling
    }

    var floorBps: Int { min(ceilingBps, Self.minimumBps) }

    /// The user picked a new bitrate. A stream that was not being held back follows it at
    /// once; one that was stays at its reduced rate (capped by the new ceiling) and climbs.
    mutating func setCeiling(_ bps: Int) {
        let newCeiling = max(1, bps)
        if targetBps >= ceilingBps {
            targetBps = newCeiling
        } else {
            targetBps = min(targetBps, newCeiling)
        }
        ceilingBps = newCeiling
    }

    /// Returns true when the target bitrate changed.
    mutating func noteCongestion(now: Double) -> Bool {
        lastCongestion = now
        if let last = lastDecrease, now - last < Self.decreaseHoldSeconds { return false }
        let next = max(floorBps, Int(Double(targetBps) * Self.decreaseFactor))
        guard next < targetBps else { return false }
        targetBps = next
        lastDecrease = now
        return true
    }

    /// Returns true when the target bitrate changed.
    mutating func noteClean(now: Double) -> Bool {
        guard targetBps < ceilingBps else { return false }
        if let last = lastCongestion, now - last < Self.cleanSecondsBeforeIncrease { return false }
        if let last = lastIncrease, now - last < Self.increaseIntervalSeconds { return false }
        targetBps = min(ceilingBps, targetBps + max(ceilingBps / 10, 100_000))
        lastIncrease = now
        return true
    }
}

/// Converts VideoToolbox's length-prefixed NAL units (AVCC / HVCC) to Annex-B start codes.
/// Pure, so it can be unit-tested without an encoder.
enum AnnexB {
    static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    /// Appends every NAL unit in `source` to `packet`, each behind a 4-byte start code.
    /// `lengthSize` is the size of each big-endian length prefix (1, 2 or 4 bytes, from the
    /// format description). Stops at the first truncated or empty unit and returns how many
    /// units were appended.
    @discardableResult
    static func appendNALUnits(from source: UnsafeRawBufferPointer, lengthSize: Int, to packet: inout Data) -> Int {
        guard lengthSize == 1 || lengthSize == 2 || lengthSize == 4, let base = source.baseAddress else { return 0 }
        let total = source.count
        var offset = 0
        var units = 0
        while offset + lengthSize <= total {
            var len = 0
            for i in 0..<lengthSize {
                len = (len << 8) | Int(source[offset + i])
            }
            offset += lengthSize
            if len <= 0 || len > total - offset { break }
            packet.append(contentsOf: startCode)
            packet.append(base.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: len)
            offset += len
            units += 1
        }
        return units
    }
}

struct CaptureSnapshot {
    let isRunning: Bool
    let activeCodec: String
    let activeDisplayID: CGDirectDisplayID
    let activeDisplayBounds: CGRect
    let encodedWidth: Int
    let encodedHeight: Int
    let frameCount: UInt64
    let config: StreamConfig
    /// Bitrate the encoder is running at right now (at or below the configured one).
    let liveBitrateMbps: Double
    let adaptiveBitrate: Bool
}

final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "\(BookCastConfigStore.defaultBundleID).capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "\(BookCastConfigStore.defaultBundleID).audio", qos: .userInteractive)
    private let stateLock = NSLock()

    /// The running stream (stateLock). Written only by reconfiguration steps and by the
    /// delegate when ScreenCaptureKit stops it; callbacks from any other stream are ignored.
    private var stream: SCStream?
    /// Whether capture should be running: set by start/restart/applyConfig, cleared by stop()
    /// (stateLock). Unlike `isRunning` it changes the moment a caller asks, so a stop() that
    /// arrives while a start is still in flight makes that start tear down what it built.
    private var desiredRunning = false
    private var compressionSession: VTCompressionSession?
    private var activeCodec: String = "h264"
    private var currentConfig = StreamConfig()
    private var activeDisplayBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var preferredDisplayID: CGDirectDisplayID?
    /// Display pinned by `selectDisplay(byID:)` (the virtual display) and the display that was
    /// captured before it, restored when the pin is lifted (stateLock).
    private var selectPinnedDisplayID: CGDirectDisplayID?
    private var displayBeforeSelectPin: CGDirectDisplayID?
    /// What the running stream and encoder were last built or updated from (stateLock).
    private var appliedConfig: StreamConfig?
    private var appliedPreferredDisplayID: CGDirectDisplayID?
    /// Size of the captured display and whether the audio output is attached. Touched only
    /// by reconfiguration steps, which run one at a time (see `scheduleReconcile`).
    private var activeDisplayWidth = 0
    private var activeDisplayHeight = 0
    private var audioOutputAttached = false
    /// Congestion controller; nil while stopped or when `adaptive_bitrate` is off
    /// (capture queue only).
    private var bitrateController: AdaptiveBitrateController?
    /// Mirror of the encoder's current bitrate for status output (stateLock).
    private var liveBitrateBps = 0
    private var adaptiveBitrateActive = false
    /// Tail of the serial chain of start / stop / reconfiguration steps (capture queue only).
    private var reconfigureTail: Task<Void, Never>?
    private var encodedWidth: Int = 0
    private var encodedHeight: Int = 0
    private var forceNextKeyframe = true
    private var isRunning = false
    private var frameCount: UInt64 = 0
    private var startMonotonic = DispatchTime.now().uptimeNanoseconds

    /// A captured frame that was not encoded because every viewer was back-pressured.
    /// Only the newest one is kept; it is encoded when a viewer drains (capture queue only).
    private struct HeldFrame {
        let imageBuffer: CVImageBuffer
        let pts: CMTime
        let duration: CMTime
        let tsMs: UInt32
    }
    private var heldFrame: HeldFrame?
    /// The newest captured image, encoded or not (capture queue only). ScreenCaptureKit sends
    /// no new image while the screen is static, so a keyframe request is answered by encoding
    /// this one again. Cleared whenever the stream or encoder is torn down.
    private var lastCapturedFrame: HeldFrame?
    /// A repeat of `lastCapturedFrame` is scheduled (capture queue only).
    private var keyframeRepeatPending = false
    /// How long a keyframe request waits for a fresh frame before the last one is re-encoded.
    private static let keyframeRepeatDelaySeconds = 0.05
    /// A stream whose startCapture() is in flight (stateLock). Its frames are accepted while
    /// capture is still wanted, so the first complete frame after a start is not dropped.
    private var startingStream: SCStream?

    var onVideoPacket: ((Data) -> Void)?
    /// Asked on the capture queue before each frame is encoded. Returning false skips the
    /// encode, so backpressure never removes a frame the encoder has already referenced.
    var shouldEncodeVideoFrame: (() -> Bool)?
    var onAudioPacket: ((Data) -> Void)?
    var onStateChanged: (() -> Void)?
    /// Called when ScreenCaptureKit ended capture by itself, with a short message for viewers.
    var onCaptureInterrupted: ((String) -> Void)?

    /// Recovery restarts in the current round (stateLock). A round ends with a viewer or
    /// owner action, a display change, wake, or a stream that ran for a while.
    private var restartAttempts = 0
    /// Monotonic time the current stream started (stateLock).
    private var streamStartedAt: Double = 0
    /// Pending recovery restart and display-change check (capture queue only).
    private var retryWorkItem: DispatchWorkItem?
    private var displayChangeWorkItem: DispatchWorkItem?
    private var wakeObserver: NSObjectProtocol?

    override init() {
        super.init()
        let initial = BookCastConfigStore.shared.defaultStreamConfig()
        stateLock.lock()
        currentConfig = initial
        activeCodec = initial.codec
        stateLock.unlock()

        // Display hot-plug, resolution / arrangement changes and virtual displays coming and
        // going all arrive here (on the main run loop).
        CGDisplayRegisterReconfigurationCallback(CaptureEngine.displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.systemDidWake()
        }
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(CaptureEngine.displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    private static let displayReconfigured: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
        Unmanaged<CaptureEngine>.fromOpaque(userInfo).takeUnretainedValue().displayConfigurationChanged()
    }

    /// Debounces a burst of reconfiguration callbacks into one check.
    private func displayConfigurationChanged() {
        queue.async { [weak self] in
            guard let self else { return }
            self.displayChangeWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.displayChangeWorkItem = nil
                self?.handleDisplayChange()
            }
            self.displayChangeWorkItem = item
            self.queue.asyncAfter(deadline: .now() + CaptureRecoveryPolicy.displayChangeDebounceSeconds, execute: item)
        }
    }

    /// Capture queue only. Restarts capture when the captured display went away or changed
    /// size, or the pinned display (re)appeared; refreshes the input bounds when it only moved.
    private func handleDisplayChange() {
        let state = stateLock.withLock {
            (wanted: self.desiredRunning, running: self.isRunning, activeID: self.activeDisplayID,
             bounds: self.activeDisplayBounds, preferred: self.preferredDisplayID)
        }
        let online = Set(CaptureEngine.activeDisplayIDs())
        let present = online.contains(state.activeID)
        let newBounds = present ? CGDisplayBounds(state.activeID) : state.bounds
        let pinnedAppeared = state.preferred.map { $0 != state.activeID && online.contains($0) } ?? false
        let action = CaptureRecoveryPolicy.displayChangeAction(
            captureWanted: state.wanted,
            running: state.running,
            activeDisplayPresent: present,
            oldBounds: state.bounds,
            newBounds: newBounds,
            pinnedDisplayAppeared: pinnedAppeared
        )
        switch action {
        case .ignore:
            return
        case .refreshBounds:
            stateLock.withLock { self.activeDisplayBounds = newBounds }
            fputs("[BookCast] Captured display moved; input bounds refreshed\n", stderr)
            onStateChanged?()
        case .restart:
            fputs("[BookCast] Display configuration changed; restarting capture\n", stderr)
            beginRecoveryRound()
            scheduleReconcile(forceRestart: true)
        }
    }

    private static func monotonicSeconds() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// After sleep the stream may be stale or dead: rebuild it if capture is wanted.
    private func systemDidWake() {
        queue.async { [weak self] in
            guard let self, self.stateLock.withLock({ self.desiredRunning }) else { return }
            fputs("[BookCast] System woke; restarting capture\n", stderr)
            self.beginRecoveryRound()
            self.scheduleReconcile(forceRestart: true)
        }
    }

    /// Capture queue only. Cancels a pending recovery restart and resets the backoff, for an
    /// event (display change, wake, stop) that supersedes it.
    private func beginRecoveryRound() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        stateLock.withLock { self.restartAttempts = 0 }
    }

    /// Schedules a recovery restart with exponential backoff while capture is still wanted.
    private func scheduleRecoveryRestart() {
        queue.async { [weak self] in
            guard let self else { return }
            let attempt: Int? = self.stateLock.withLock {
                guard self.desiredRunning else { return nil }
                self.restartAttempts += 1
                return self.restartAttempts
            }
            guard let attempt else { return }
            guard let delay = CaptureRecoveryPolicy.retryDelaySeconds(attempt: attempt) else {
                fputs("[BookCast] Capture could not be restarted after \(CaptureRecoveryPolicy.maxRestartAttempts) attempts; waiting for a display change, wake or viewer action\n", stderr)
                return
            }
            fputs("[BookCast] Restarting capture in \(delay)s (attempt \(attempt))\n", stderr)
            self.retryWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retryWorkItem = nil
                let needed = self.stateLock.withLock { self.desiredRunning && !self.isRunning }
                if needed { self.scheduleReconcile(forceRestart: true) }
            }
            self.retryWorkItem = item
            self.queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    func listDisplays() -> [DisplayInfo] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let mainID = CGMainDisplayID()
        return ids.enumerated().map { idx, did in
            let b = CGDisplayBounds(did)
            let screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == did
            }
            let name = screen?.localizedName ?? "Display \(idx + 1)"
            return DisplayInfo(
                index: idx,
                id: did,
                name: name,
                width: Int(b.width),
                height: Int(b.height),
                originX: Double(b.origin.x),
                originY: Double(b.origin.y),
                isMain: did == mainID
            )
        }
    }

    func snapshot() -> CaptureSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return CaptureSnapshot(
            isRunning: isRunning,
            activeCodec: activeCodec,
            activeDisplayID: activeDisplayID,
            activeDisplayBounds: activeDisplayBounds,
            encodedWidth: encodedWidth,
            encodedHeight: encodedHeight,
            frameCount: frameCount,
            config: currentConfig,
            liveBitrateMbps: liveBitrateBps > 0 ? Double(liveBitrateBps) / 1_000_000 : currentConfig.effectiveBitrateMbps,
            adaptiveBitrate: adaptiveBitrateActive
        )
    }

    /// Bitrate (bits per second) the encoder is running at, or the configured one before
    /// the first start.
    func getLiveBitrateBps() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return liveBitrateBps > 0 ? liveBitrateBps : Int(currentConfig.effectiveBitrateMbps * 1_000_000)
    }

    func getActiveBounds() -> CGRect {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeDisplayBounds
    }

    func getConfig() -> StreamConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentConfig
    }

    func getActiveCodec() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeCodec
    }

    func isCaptureRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunning
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            guard let self else { return }
            self.forceNextKeyframe = true
            self.scheduleKeyframeRepeat()
        }
    }

    /// Capture queue only. If no new frame has consumed a pending keyframe request after a
    /// short wait (the screen is static), encodes the newest captured image again as a
    /// keyframe, so a viewer that joins or recovers does not wait for the screen to change.
    private func scheduleKeyframeRepeat() {
        guard !keyframeRepeatPending else { return }
        keyframeRepeatPending = true
        queue.asyncAfter(deadline: .now() + CaptureEngine.keyframeRepeatDelaySeconds) { [weak self] in
            guard let self else { return }
            self.keyframeRepeatPending = false
            self.repeatLastFrameAsKeyframe()
        }
    }

    /// Capture queue only.
    private func repeatLastFrameAsKeyframe() {
        // A frame held back under backpressure is encoded (as the keyframe) once a viewer drains.
        guard forceNextKeyframe, compressionSession != nil, heldFrame == nil,
              let last = lastCapturedFrame, isCaptureRunning() else { return }
        // A presentation time just after the original keeps the encoder's timestamps rising;
        // a real frame is always at least one frame interval (8 ms or more) later.
        let pts = last.pts.isValid ? CMTimeAdd(last.pts, CMTime(value: 1, timescale: 1000)) : last.pts
        let frame = HeldFrame(imageBuffer: last.imageBuffer, pts: pts, duration: .invalid, tsMs: captureTimestampMs())
        lastCapturedFrame = frame
        if let gate = shouldEncodeVideoFrame, !gate() {
            heldFrame = frame
            return
        }
        encodeVideoFrame(frame.imageBuffer, pts: frame.pts, duration: frame.duration, tsMs: frame.tsMs)
    }

    /// Milliseconds since the current stream started, as carried in each video packet.
    /// Capture queue only (startMonotonic is written there). Wraps instead of trapping.
    private func captureTimestampMs() -> UInt32 {
        UInt32(truncatingIfNeeded: (DispatchTime.now().uptimeNanoseconds &- startMonotonic) / 1_000_000)
    }

    /// Tells the engine a viewer has room again. If the newest captured frame was skipped
    /// under backpressure it is encoded now, so a screen that has since gone static does not
    /// leave viewers on a stale picture.
    func videoBacklogDrained() {
        queue.async { [weak self] in
            guard let self, let held = self.heldFrame, self.isCaptureRunning() else { return }
            if let gate = self.shouldEncodeVideoFrame, !gate() { return }
            self.heldFrame = nil
            self.encodeVideoFrame(held.imageBuffer, pts: held.pts, duration: held.duration, tsMs: held.tsMs)
        }
    }

    /// Feeds one viewer report into the bitrate controller: how late frames arrived compared
    /// with that viewer's best case, and how many frames its decoder has queued.
    func reportViewerFeedback(lagMs: Double?, decodeQueue: Int?) {
        queue.async { [weak self] in
            guard let self else { return }
            let congested = (lagMs ?? 0) > AdaptiveBitrateController.lagThresholdMs
                || (decodeQueue ?? 0) >= AdaptiveBitrateController.decodeQueueThreshold
            self.noteCongestionSignal(congested: congested)
        }
    }

    /// Capture queue only. Steps the controller and, when its target moved, sets the new
    /// bitrate on the live compression session (no stream or encoder restart).
    private func noteCongestionSignal(congested: Bool) {
        guard var controller = bitrateController, let sess = compressionSession else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        let before = controller.targetBps
        let changed = congested ? controller.noteCongestion(now: now) : controller.noteClean(now: now)
        bitrateController = controller
        guard changed else { return }
        CaptureEngine.applyBitrate(to: sess, bitrateBps: controller.targetBps)
        publishLiveBitrate(controller.targetBps, adaptive: true)
        fputs("[BookCast] Adaptive bitrate: \(before / 1000) -> \(controller.targetBps / 1000) kbps (ceiling \(controller.ceilingBps / 1000))\n", stderr)
    }

    /// Capture queue only. Returns the bitrate the encoder should run at for a configured
    /// ceiling: the controller's current target, or the ceiling itself when adaptation is off.
    private func resolveTargetBitrate(ceilingMbps: Double) -> Int {
        let ceilingBps = Int(max(1.5, min(50.0, ceilingMbps)) * 1_000_000)
        guard BookCastConfigStore.shared.isAdaptiveBitrateEnabled() else {
            bitrateController = nil
            publishLiveBitrate(ceilingBps, adaptive: false)
            return ceilingBps
        }
        var controller = bitrateController ?? AdaptiveBitrateController(ceilingBps: ceilingBps)
        controller.setCeiling(ceilingBps)
        bitrateController = controller
        publishLiveBitrate(controller.targetBps, adaptive: true)
        return controller.targetBps
    }

    private func publishLiveBitrate(_ bps: Int, adaptive: Bool) {
        stateLock.lock()
        liveBitrateBps = bps
        adaptiveBitrateActive = adaptive
        stateLock.unlock()
    }

    /// Changes the stream configuration. While capture is running the change is applied to
    /// the live stream where possible (see `reconcile`); nothing is rebuilt for a no-op.
    func updateConfig(_ mutate: (inout StreamConfig) -> Void, display: DisplaySelection = .unchanged,
                      restartIfRunning: Bool = true) -> StreamConfig {
        stateLock.lock()
        mutate(&currentConfig)
        currentConfig = currentConfig.normalized()
        applyDisplaySelectionLocked(display)
        let updated = currentConfig
        // A start still in flight counts as running: the step queued here runs after it and
        // applies whatever that start did not pick up.
        let wanted = desiredRunning
        stateLock.unlock()

        if wanted && restartIfRunning {
            scheduleReconcile(forceRestart: false)
        } else {
            onStateChanged?()
        }
        return updated
    }

    /// Replaces the stream configuration (the PWA's "config" message) and applies only what
    /// changed. Starts capture if it is not running. A display pinned by ID (for example the
    /// virtual display) stays pinned unless `display` names one, or (legacy clients that send
    /// every field) the display index in `config` differs from the current one.
    func applyConfig(_ config: StreamConfig, display: DisplaySelection = .unchanged) {
        var cfg = config.normalized()
        stateLock.lock()
        var selection = display
        if selection == .unchanged && cfg.displayIndex != currentConfig.displayIndex {
            selection = .index(cfg.displayIndex)
        }
        cfg.displayIndex = currentConfig.displayIndex
        currentConfig = cfg
        applyDisplaySelectionLocked(selection)
        desiredRunning = true
        stateLock.unlock()
        scheduleReconcile(forceRestart: false)
    }

    /// Applies an explicit display choice to `currentConfig` and the pin (stateLock held).
    /// An index clears any pin; capture resolves it through the same list status reports.
    private func applyDisplaySelectionLocked(_ selection: DisplaySelection) {
        switch selection {
        case .unchanged:
            return
        case .index(let idx):
            preferredDisplayID = nil
            currentConfig.displayIndex = max(0, idx)
        case .id(let displayID):
            preferredDisplayID = displayID
            if let match = listDisplays().first(where: { $0.id == displayID }) {
                currentConfig.displayIndex = match.index
            }
        }
    }

    func selectDisplay(byID displayID: CGDirectDisplayID?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let list = self.listDisplays()
            if let targetID = displayID {
                // Remember what was captured before the first pin, to go back to it later.
                if self.selectPinnedDisplayID == nil {
                    if self.isRunning {
                        self.displayBeforeSelectPin = self.activeDisplayID
                    } else if let pref = self.preferredDisplayID {
                        self.displayBeforeSelectPin = pref
                    } else if self.currentConfig.displayIndex < list.count {
                        self.displayBeforeSelectPin = list[self.currentConfig.displayIndex].id
                    } else {
                        self.displayBeforeSelectPin = nil
                    }
                }
                self.selectPinnedDisplayID = targetID
                self.preferredDisplayID = targetID
                if let match = list.first(where: { $0.id == targetID }) {
                    self.currentConfig.displayIndex = match.index
                }
            } else if let pinned = self.selectPinnedDisplayID {
                // Lifting the pin: go back to the earlier display, unless a viewer or agent
                // has chosen another display since (that choice stays).
                if self.preferredDisplayID == pinned {
                    if let previous = self.displayBeforeSelectPin,
                       let match = list.first(where: { $0.id == previous }) {
                        self.preferredDisplayID = previous
                        self.currentConfig.displayIndex = match.index
                    } else {
                        self.preferredDisplayID = nil
                        self.currentConfig.displayIndex = list.firstIndex(where: { $0.isMain }) ?? 0
                    }
                }
                self.selectPinnedDisplayID = nil
                self.displayBeforeSelectPin = nil
            }
            // Capture that is wanted but not running (ScreenCaptureKit stopped it when the old
            // display went away, or a start is in flight) is (re)started on the new display too.
            let wanted = self.desiredRunning
            self.stateLock.unlock()
            if wanted {
                self.beginRecoveryRound()
                // The display topology just changed: always rebuild the content filter.
                self.scheduleReconcile(forceRestart: true)
            } else {
                self.onStateChanged?()
            }
        }
    }

    func start() {
        stateLock.withLock {
            desiredRunning = true
            restartAttempts = 0
        }
        scheduleReconcile(forceRestart: true)
    }

    func restart() {
        start()
    }

    /// Blocks the caller until every start, stop or reconfiguration step queued before this call
    /// has finished, or until `timeout` passes. Returns false on timeout (the steps keep running).
    /// Lets the agent API report the state a start produced instead of the state before it.
    /// Never call this on the capture queue: the marker step is queued there.
    func waitForQueuedSteps(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        scheduleStep {
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Whether capture is running or has been asked to run (a start may still be in flight).
    func isCaptureWanted() -> Bool {
        stateLock.withLock { desiredRunning || isRunning }
    }

    /// Stops capture. Frames stop flowing at once; the stream and encoder are torn down as a
    /// step in the same serial chain as starts, after any start already queued or in flight.
    func stop() {
        stateLock.withLock {
            desiredRunning = false
            isRunning = false
        }
        queue.async { [weak self] in
            self?.beginRecoveryRound()
        }
        scheduleStep { [weak self] in
            await self?.teardownAsync()
        }
    }

    /// Tears down the stream and encoder (one step of the serial chain).
    private func teardownAsync() async {
        let old: SCStream? = stateLock.withLock {
            let st = self.stream
            self.stream = nil
            self.isRunning = false
            self.encodedWidth = 0
            self.encodedHeight = 0
            self.appliedConfig = nil
            self.appliedPreferredDisplayID = nil
            self.liveBitrateBps = 0
            return st
        }
        try? await old?.stopCapture()
        await onCaptureQueue { [weak self] in
            guard let self else { return }
            self.heldFrame = nil
            self.lastCapturedFrame = nil
            // The next session starts from the configured bitrate again.
            self.bitrateController = nil
            if let sess = self.compressionSession {
                VTCompressionSessionInvalidate(sess)
                self.compressionSession = nil
            }
        }
        audioOutputAttached = false
        onStateChanged?()
    }

    static func probeVideoToolboxSupport() -> (h264: Bool, hevc: Bool) {
        func canCreate(_ codec: CMVideoCodecType) -> Bool {
            let spec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ]
            var sess: VTCompressionSession?
            let st = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: 1280,
                height: 720,
                codecType: codec,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &sess
            )
            if let s = sess {
                VTCompressionSessionInvalidate(s)
            }
            return st == noErr && sess != nil
        }
        return (canCreate(kCMVideoCodecType_H264), canCreate(kCMVideoCodecType_HEVC))
    }

    /// Queues one step of the serial chain. Starts, stops and reconfigurations run strictly
    /// one after another, so a burst of calls cannot interleave two stream rebuilds, leak a
    /// stream started after a stop, or compare against stale state.
    private func scheduleStep(_ body: @escaping @Sendable () async -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let previous = self.reconfigureTail
            self.reconfigureTail = Task {
                _ = await previous?.value
                await body()
            }
        }
    }

    private func scheduleReconcile(forceRestart: Bool) {
        scheduleStep { [weak self] in
            await self?.reconcile(forceRestart: forceRestart)
        }
    }

    /// Brings the running pipeline in line with `currentConfig` using the cheapest step:
    /// nothing when nothing changed, live property updates for bitrate / fps / audio, a new
    /// compression session for size or codec, and a full stream rebuild only for a display
    /// or Sharp Text change (or when a live step fails). Does nothing once capture has been
    /// stopped: the stop's own step tears down whatever is left.
    private func reconcile(forceRestart: Bool) async {
        let state = stateLock.withLock {
            (desired: self.currentConfig, preferred: self.preferredDisplayID, applied: self.appliedConfig,
             appliedPreferred: self.appliedPreferredDisplayID, running: self.isRunning,
             wanted: self.desiredRunning, stream: self.stream)
        }
        guard state.wanted else { return }
        if forceRestart {
            await restartStreamAsync()
            return
        }
        let desired = state.desired
        let running = state.running

        guard running, let applied = state.applied, let liveStream = state.stream else {
            await restartStreamAsync()
            return
        }

        let change = StreamConfigChange(from: applied, to: desired)
        if state.preferred != state.appliedPreferred || change.needsFullRestart {
            await restartStreamAsync()
            return
        }
        if change.isEmpty {
            onStateChanged?()
            return
        }
        do {
            try await applyLiveChange(change, config: desired, stream: liveStream)
        } catch {
            fputs("[BookCast] Live reconfiguration failed (\(error)); rebuilding the stream\n", stderr)
            await restartStreamAsync()
        }
    }

    /// Runs `body` on the capture queue, where frames are encoded, and waits for it.
    private func onCaptureQueue(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                body()
                continuation.resume()
            }
        }
    }

    private func applyLiveChange(_ change: StreamConfigChange, config cfg: StreamConfig, stream liveStream: SCStream) async throws {
        let plan = makeStreamPlan(for: cfg, displayWidth: activeDisplayWidth, displayHeight: activeDisplayHeight)

        if change.needsNewEncoder {
            let encoder = try makeEncoder(
                width: Int32(plan.width),
                height: Int32(plan.height),
                fps: plan.fps,
                bitrateMbps: plan.bitrateMbps,
                requestedCodec: cfg.codec,
                sharpText: cfg.sharpText
            )
            // Swap between two frames so no frame is encoded by a half-installed session.
            await onCaptureQueue { [weak self] in
                guard let self else { return }
                if let old = self.compressionSession {
                    VTCompressionSessionInvalidate(old)
                }
                self.compressionSession = encoder.session
                CaptureEngine.applyBitrate(to: encoder.session, bitrateBps: self.resolveTargetBitrate(ceilingMbps: plan.bitrateMbps))
                self.forceNextKeyframe = true
                self.heldFrame = nil
                // A static screen sends no new frame: re-encode the last one with the new
                // encoder (VideoToolbox scales it if the size changed).
                self.scheduleKeyframeRepeat()
                self.stateLock.lock()
                self.activeCodec = encoder.codec
                self.encodedWidth = plan.width
                self.encodedHeight = plan.height
                self.stateLock.unlock()
            }
        } else if change.fps || change.bitrate {
            await onCaptureQueue { [weak self] in
                guard let self, let sess = self.compressionSession else { return }
                if change.fps { CaptureEngine.applyFrameRate(to: sess, fps: plan.fps) }
                if change.bitrate {
                    // The configured bitrate is the controller's ceiling, not its target.
                    CaptureEngine.applyBitrate(to: sess, bitrateBps: self.resolveTargetBitrate(ceilingMbps: plan.bitrateMbps))
                }
            }
        }

        if change.needsStreamUpdate {
            if cfg.audioEnabled && !audioOutputAttached {
                try liveStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                audioOutputAttached = true
            }
            try await liveStream.updateConfiguration(plan.configuration)
            if !cfg.audioEnabled && audioOutputAttached {
                try liveStream.removeStreamOutput(self, type: .audio)
                audioOutputAttached = false
            }
        }

        let resolvedCodec: String = stateLock.withLock {
            // If ScreenCaptureKit stopped the stream meanwhile, leave appliedConfig cleared.
            if self.stream === liveStream {
                self.appliedConfig = cfg
            }
            return self.activeCodec
        }
        fputs("[BookCast] Capture updated live: \(plan.width)x\(plan.height)@\(plan.fps)fps codec=\(resolvedCodec) \(plan.bitrateMbps)Mbps audio=\(cfg.audioEnabled)\n", stderr)
        onStateChanged?()
    }

    /// Output size, frame rate, bitrate and SCStream configuration derived from a config
    /// and the size of the display being captured.
    private struct StreamPlan {
        let configuration: SCStreamConfiguration
        let width: Int
        let height: Int
        let fps: Int
        let bitrateMbps: Double
    }

    private func makeStreamPlan(for cfg: StreamConfig, displayWidth: Int, displayHeight: Int) -> StreamPlan {
        // Preserve target display aspect ratio (even dimensions required for H.264/HEVC)
        let aspect = Double(max(1, displayWidth)) / max(1.0, Double(displayHeight))
        let reqW: Int
        let reqH: Int
        if cfg.sharpText || cfg.width == 0 {
            // Native 2x Retina pixel capture capped cleanly to 3K mobile OLED envelope
            reqW = min(3072, max(1920, displayWidth * 2))
            reqH = min(1920, max(1080, displayHeight * 2))
        } else {
            reqW = cfg.width
            reqH = cfg.height
        }

        var outW = max(640, min(3840, reqW))
        var outH = Int((Double(outW) / aspect).rounded())
        if outH > reqH && reqH >= 480 {
            outH = reqH
            outW = Int((Double(outH) * aspect).rounded())
        }
        outW = (outW / 2) * 2
        outH = (outH / 2) * 2

        let clampedFps = max(15, min(120, cfg.fps))

        let scCfg = SCStreamConfiguration()
        scCfg.width = outW
        scCfg.height = outH
        scCfg.scalesToFit = true
        scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clampedFps))
        // One surface more than the pipeline needs: the newest frame is kept for keyframe repeats.
        scCfg.queueDepth = clampedFps >= 90 ? 5 : 4
        scCfg.showsCursor = true
        // Full-range NV12 when Sharp Text is enabled for crisp dark-mode terminal/IDE subpixel edges
        scCfg.pixelFormat = cfg.sharpText
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        scCfg.capturesAudio = cfg.audioEnabled
        if cfg.audioEnabled {
            scCfg.sampleRate = 48000
            scCfg.channelCount = 2
            scCfg.excludesCurrentProcessAudio = true
        }

        return StreamPlan(
            configuration: scCfg,
            width: outW,
            height: outH,
            fps: clampedFps,
            bitrateMbps: cfg.effectiveBitrateMbps
        )
    }

    private func restartStreamAsync() async {
        let old: SCStream? = stateLock.withLock {
            let st = self.stream
            self.stream = nil
            return st
        }
        if let old {
            try? await old.stopCapture()
        }
        await onCaptureQueue { [weak self] in
            guard let self else { return }
            self.heldFrame = nil
            self.lastCapturedFrame = nil
            if let sess = self.compressionSession {
                VTCompressionSessionInvalidate(sess)
                self.compressionSession = nil
            }
        }
        audioOutputAttached = false

        do {
            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let (loadedConfig, preferred) = self.stateLock.withLock { (self.currentConfig, self.preferredDisplayID) }
            // A display created a moment ago (virtual display) may not be listed yet: look
            // again a few times before falling back to the display index.
            if let pref = preferred {
                var lookups = 1
                while lookups < CaptureRecoveryPolicy.displayLookupAttempts,
                      !content.displays.contains(where: { $0.displayID == pref }),
                      self.stateLock.withLock({ self.desiredRunning }) {
                    try await Task.sleep(nanoseconds: UInt64(CaptureRecoveryPolicy.displayLookupDelaySeconds * 1_000_000_000))
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    lookups += 1
                }
            }
            guard !content.displays.isEmpty else {
                fputs("[BookCast] No shareable displays available.\n", stderr)
                self.stateLock.withLock {
                    self.isRunning = false
                    self.appliedConfig = nil
                    self.appliedPreferredDisplayID = nil
                }
                self.onStateChanged?()
                scheduleRecoveryRestart()
                return
            }

            var cfg = loadedConfig

            // `displayIndex` counts positions in listDisplays() (CGGetActiveDisplayList order,
            // what status reports), not in SCShareableContent.displays, whose order Apple does
            // not document: resolve it to a display ID, then find that SCDisplay.
            let cgDisplays = self.listDisplays()
            let scDisplay: SCDisplay
            if let pref = preferred,
               let match = content.displays.first(where: { $0.displayID == pref }) {
                scDisplay = match
            } else if !cgDisplays.isEmpty,
                      let match = content.displays.first(where: {
                          $0.displayID == cgDisplays[max(0, min(cfg.displayIndex, cgDisplays.count - 1))].id
                      }) {
                scDisplay = match
            } else {
                scDisplay = content.displays[max(0, min(cfg.displayIndex, content.displays.count - 1))]
            }
            if let listed = cgDisplays.first(where: { $0.id == scDisplay.displayID }) {
                cfg.displayIndex = listed.index
            } else {
                cfg.displayIndex = max(0, min(cfg.displayIndex, max(0, cgDisplays.count - 1)))
            }

            let bounds = CGDisplayBounds(scDisplay.displayID)
            let plan = self.makeStreamPlan(for: cfg, displayWidth: scDisplay.width, displayHeight: scDisplay.height)
            let outW = plan.width
            let outH = plan.height
            let clampedFps = plan.fps
            cfg.fps = clampedFps

            // Leave BookCast itself (the Privacy Curtain) and the owner's exclusion list out.
            let filter = CaptureEngine.makeContentFilter(
                content: content,
                display: scDisplay,
                excludedBundleIDs: BookCastConfigStore.shared.captureExcludedBundleIDs()
            )

            let effectiveBitrate = plan.bitrateMbps

            let encoder = try self.makeEncoder(
                width: Int32(outW),
                height: Int32(outH),
                fps: clampedFps,
                bitrateMbps: effectiveBitrate,
                requestedCodec: cfg.codec,
                sharpText: cfg.sharpText
            )
            await onCaptureQueue { [weak self] in
                guard let self else { return }
                self.compressionSession = encoder.session
                // Keep a bitrate the controller already backed off to across a rebuild.
                CaptureEngine.applyBitrate(to: encoder.session, bitrateBps: self.resolveTargetBitrate(ceilingMbps: effectiveBitrate))
                self.forceNextKeyframe = true
                self.startMonotonic = DispatchTime.now().uptimeNanoseconds
                self.stateLock.lock()
                self.activeCodec = encoder.codec
                self.stateLock.unlock()
            }

            let newStream = SCStream(filter: filter, configuration: plan.configuration, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            if cfg.audioEnabled {
                try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.audioQueue)
            }
            // The first frame can arrive before startCapture() returns: accept it.
            self.stateLock.withLock { self.startingStream = newStream }
            try await newStream.startCapture()

            // Install the stream only if capture is still wanted: a stop() that arrived while
            // this start was in flight has already cleared `desiredRunning`.
            let install: (installed: Bool, configChanged: Bool, codec: String) = self.stateLock.withLock {
                self.startingStream = nil
                guard self.desiredRunning else { return (false, false, self.activeCodec) }
                self.stream = newStream
                // A setting changed while this start was in flight is kept, not overwritten
                // with the snapshot taken above; a follow-up step applies it.
                let changed = self.currentConfig != loadedConfig
                if changed {
                    if self.currentConfig.displayIndex == loadedConfig.displayIndex {
                        self.currentConfig.displayIndex = cfg.displayIndex
                    }
                } else {
                    self.currentConfig = cfg
                }
                self.appliedConfig = cfg
                self.appliedPreferredDisplayID = preferred
                self.activeDisplayID = scDisplay.displayID
                self.activeDisplayBounds = bounds
                self.encodedWidth = outW
                self.encodedHeight = outH
                self.isRunning = true
                self.streamStartedAt = CaptureEngine.monotonicSeconds()
                return (true, changed, self.activeCodec)
            }
            guard install.installed else {
                fputs("[BookCast] Capture was stopped while starting; discarding the new stream\n", stderr)
                try? await newStream.stopCapture()
                await teardownAsync()
                return
            }
            self.audioOutputAttached = cfg.audioEnabled
            self.activeDisplayWidth = scDisplay.width
            self.activeDisplayHeight = scDisplay.height

            fputs("[BookCast] Capture started: display=\(cfg.displayIndex) id=\(scDisplay.displayID) (\(scDisplay.width)x\(scDisplay.height)) -> \(outW)x\(outH)@\(clampedFps)fps codec=\(install.codec) \(effectiveBitrate)Mbps sharp=\(cfg.sharpText) audio=\(cfg.audioEnabled)\n", stderr)
            self.onStateChanged?()
            if install.configChanged {
                scheduleReconcile(forceRestart: false)
            }
        } catch {
            self.stateLock.withLock {
                self.startingStream = nil
                self.isRunning = false
                self.appliedConfig = nil
                self.appliedPreferredDisplayID = nil
            }
            // Do not leave an encoder installed for a stream that never started.
            await onCaptureQueue { [weak self] in
                guard let self, let sess = self.compressionSession else { return }
                VTCompressionSessionInvalidate(sess)
                self.compressionSession = nil
            }
            fputs("[BookCast] Failed to start capture: \(error)\n", stderr)
            self.onStateChanged?()
            scheduleRecoveryRestart()
        }
    }

    /// What the stream leaves out: BookCast's own windows (the Privacy Curtain) and the apps
    /// in `capture_excluded_bundle_ids`. BookCast is excluded as an application whenever
    /// ScreenCaptureKit lists it, which also covers windows it creates later; `sharingType =
    /// .none` on the curtain windows is not relied on, since some macOS releases capture such
    /// windows anyway. See `CaptureExclusionPolicy`.
    private static func makeContentFilter(content: SCShareableContent, display: SCDisplay, excludedBundleIDs: Set<String>) -> SCContentFilter {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownAppListed = content.applications.contains { $0.processID == ownPID }
        switch CaptureExclusionPolicy.mode(ownAppListed: ownAppListed, ownerExclusions: excludedBundleIDs.count) {
        case .applications:
            let excludedApps = content.applications.filter {
                $0.processID == ownPID || excludedBundleIDs.contains($0.bundleIdentifier)
            }
            return SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        case .windows:
            let excluded = content.windows.filter { $0.owningApplication?.processID == ownPID }
            return SCContentFilter(display: display, excludingWindows: excluded)
        }
    }

    /// Rebuilds the running stream's content filter from the windows that exist now. Called
    /// after the Privacy Curtain windows are created, so they are excluded even when BookCast
    /// had to be excluded window by window when capture started.
    func refreshContentFilter() {
        scheduleStep { [weak self] in
            await self?.refreshContentFilterAsync()
        }
    }

    /// One step of the serial chain (see `scheduleStep`).
    private func refreshContentFilterAsync() async {
        let state = stateLock.withLock {
            (stream: self.stream, running: self.isRunning, displayID: self.activeDisplayID)
        }
        guard state.running, let liveStream = state.stream else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scDisplay = content.displays.first(where: { $0.displayID == state.displayID }) else { return }
            let filter = CaptureEngine.makeContentFilter(
                content: content,
                display: scDisplay,
                excludedBundleIDs: BookCastConfigStore.shared.captureExcludedBundleIDs()
            )
            try await liveStream.updateContentFilter(filter)
            fputs("[BookCast] Capture content filter refreshed\n", stderr)
        } catch {
            fputs("[BookCast] Could not refresh the capture content filter (\(error)); rebuilding the stream\n", stderr)
            scheduleReconcile(forceRestart: true)
        }
    }

    /// Creates and configures a compression session (HEVC falls back to H.264). The caller
    /// installs it on the capture queue.
    private func makeEncoder(width: Int32, height: Int32, fps: Int, bitrateMbps: Double, requestedCodec: String, sharpText: Bool) throws -> (session: VTCompressionSession, codec: String) {
        let wantHEVC = (requestedCodec.lowercased() == "hevc")
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]

        var session: VTCompressionSession?
        var resolvedCodec = wantHEVC ? "hevc" : "h264"
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: wantHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )

        if (status != noErr || session == nil) && wantHEVC {
            fputs("[BookCast] HEVC VTCompressionSessionCreate failed (\(status)); falling back to H.264\n", stderr)
            resolvedCodec = "h264"
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
        }

        guard status == noErr, let sess = session else {
            throw NSError(domain: "BookCast.VT", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"])
        }

        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        if resolvedCodec == "hevc" {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }
        CaptureEngine.applyFrameRate(to: sess, fps: fps)
        if sharpText {
            VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: 0.85))
        }
        CaptureEngine.applyBitrate(to: sess, bitrateBps: Int(max(1.5, min(50.0, bitrateMbps)) * 1_000_000))
        VTCompressionSessionPrepareToEncodeFrames(sess)
        return (sess, resolvedCodec)
    }

    /// Frame-rate dependent encoder properties; safe to set on a session that is encoding.
    private static func applyFrameRate(to sess: VTCompressionSession, fps: Int) {
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
    }

    /// Average bitrate and the matching one-second hard cap; safe to set on a session that
    /// is encoding, so a bitrate change needs no stream or encoder restart.
    private static func applyBitrate(to sess: VTCompressionSession, bitrateBps requestedBps: Int) {
        let bitrateBps = max(250_000, min(50_000_000, requestedBps))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        let byteLimit = max(48_000, (bitrateBps / 8) * 3 / 2)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_DataRateLimits, value: [NSNumber(value: byteLimit), NSNumber(value: 1.0)] as CFArray)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Only the current stream counts: one that was replaced or stopped on purpose may
        // still report its end after the new one is running.
        let isCurrent: Bool = stateLock.withLock {
            guard let current = self.stream, current === stream else { return false }
            self.stream = nil
            self.isRunning = false
            self.appliedConfig = nil
            self.appliedPreferredDisplayID = nil
            self.encodedWidth = 0
            self.encodedHeight = 0
            // A stream that ran for a while ends the previous round of recovery attempts; one
            // that keeps dying right after starting uses them up instead of looping forever.
            if CaptureEngine.monotonicSeconds() - self.streamStartedAt >= CaptureRecoveryPolicy.healthyRunSeconds {
                self.restartAttempts = 0
            }
            return true
        }
        guard isCurrent else {
            fputs("[BookCast] Ignoring stop of a replaced stream: \(error)\n", stderr)
            return
        }
        fputs("[BookCast] Stream stopped with error: \(error)\n", stderr)
        if CaptureEngine.isUserStop(error) {
            // The owner ended sharing from the macOS menu bar: honour it instead of restarting.
            stateLock.withLock { self.desiredRunning = false }
            onCaptureInterrupted?("Screen sharing was stopped on the Mac. Change a stream setting or reconnect to resume.")
        } else {
            onCaptureInterrupted?("Screen capture was interrupted on the Mac; restarting.")
            scheduleRecoveryRestart()
        }
        // Release the encoder in order with any other start/stop step.
        scheduleStep { [weak self] in
            guard let self else { return }
            // A restart queued before this step may already have installed a new pipeline.
            guard self.stateLock.withLock({ self.stream == nil }) else { return }
            await self.onCaptureQueue { [weak self] in
                guard let self else { return }
                self.heldFrame = nil
                self.lastCapturedFrame = nil
                if let sess = self.compressionSession {
                    VTCompressionSessionInvalidate(sess)
                    self.compressionSession = nil
                }
            }
            self.audioOutputAttached = false
        }
        onStateChanged?()
    }

    /// Whether ScreenCaptureKit stopped the stream because the user chose "Stop Sharing".
    private static func isUserStop(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userStopped.rawValue
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Drop samples from a stream that is not (or no longer) the installed one, so a frame
        // is never encoded by an encoder built for another stream.
        let accept: Bool = stateLock.withLock {
            (self.isRunning && self.stream === stream)
                || (self.desiredRunning && self.startingStream === stream)
        }
        guard accept else { return }
        if type == .screen {
            handleVideoSample(sampleBuffer)
        } else if type == .audio {
            handleAudioSample(sampleBuffer)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard compressionSession != nil,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        let tsMs = captureTimestampMs()
        let frame = HeldFrame(imageBuffer: imageBuffer, pts: pts, duration: dur, tsMs: tsMs)
        lastCapturedFrame = frame

        // Drop before encoding, not after: when every viewer is saturated the frame is held
        // back un-encoded (a pending keyframe request stays pending) and replaced by the
        // next capture, so the encoder never references a frame the viewers did not get.
        if let gate = shouldEncodeVideoFrame, !gate() {
            heldFrame = frame
            // Every viewer's socket is full: the link is slower than the encoder.
            noteCongestionSignal(congested: true)
            return
        }
        heldFrame = nil
        encodeVideoFrame(imageBuffer, pts: pts, duration: dur, tsMs: tsMs)
    }

    /// Encodes one frame on the capture queue.
    private func encodeVideoFrame(_ imageBuffer: CVImageBuffer, pts: CMTime, duration dur: CMTime, tsMs: UInt32) {
        guard let sess = compressionSession else { return }
        var frameProps: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        let width = UInt16(CVPixelBufferGetWidth(imageBuffer))
        let height = UInt16(CVPixelBufferGetHeight(imageBuffer))
        let isHEVC = (getActiveCodec() == "hevc")

        VTCompressionSessionEncodeFrame(
            sess,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedBuffer in
            guard let self, status == noErr, let sb = encodedBuffer else { return }
            self.emitEncodedVideo(sb, width: width, height: height, tsMs: tsMs, isHEVC: isHEVC)
        }
    }

    private func emitEncodedVideo(_ sampleBuffer: CMSampleBuffer, width: UInt16, height: UInt16, tsMs: UInt32, isHEVC: Bool) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        // Report the size the encoder actually produced. Right after a live encoder swap
        // (size change) a frame captured at the old size can be encoded by the new session.
        var outWidth = width
        var outHeight = height
        if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            if dims.width > 0, dims.height > 0, dims.width <= Int32(UInt16.max), dims.height <= Int32(UInt16.max) {
                outWidth = UInt16(dims.width)
                outHeight = UInt16(dims.height)
            }
        }

        var packet = Data()
        packet.reserveCapacity(32768)
        // Binary header: [0x01=H264 | 0x03=HEVC][isKey:u8][tsMs:u32BE][width:u16BE][height:u16BE]
        packet.append(isHEVC ? 0x03 : 0x01)
        packet.append(isKeyframe ? 1 : 0)
        var tsBE = tsMs.bigEndian
        var wBE = outWidth.bigEndian
        var hBE = outHeight.bigEndian
        withUnsafeBytes(of: &tsBE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &wBE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { packet.append(contentsOf: $0) }

        let startCode = AnnexB.startCode

        // Prepend parameter sets (SPS/PPS for H.264; VPS/SPS/PPS for HEVC) on every keyframe
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count: Int = 0
            if isHEVC {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let p = ptr, size > 0 {
                        packet.append(contentsOf: startCode)
                        packet.append(p, count: size)
                    }
                }
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size: Int = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let p = ptr, size > 0 {
                        packet.append(contentsOf: startCode)
                        packet.append(p, count: size)
                    }
                }
            }
        }

        // Convert AVCC/HVCC length-prefixed NALUs -> Annex-B. The length prefix size comes from
        // the format description (VideoToolbox uses 4 bytes today).
        var nalLengthSize: Int32 = 4
        if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var headerLength: Int32 = 0
            let status: OSStatus
            if isHEVC {
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &headerLength)
            } else {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &headerLength)
            }
            if status == noErr, headerLength == 1 || headerLength == 2 || headerLength == 4 {
                nalLengthSize = headerLength
            }
        }

        // The data pointer is only valid for the first contiguous segment of a block buffer:
        // flatten a segmented buffer before reading it as one range.
        let totalLength = CMBlockBufferGetDataLength(dataBuffer)
        guard totalLength > Int(nalLengthSize) else { return }
        var flatBuffer = dataBuffer
        if !CMBlockBufferIsRangeContiguous(dataBuffer, atOffset: 0, length: totalLength) {
            var contiguousOut: CMBlockBuffer?
            guard CMBlockBufferCreateContiguous(
                allocator: kCFAllocatorDefault,
                sourceBuffer: dataBuffer,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: totalLength,
                flags: 0,
                blockBufferOut: &contiguousOut
            ) == noErr, let contiguous = contiguousOut else { return }
            flatBuffer = contiguous
        }
        var lengthAtOffset: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(flatBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: nil, dataPointerOut: &dataPtr) == noErr,
              let rawPtr = dataPtr, lengthAtOffset >= totalLength else { return }
        AnnexB.appendNALUnits(
            from: UnsafeRawBufferPointer(start: UnsafeRawPointer(rawPtr), count: totalLength),
            lengthSize: Int(nalLengthSize),
            to: &packet
        )

        stateLock.lock()
        frameCount &+= 1
        stateLock.unlock()
        onVideoPacket?(packet)
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        let sampleRate = UInt32(asbd.mSampleRate)
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 && channels <= 2 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(0, channels - 1)
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)

        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard st == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let first = buffers.first, let d0 = first.mData else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard isFloat else { return }

        var packet = Data()
        packet.append(0x02)
        var srBE = sampleRate.bigEndian
        withUnsafeBytes(of: &srBE) { packet.append(contentsOf: $0) }
        packet.append(UInt8(channels))

        if isNonInterleaved && buffers.count >= 2, let d1 = buffers[1].mData {
            let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let ch0 = d0.assumingMemoryBound(to: Float.self)
            let ch1 = d1.assumingMemoryBound(to: Float.self)
            packet.reserveCapacity(6 + frames * 4)
            for i in 0..<frames {
                var s0 = Int16(max(-1.0, min(1.0, ch0[i])) * 32767.0).littleEndian
                var s1 = Int16(max(-1.0, min(1.0, ch1[i])) * 32767.0).littleEndian
                withUnsafeBytes(of: &s0) { packet.append(contentsOf: $0) }
                withUnsafeBytes(of: &s1) { packet.append(contentsOf: $0) }
            }
        } else {
            let samples = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let fp = d0.assumingMemoryBound(to: Float.self)
            packet.reserveCapacity(6 + samples * 2)
            for i in 0..<samples {
                var s = Int16(max(-1.0, min(1.0, fp[i])) * 32767.0).littleEndian
                withUnsafeBytes(of: &s) { packet.append(contentsOf: $0) }
            }
        }

        onAudioPacket?(packet)
    }
}
