import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Runs short-lived helper programs (displayplacer, the Tailscale CLI) with a deadline. The output
/// pipe is drained on a background thread while the child runs, so a helper that prints more than
/// the pipe buffer cannot block forever, and a helper that does not exit in time is stopped
/// (SIGTERM, then SIGKILL) instead of holding the calling queue.
enum HelperProcess {
    struct Result {
        let status: Int32
        let output: Data
        let timedOut: Bool
    }

    /// Output kept per run; anything beyond this is read and discarded.
    static let maxOutputBytes = 1 << 20

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ bytes: UnsafeRawBufferPointer) {
            lock.lock()
            let room = HelperProcess.maxOutputBytes - data.count
            if room > 0 {
                data.append(contentsOf: bytes.prefix(room))
            }
            lock.unlock()
        }

        func snapshot() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    static func run(_ executable: String, arguments: [String], timeout: TimeInterval, includeStandardError: Bool = true) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = includeStandardError ? pipe : FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()

        let reader = pipe.fileHandleForReading
        let collector = OutputCollector()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            // read(2) instead of FileHandle reads: it reports errors as return values rather than
            // raising Objective-C exceptions, and returns 0 at end of file.
            let fd = reader.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = buffer.withUnsafeMutableBytes { raw -> Int in
                    read(fd, raw.baseAddress, raw.count)
                }
                if n > 0 {
                    buffer.withUnsafeBytes { raw in
                        collector.append(UnsafeRawBufferPointer(rebasing: raw[0..<n]))
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            drained.signal()
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if exited.wait(timeout: .now() + 1.0) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1.0)
            }
        }
        // A grandchild that inherited the pipe could keep it open; do not wait for it indefinitely.
        _ = drained.wait(timeout: .now() + 1.0)
        let status: Int32 = p.isRunning ? -1 : p.terminationStatus
        return Result(status: status, output: collector.snapshot(), timedOut: timedOut)
    }
}

final class InputAndSystem: @unchecked Sendable {
    private let stateLock = NSLock()
    /// Last known pointer position in CoreGraphics (top-left origin) coordinates, used when the
    /// live position cannot be read. NSEvent.mouseLocation would be bottom-left origin.
    private var cursorPos: CGPoint = CGEvent(source: nil)?.location ?? .zero
    private var curtainWindows: [NSWindow] = []
    private var keepAwakeProc: Process?
    let virtualDisplay = VirtualDisplayManager()

    private var _privacyCurtainActive = false
    /// Screens the curtain windows covered, and screens that existed, at the last rebuild.
    private var _curtainCoveredScreens = 0
    private var _curtainScreenCount = 0
    private var screenObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var _keepAwakeActive = false
    /// Empty until a preset has been applied in this process (nothing is assumed about the layout).
    private var _activePreset = ""
    /// The display layout from before this process first applied a preset (display specs parsed
    /// from `displayplacer list`), so an unsaved `desk` preset can put it back. Guarded by stateLock.
    private var _layoutBeforePresets: [String]?

    var onStateChanged: (() -> Void)?
    /// Called on the main thread after curtain windows were created, so capture can refresh
    /// its content filter and exclude them explicitly (see `CaptureEngine.refreshContentFilter`).
    var onCurtainWindowsCreated: (() -> Void)?

    /// True only while curtain windows actually cover every screen, not merely when one was asked for.
    var privacyCurtainActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _privacyCurtainActive && _curtainCoveredScreens >= _curtainScreenCount
    }

    /// True while a curtain is wanted, even if its windows do not cover every screen. Decisions
    /// that must fail closed (hold and lock when the last viewer leaves) use this, so a screen
    /// the curtain failed to cover never skips the session lock.
    var privacyCurtainRequested: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _privacyCurtainActive
    }

    init() {
        // Displays attached, removed or reconfigured while the curtain is up get covered too.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.rebuildCurtainWindowsOnMain()
        }
        // Quitting takes the curtain windows down with the process: lock the session first so
        // Quit never leaves an unlocked desktop where the curtain was.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.privacyCurtainRequested else { return }
            self.requestSessionLock()
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
    }

    var keepAwakeActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _keepAwakeActive && (keepAwakeProc?.isRunning ?? false)
    }

    var activePreset: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _activePreset
    }

    /// `activePreset` for agent replies: null until a preset has been applied, as in bookcast_mcp.py.
    var activePresetJSON: Any {
        let preset = activePreset
        if preset.isEmpty { return NSNull() }
        return preset
    }

    func currentMousePoint(bounds: CGRect) -> CGPoint {
        if let ev = CGEvent(source: nil) {
            stateLock.lock()
            cursorPos = ev.location
            stateLock.unlock()
            return ev.location
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        return cursorPos
    }

    /// Event type and button for pointer motion: a drag while `draggingButton` ("left",
    /// "right" or "middle") is held, a plain move otherwise.
    static func motionEvent(draggingButton: String?) -> (CGEventType, CGMouseButton) {
        switch draggingButton {
        case "left": return (.leftMouseDragged, .left)
        case "right": return (.rightMouseDragged, .right)
        case "middle": return (.otherMouseDragged, .center)
        default: return (.mouseMoved, .left)
        }
    }

    /// Maps normalised 0...1 coordinates to a point on `bounds`. The result is clamped to the
    /// last point row and column (as relative moves are), so 1.0 lands on the display's right
    /// or bottom edge instead of one point past it, which can be the neighbouring display.
    static func absolutePoint(nx: Double, ny: Double, bounds: CGRect) -> CGPoint {
        func axis(_ n: Double, origin: CGFloat, size: CGFloat) -> CGFloat {
            let fraction = n.isFinite ? CGFloat(max(0.0, min(1.0, n))) : 0
            return origin + min(fraction * size, max(0, size - 1))
        }
        return CGPoint(
            x: axis(nx, origin: bounds.origin.x, size: bounds.size.width),
            y: axis(ny, origin: bounds.origin.y, size: bounds.size.height)
        )
    }

    func moveAbsolute(nx: Double, ny: Double, bounds: CGRect, draggingButton: String? = nil) {
        let pt = Self.absolutePoint(nx: nx, ny: ny, bounds: bounds)
        stateLock.lock()
        cursorPos = pt
        stateLock.unlock()
        CGWarpMouseCursorPosition(pt)
        let (eventType, btn) = Self.motionEvent(draggingButton: draggingButton)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: pt, mouseButton: btn) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func moveRelative(dx: Double, dy: Double, bounds: CGRect, draggingButton: String?) {
        let cur = currentMousePoint(bounds: bounds)
        let x = max(bounds.origin.x, min(bounds.origin.x + bounds.size.width - 1, cur.x + dx))
        let y = max(bounds.origin.y, min(bounds.origin.y + bounds.size.height - 1, cur.y + dy))
        let pt = CGPoint(x: x, y: y)
        stateLock.lock()
        cursorPos = pt
        stateLock.unlock()
        let (eventType, btn) = Self.motionEvent(draggingButton: draggingButton)
        if let ev = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: pt, mouseButton: btn) {
            ev.setDoubleValueField(.mouseEventDeltaX, value: dx)
            ev.setDoubleValueField(.mouseEventDeltaY, value: dy)
            ev.post(tap: .cghidEventTap)
        }
    }

    /// The button name `mouseButton` acts on: "right" and "middle" as given, anything else "left".
    static func normalizedMouseButton(_ button: String) -> String {
        switch button {
        case "right", "middle": return button
        default: return "left"
        }
    }

    func mouseButton(button: String, down: Bool, clickCount: Int = 1, nx: Double?, ny: Double?, bounds: CGRect) {
        let pt: CGPoint
        if let nx, let ny {
            pt = Self.absolutePoint(nx: nx, ny: ny, bounds: bounds)
            stateLock.lock()
            cursorPos = pt
            stateLock.unlock()
        } else {
            pt = currentMousePoint(bounds: bounds)
        }

        let (evType, cgBtn): (CGEventType, CGMouseButton) = {
            switch button {
            case "right": return (down ? .rightMouseDown : .rightMouseUp, .right)
            case "middle": return (down ? .otherMouseDown : .otherMouseUp, .center)
            default: return (down ? .leftMouseDown : .leftMouseUp, .left)
            }
        }()

        if let ev = CGEvent(mouseEventSource: nil, mouseType: evType, mouseCursorPosition: pt, mouseButton: cgBtn) {
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
            ev.post(tap: .cghidEventTap)
        }
    }

    func scroll(dx: Double, dy: Double) {
        let iy = Int32(max(-200, min(200, dy.rounded())))
        let ix = Int32(max(-200, min(200, dx.rounded())))
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
        }
    }

    func sendKey(key: String, code: String? = nil, down: Bool, modifiers: [String]) -> Bool {
        guard let vk = Self.resolveKeyCode(key: key, code: code) else { return false }
        return postKey(vk, down: down, modifiers: modifiers)
    }

    /// Posts one key-down or key-up for an already resolved virtual key code.
    @discardableResult
    func postKey(_ vk: CGKeyCode, down: Bool, modifiers: [String]) -> Bool {
        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: down) {
            ev.flags = flagsFrom(modifiers)
            ev.post(tap: .cghidEventTap)
            return true
        }
        return false
    }

    /// Virtual key codes of the modifier keys (Command, Shift, Caps Lock, Option, Control, Fn).
    static let modifierKeyCodes: Set<CGKeyCode> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    /// Posts key-up events with no modifier flags for `codes`. When a modifier key was among
    /// them a flags-changed event with empty flags follows, so the system's modifier state no
    /// longer reports it held.
    func releaseKeys(_ codes: [CGKeyCode]) {
        for vk in codes {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: false) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
        if codes.contains(where: { Self.modifierKeyCodes.contains($0) }), let ev = CGEvent(source: nil) {
            ev.type = .flagsChanged
            ev.flags = []
            ev.post(tap: .cghidEventTap)
        }
    }

    @discardableResult
    func sendCombo(key: String, modifiers: [String]) -> Bool {
        guard let code = Self.keyCodeMap[key.lowercased()] else { return false }
        let flags = flagsFrom(modifiers)
        if let downEv = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
            downEv.flags = flags
            downEv.post(tap: .cghidEventTap)
        }
        if let upEv = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
            upEv.flags = flags
            upEv.post(tap: .cghidEventTap)
        }
        return true
    }

    /// Splits text into UTF-16 chunks of at most `maxUnits` code units for
    /// CGEventKeyboardSetUnicodeString, cutting only between characters (grapheme clusters), so
    /// a surrogate pair or a composed emoji is never split into invalid halves. A single
    /// character longer than `maxUnits` gets a chunk of its own.
    static func unicodeChunks(_ text: String, maxUnits: Int = 16) -> [[UInt16]] {
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []
        for ch in text {
            let units = Array(String(ch).utf16)
            if !current.isEmpty && current.count + units.count > maxUnits {
                chunks.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Microseconds between chunks of a long string, so applications that process key events
    /// slowly do not drop characters. At the 4096-character input limit this adds about 0.25 s.
    static let textChunkPauseMicroseconds: useconds_t = 1000

    func sendText(_ text: String) {
        let chunks = Self.unicodeChunks(text)
        for (index, chunk) in chunks.enumerated() {
            // Paced in place rather than on another queue, so text stays in order with the key
            // and mouse events that follow it.
            if index > 0 { usleep(Self.textChunkPauseMicroseconds) }
            var slice = chunk
            if let downEv = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
                downEv.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                downEv.post(tap: .cghidEventTap)
            }
            if let upEv = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                upEv.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                upEv.post(tap: .cghidEventTap)
            }
        }
    }

    /// Longest a clipboard read or write waits for the main thread. Callers run on the server
    /// queue, which also carries every viewer's input and sends, so a busy or stuck main thread
    /// must not hold it indefinitely (DispatchQueue.main.sync had no deadline).
    static let mainThreadTimeout: TimeInterval = 2

    /// Runs `work` on the main thread and waits up to `timeout` for it. If the deadline passes
    /// before the main thread has picked the work up, it is cancelled and never runs, so a
    /// reported failure never turns into a late clipboard write. Returns whether `work` ran.
    static func runOnMain(timeout: TimeInterval, _ work: @escaping () -> Void) -> Bool {
        if Thread.isMainThread {
            work()
            return true
        }
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var started = false
            var cancelled = false
        }
        let gate = Gate()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            gate.lock.lock()
            let skip = gate.cancelled
            gate.started = !skip
            gate.lock.unlock()
            if !skip { work() }
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .success {
            gate.lock.lock()
            defer { gate.lock.unlock() }
            return gate.started
        }
        gate.lock.lock()
        let started = gate.started
        if !started { gate.cancelled = true }
        gate.lock.unlock()
        // Already running: a pasteboard call is short, so give it one more period to finish.
        if started, done.wait(timeout: .now() + timeout) == .success { return true }
        return false
    }

    /// The clipboard's plain text, or nil when the main thread did not answer within
    /// `mainThreadTimeout`.
    func getClipboard() -> String? {
        final class Box: @unchecked Sendable { var text = "" }
        let box = Box()
        let ran = Self.runOnMain(timeout: Self.mainThreadTimeout) {
            box.text = NSPasteboard.general.string(forType: .string) ?? ""
        }
        return ran ? box.text : nil
    }

    /// Replaces the clipboard with `text`. Returns false when the main thread did not take the
    /// write within `mainThreadTimeout`; the write is then cancelled and the clipboard unchanged.
    @discardableResult
    func setClipboard(_ text: String) -> Bool {
        Self.runOnMain(timeout: Self.mainThreadTimeout) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    func wakeDisplay() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-u", "-t", "5"]
        try? p.run()
    }

    /// Turns keep-awake on or off. Returns whether keep-awake is now in the requested state;
    /// false means caffeinate could not be started (the reason is logged).
    @discardableResult
    func setKeepAwake(_ enabled: Bool) -> Bool {
        stateLock.lock()
        var ok = true
        if enabled {
            if keepAwakeProc == nil || !(keepAwakeProc?.isRunning ?? false) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
                // -w ties the assertion to BookCast's lifetime: caffeinate exits when BookCast does,
                // including after a crash or a pkill, so the Mac is never left awake indefinitely.
                p.arguments = ["-d", "-i", "-w", String(ProcessInfo.processInfo.processIdentifier)]
                do {
                    try p.run()
                    keepAwakeProc = p
                } catch {
                    fputs("[BookCast] Could not start caffeinate for keep-awake: \(error)\n", stderr)
                    keepAwakeProc = nil
                    ok = false
                }
            }
            _keepAwakeActive = ok
        } else {
            keepAwakeProc?.terminate()
            keepAwakeProc = nil
            _keepAwakeActive = false
        }
        stateLock.unlock()
        onStateChanged?()
        return ok
    }

    /// Raises or lowers the curtain. The windows are built before this returns, so
    /// `privacyCurtainActive` reflects the screens that are really covered.
    func setPrivacyCurtain(_ enabled: Bool) {
        stateLock.lock()
        _privacyCurtainActive = enabled
        stateLock.unlock()

        let work: () -> Void = { [weak self] in
            guard let self else { return }
            self.rebuildCurtainWindowsOnMain()
            self.onStateChanged?()
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
    }

    /// Main thread only. Covers every current screen when the curtain is wanted, else removes it.
    private func rebuildCurtainWindowsOnMain() {
        stateLock.lock()
        let wanted = _privacyCurtainActive
        stateLock.unlock()

        let old = curtainWindows
        var fresh: [NSWindow] = []
        let screens = wanted ? NSScreen.screens : []
        for screen in screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.backgroundColor = .black
            win.isOpaque = true
            win.level = .screenSaver
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            // Remote clicks are injected as CGEvents at the cursor; a curtain that took mouse
            // events would swallow them. Locking the session on disconnect covers local use.
            win.ignoresMouseEvents = true
            // Exclude curtain from ScreenCaptureKit stream so remote client sees full desktop
            win.sharingType = .none
            win.setFrame(screen.frame, display: true)
            win.orderFrontRegardless()
            fresh.append(win)
        }
        // New windows go up before the old ones come down, so a rebuild never shows the desktop.
        for w in old {
            w.orderOut(nil)
        }
        curtainWindows = fresh

        stateLock.lock()
        _curtainCoveredScreens = fresh.filter { $0.isVisible }.count
        _curtainScreenCount = screens.count
        stateLock.unlock()

        if !fresh.isEmpty {
            onCurtainWindowsCreated?()
        }
    }

    // MARK: - Session lock (used when the last viewer leaves with the curtain up)

    /// Asks macOS to lock the login session. Returns false when no lock method was available.
    /// Whether the lock took effect is checked separately with `isSessionLocked()`.
    @discardableResult
    func requestSessionLock() -> Bool {
        // The same call the menu bar's "Lock Screen" item makes. Private, so it is looked up at
        // run time and its absence is handled.
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY) {
            defer { dlclose(handle) }
            if let sym = dlsym(handle, "SACLockScreenImmediate") {
                typealias LockFn = @convention(c) () -> Int32
                let lock = unsafeBitCast(sym, to: LockFn.self)
                if lock() == 0 {
                    return true
                }
            }
        }
        // Fallback: the Control-Command-Q shortcut, which needs the Accessibility grant.
        guard AXIsProcessTrusted() else { return false }
        return sendCombo(key: "q", modifiers: ["ctrl", "cmd"])
    }

    /// Whether the console session is currently showing the lock screen.
    func isSessionLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = info["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let locked = info["CGSSessionScreenIsLocked"] as? NSNumber { return locked.boolValue }
        return false
    }

    // MARK: - displayplacer presets (validated arguments, allow-listed binary)

    static let maxDisplayPresetArgs = 16
    static let maxDisplayPresetArgLength = 512

    /// One whitespace-separated token of a displayplacer display spec, e.g. `res:1920x1080`.
    private static let displayplacerTokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\A(?:id:[A-Za-z0-9-]{1,64}(?:\+[A-Za-z0-9-]{1,64}){0,15}"#
            + #"|res:[0-9]{3,5}x[0-9]{3,5}"#
            + #"|hz:[0-9]{1,3}(?:\.[0-9]{1,3})?"#
            + #"|color_depth:[0-9]{1,2}"#
            + #"|enabled:(?:true|false)"#
            + #"|scaling:(?:on|off)"#
            + #"|origin:\(-?[0-9]{1,6},-?[0-9]{1,6}\)"#
            + #"|degree:(?:0|90|180|270)"#
            + #"|mode:[0-9]{1,4}"#
            + #"|quiet:(?:true|false))\z"#
    )

    private static let presetNameRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\A[A-Za-z0-9][A-Za-z0-9 _.-]{0,47}\z"#
    )

    private static func fullyMatches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex = regex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func isValidDisplayPresetName(_ name: String) -> Bool {
        fullyMatches(presetNameRegex, name)
    }

    /// Validates preset arguments against the displayplacer display-spec grammar. Every argument
    /// must be one spec that starts with `id:` and consists only of the known `key:value` tokens,
    /// so nothing that looks like an option (leading `-`), a path or a shell fragment can reach
    /// the child process. Returns nil when valid, otherwise a human-readable reason.
    static func validateDisplayplacerArgs(_ args: [String]) -> String? {
        guard !args.isEmpty else {
            return "Preset args must be a non-empty array of displayplacer display specs."
        }
        guard args.count <= maxDisplayPresetArgs else {
            return "Too many display specs (maximum \(maxDisplayPresetArgs))."
        }
        for (i, arg) in args.enumerated() {
            let label = "args[\(i)]"
            guard !arg.isEmpty, arg.utf8.count <= maxDisplayPresetArgLength else {
                return "\(label) must be 1-\(maxDisplayPresetArgLength) bytes long."
            }
            let tokens = arg.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let first = tokens.first, first.hasPrefix("id:") else {
                return "\(label) must start with 'id:<screen id>'."
            }
            var seenKeys = Set<String>()
            for token in tokens {
                guard fullyMatches(displayplacerTokenRegex, token) else {
                    return "\(label) contains an unsupported token (allowed: id, res, hz, color_depth, enabled, scaling, origin, degree, mode, quiet)."
                }
                let key = String(token.prefix(while: { $0 != ":" }))
                guard seenKeys.insert(key).inserted else {
                    return "\(label) repeats the '\(key):' token."
                }
            }
        }
        return nil
    }

    /// How long one `displayplacer list` result is reused. Status, displays and diagnostics
    /// requests each inspect displayplacer, and every run blocks the server queue; a successful
    /// preset apply clears the cache because the layout changed.
    static let displayplacerListCacheSeconds: TimeInterval = 3

    private struct DisplayplacerListing {
        let path: String
        let ids: [String]
        let currentCommand: String
        let timedOut: Bool
        let at: Date
    }

    private let displayplacerCacheLock = NSLock()
    private var displayplacerCache: DisplayplacerListing?

    private func invalidateDisplayplacerCache() {
        displayplacerCacheLock.lock()
        displayplacerCache = nil
        displayplacerCacheLock.unlock()
    }

    /// Runs `displayplacer list` (or reuses a result younger than
    /// `displayplacerListCacheSeconds` for the same binary) and parses it.
    private func displayplacerListing(bin: String) -> DisplayplacerListing {
        displayplacerCacheLock.lock()
        if let cached = displayplacerCache, cached.path == bin,
           Date().timeIntervalSince(cached.at) < Self.displayplacerListCacheSeconds {
            displayplacerCacheLock.unlock()
            return cached
        }
        displayplacerCacheLock.unlock()

        var ids: [String] = []
        var currentCommand = ""
        var listTimedOut = false
        var ran = false
        do {
            let result = try HelperProcess.run(bin, arguments: ["list"], timeout: Self.displayplacerListTimeout, includeStandardError: false)
            ran = true
            listTimedOut = result.timedOut
            if let out = String(data: result.output, encoding: .utf8) {
                for rawLine in out.split(separator: "\n") {
                    let line = String(rawLine)
                    if let r = line.range(of: "Persistent screen id: ") {
                        let id = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !id.isEmpty && !ids.contains(id) {
                            ids.append(id)
                        }
                    } else if line.trimmingCharacters(in: .whitespaces).hasPrefix("displayplacer ") {
                        currentCommand = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        } catch {}

        let listing = DisplayplacerListing(path: bin, ids: ids, currentCommand: currentCommand, timedOut: listTimedOut, at: Date())
        // Only complete answers are reused; a timeout or launch failure is retried next time.
        if ran && !listTimedOut {
            displayplacerCacheLock.lock()
            displayplacerCache = listing
            displayplacerCacheLock.unlock()
        }
        return listing
    }

    /// Queries currently connected persistent screen IDs via `displayplacer list`.
    func inspectDisplayplacer() -> [String: Any] {
        let resolution = BookCastConfigStore.shared.resolveDisplayplacer()
        let bin = resolution.path
        guard !bin.isEmpty else {
            return [
                "installed": false,
                "path": "",
                "custom_path_ignored": resolution.ignoredCustomPath,
                "untrusted_paths": resolution.untrustedPaths,
                "persistent_ids": [] as [String],
                "configured_presets": Array(BookCastConfigStore.shared.displayPresets().keys).sorted(),
            ]
        }

        let listing = displayplacerListing(bin: bin)
        var info: [String: Any] = [
            "installed": true,
            "path": bin,
            "custom_path_ignored": resolution.ignoredCustomPath,
            "persistent_ids": listing.ids,
            "current_command": listing.currentCommand,
            "configured_presets": Array(BookCastConfigStore.shared.displayPresets().keys).sorted(),
        ]
        if listing.timedOut {
            info["error"] = "displayplacer list did not finish within \(Int(Self.displayplacerListTimeout)) s and was stopped."
        }
        return info
    }

    /// Deadlines for displayplacer runs. Applying a layout can take a few seconds while macOS
    /// reconfigures displays; listing should be near-instant.
    static let displayplacerListTimeout: TimeInterval = 5
    static let displayplacerApplyTimeout: TimeInterval = 20

    /// The quoted display specs of the `displayplacer "id:..." "id:..."` command that
    /// `displayplacer list` prints for the current layout.
    static func parseDisplayplacerCommand(_ command: String) -> [String] {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("displayplacer "),
              let regex = try? NSRegularExpression(pattern: #""([^"]+)""#) else { return [] }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.matches(in: trimmed, options: [], range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: trimmed) else { return nil }
            let spec = trimmed[r].trimmingCharacters(in: .whitespacesAndNewlines)
            return spec.isEmpty ? nil : spec
        }
    }

    /// The persistent ID of the main display (the spec at origin (0,0)) in the current layout.
    static func mainDisplayID(inSpecs specs: [String]) -> String? {
        for spec in specs {
            let tokens = spec.split(separator: " ", omittingEmptySubsequences: true)
            if tokens.contains("origin:(0,0)"), let first = tokens.first, first.hasPrefix("id:") {
                let id = String(first.dropFirst(3))
                if !id.isEmpty { return id }
            }
        }
        return nil
    }

    private func extractPersistentID(from arg: String) -> String? {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("id:") else { return nil }
        let rest = trimmed.dropFirst(3)
        let id = rest.prefix(while: { !$0.isWhitespace })
        return id.isEmpty ? nil : String(id)
    }

    private func normalizeOriginToZero(_ arg: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"origin:\([^)]+\)"#) else {
            return arg
        }
        let range = NSRange(arg.startIndex..<arg.endIndex, in: arg)
        return regex.stringByReplacingMatches(in: arg, options: [], range: range, withTemplate: "origin:(0,0)")
    }

    /// Applies a saved display preset from `~/.config/bookcast/config.json`, filtering automatically to
    /// currently attached persistent screen IDs across docked, undocked, and clamshell topologies.
    /// Only saved presets run: there is no caller-supplied argument override, and stored arguments are
    /// re-validated against the displayplacer grammar before anything is executed.
    func applyDisplayPreset(_ preset: String) -> (Bool, String) {
        let outcome = applyDisplayPresetOutcome(preset)
        return (outcome.ok, outcome.detail)
    }

    /// Result of applying a display preset. `preset` is the preset that was requested (after
    /// defaulting an empty name to "desk"), whether or not it was applied; `error` is a stable
    /// code on failure, shared with bookcast_mcp.py.
    struct DisplayPresetOutcome {
        let ok: Bool
        let preset: String
        let detail: String
        let error: String?
    }

    func applyDisplayPresetOutcome(_ preset: String) -> DisplayPresetOutcome {
        let normName = preset.trimmingCharacters(in: .whitespacesAndNewlines)
        let presetKey = normName.isEmpty ? "desk" : normName
        func failure(_ error: String, _ detail: String) -> DisplayPresetOutcome {
            DisplayPresetOutcome(ok: false, preset: presetKey, detail: detail, error: error)
        }

        let resolution = BookCastConfigStore.shared.resolveDisplayplacer()
        let bin = resolution.path
        guard !bin.isEmpty else {
            if !resolution.untrustedPaths.isEmpty {
                return failure("displayplacer_untrusted_location", "displayplacer at \(resolution.untrustedPaths.joined(separator: ", ")) is in a user-writable location and was not run. To allow it, set \"displayplacer_allow_user_writable\": true in ~/.config/bookcast/config.json on the Mac.")
            }
            return failure("displayplacer_not_found", "displayplacer not found in a supported location (\(BookCastConfigStore.displayplacerAllowedPaths.joined(separator: ", "))); install via 'brew install displayplacer'")
        }

        let info = inspectDisplayplacer()
        let attachedList = (info["persistent_ids"] as? [String]) ?? []
        let attached = Set(attachedList)
        let currentSpecs = Self.parseDisplayplacerCommand((info["current_command"] as? String) ?? "")
        let currentLayoutUsable = !currentSpecs.isEmpty && Self.validateDisplayplacerArgs(currentSpecs) == nil
        stateLock.lock()
        let layoutBeforePresets = _layoutBeforePresets
        stateLock.unlock()

        var rawArgs: [String] = []
        var restoringLayout = false
        let presets = BookCastConfigStore.shared.displayPresets()
        if let entry = presets[presetKey] ?? presets[presetKey.lowercased()],
           let arr = entry["args"] as? [String], !arr.isEmpty {
            rawArgs = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let problem = Self.validateDisplayplacerArgs(rawArgs) {
                return failure("invalid_preset_args", "Display preset '\(presetKey)' was not applied: \(problem) Fix display_presets in ~/.config/bookcast/config.json.")
            }
        } else if presetKey.lowercased() == "desk" {
            // An unsaved 'desk' puts back the layout from before the first preset BookCast applied.
            if let saved = layoutBeforePresets {
                rawArgs = saved
                restoringLayout = true
            }
        }

        // Filter configured args to currently attached displays so multi-monitor presets adapt cleanly when undocked
        var args: [String] = []
        if !rawArgs.isEmpty {
            for a in rawArgs {
                if let pid = extractPersistentID(from: a) {
                    if attached.contains(pid) {
                        args.append(a)
                    }
                } else {
                    args.append(a)
                }
            }
            if args.count == 1 && rawArgs.count > 1 {
                args[0] = normalizeOriginToZero(args[0])
            }
        } else if presetKey.lowercased() == "phone",
                  layoutBeforePresets != nil || currentLayoutUsable,
                  let primaryID = Self.mainDisplayID(inSpecs: currentSpecs).flatMap({ attached.contains($0) ? $0 : nil }) ?? attachedList.first {
            // Zero-config mobile fallback for the main display. Used only when the current layout can
            // be remembered, so an unsaved 'desk' can put it back.
            args = [
                "id:\(primaryID) res:1920x1080 hz:60 color_depth:8 enabled:true scaling:on origin:(0,0) degree:0"
            ]
        }

        guard !args.isEmpty else {
            let hintIds = attachedList.isEmpty
                ? "No physical displays detected (use bookcast_virtual_display in clamshell/headless mode)."
                : "Attached display IDs: \(attachedList.joined(separator: ", ")). Save custom display_presets['\(presetKey)'].args in ~/.config/bookcast/config.json (see `displayplacer list`)."
            // A saved preset whose displays are all detached is distinct from no preset at all
            let code = rawArgs.isEmpty ? "preset_not_configured" : "preset_displays_not_attached"
            return failure(code, "No matching display preset arguments for '\(presetKey)'. \(hintIds)")
        }

        // Final gate on exactly what is handed to the child process (also covers the built-in fallback)
        if let problem = Self.validateDisplayplacerArgs(args) {
            return failure("invalid_preset_args", "Display preset '\(presetKey)' was not applied: \(problem)")
        }

        // Remember the layout as it is before BookCast changes it for the first time. Kept only
        // when it passes the same grammar check, since it is handed to displayplacer later.
        if !restoringLayout, currentLayoutUsable {
            stateLock.lock()
            if _layoutBeforePresets == nil {
                _layoutBeforePresets = currentSpecs
            }
            stateLock.unlock()
        }

        do {
            let result = try HelperProcess.run(bin, arguments: args, timeout: Self.displayplacerApplyTimeout)
            // Any run may have changed the layout (a timed-out one partly), so list afresh next time
            invalidateDisplayplacerCache()
            let msg = String(decoding: result.output, as: UTF8.self)
            if result.timedOut {
                return failure("helper_timeout", "displayplacer did not finish within \(Int(Self.displayplacerApplyTimeout)) s and was stopped; the display layout may be partly applied.")
            }
            if result.status == 0 {
                stateLock.lock()
                _activePreset = presetKey
                stateLock.unlock()
                onStateChanged?()
                let what = restoringLayout ? "Restored the display layout from before the first preset" : "Applied preset '\(presetKey)'"
                return DisplayPresetOutcome(ok: true, preset: presetKey, detail: "\(what) (\(args.count) display\(args.count == 1 ? "" : "s"))", error: nil)
            }
            // Helper output reaches the agent; keep it short
            return failure("displayplacer_failed", "displayplacer exit \(result.status): \(String(msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2000)))")
        } catch {
            return failure("displayplacer_failed", error.localizedDescription)
        }
    }

    func saveDisplayPreset(name: String, args: [String], description: String? = nil) -> (Bool, String) {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidDisplayPresetName(key) else {
            return (false, "Preset name must be 1-48 characters: letters, digits, space, '_', '.', '-' (starting with a letter or digit)")
        }
        let cleaned = args.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let problem = Self.validateDisplayplacerArgs(cleaned) {
            return (false, problem)
        }
        do {
            try BookCastConfigStore.shared.update { cfg in
                var presets = (cfg["display_presets"] as? [String: Any]) ?? [:]
                var entry: [String: Any] = ["args": cleaned]
                if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                    entry["description"] = String(desc.prefix(200))
                }
                presets[key] = entry
                cfg["display_presets"] = presets
            }
        } catch {
            return (false, "Display preset '\(key)' was not saved: \(error)")
        }
        onStateChanged?()
        return (true, "Saved display preset '\(key)' (\(cleaned.count) display spec\(cleaned.count == 1 ? "" : "s"))")
    }

    private func flagsFrom(_ mods: [String]) -> CGEventFlags {
        var f: CGEventFlags = []
        for m in mods {
            switch m.lowercased() {
            case "cmd", "meta", "command", "super": f.insert(.maskCommand)
            case "opt", "alt", "option": f.insert(.maskAlternate)
            case "ctrl", "control": f.insert(.maskControl)
            case "shift": f.insert(.maskShift)
            default: break
            }
        }
        return f
    }

    /// Resolves a key event to a macOS virtual key code. The browser's `KeyboardEvent.code` (the
    /// physical key position) wins: Shift+Digit1 then types `!` through the Mac's own layout,
    /// exactly as a keyboard plugged into the Mac would. Without a known `code` the named or
    /// unshifted US character in `key` is looked up instead.
    static func resolveKeyCode(key: String, code: String?) -> CGKeyCode? {
        if let code, let vk = physicalKeyCodeMap[code] { return vk }
        return keyCodeMap[key.lowercased()]
    }

    /// Browser key names that carry no character and need no "unsupported" notice: IME
    /// composition, dead keys and keys the browser could not identify.
    static let silentKeyNames: Set<String> = ["Unidentified", "Process", "Dead", "Compose"]

    /// The text to type for a key event that has no virtual key code: a single printable
    /// character pressed without Command, Control or Option (with one of those it is a
    /// shortcut, which the Unicode path cannot express). Nil when the key is not such a character.
    static func unicodeFallbackText(key: String, modifiers: [String]) -> String? {
        guard key.count == 1,
              key.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) })
        else { return nil }
        let shortcutModifiers: Set<String> = ["cmd", "meta", "command", "super", "ctrl", "control", "opt", "alt", "option"]
        if modifiers.contains(where: { shortcutModifiers.contains($0.lowercased()) }) { return nil }
        return key
    }

    /// Browser `KeyboardEvent.code` values to macOS virtual key codes (kVK_* in HIToolbox's
    /// Events.h). Letter, digit and punctuation codes name physical positions on a US ANSI
    /// keyboard; the Mac's active input source decides which character each one produces.
    static let physicalKeyCodeMap: [String: CGKeyCode] = [
        "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7,
        "KeyC": 8, "KeyV": 9, "IntlBackslash": 10, "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14,
        "KeyR": 15, "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19, "Digit3": 20, "Digit4": 21,
        "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
        "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32, "BracketLeft": 33,
        "KeyI": 34, "KeyP": 35, "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40,
        "Semicolon": 41, "Backslash": 42, "Comma": 43, "Slash": 44, "KeyN": 45, "KeyM": 46,
        "Period": 47, "Tab": 48, "Space": 49, "Backquote": 50, "Backspace": 51, "Escape": 53,
        "MetaRight": 54, "OSRight": 54, "MetaLeft": 55, "OSLeft": 55, "ShiftLeft": 56,
        "CapsLock": 57, "AltLeft": 58, "ControlLeft": 59, "ShiftRight": 60, "AltRight": 61,
        "ControlRight": 62, "F17": 64, "NumpadDecimal": 65, "NumpadMultiply": 67, "NumpadAdd": 69,
        "NumLock": 71, "AudioVolumeUp": 72, "AudioVolumeDown": 73, "AudioVolumeMute": 74,
        "NumpadDivide": 75, "NumpadEnter": 76, "NumpadSubtract": 78, "F18": 79, "F19": 80,
        "NumpadEqual": 81, "Numpad0": 82, "Numpad1": 83, "Numpad2": 84, "Numpad3": 85,
        "Numpad4": 86, "Numpad5": 87, "Numpad6": 88, "Numpad7": 89, "F20": 90, "Numpad8": 91,
        "Numpad9": 92, "IntlYen": 93, "IntlRo": 94, "NumpadComma": 95, "F5": 96, "F6": 97,
        "F7": 98, "F3": 99, "F8": 100, "F9": 101, "Lang2": 102, "F11": 103, "Lang1": 104,
        "F13": 105, "F16": 106, "F14": 107, "F10": 109, "F12": 111, "F15": 113, "Help": 114,
        "Insert": 114, "Home": 115, "PageUp": 116, "Delete": 117, "F4": 118, "End": 119, "F2": 120,
        "PageDown": 121, "F1": 122, "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125,
        "ArrowUp": 126,
    ]

    /// Named keys and unshifted US characters, as the agent API, the PWA's key bar and older
    /// clients send them. "delete" is the Mac's Delete key (Backspace, 51); forward delete is
    /// "forwarddelete" (117), which is what the PWA sends for the browser's `Delete` key.
    static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "enter": 36, "return": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, " ": 49, "space": 49, "`": 50, "backspace": 51, "delete": 51,
        "escape": 53, "esc": 53, "forwarddelete": 117,
        "arrowleft": 123, "left": 123, "arrowright": 124, "right": 124,
        "arrowdown": 125, "down": 125, "arrowup": 126, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "cmd": 55, "meta": 55, "shift": 56, "opt": 58, "alt": 58, "ctrl": 59, "control": 59,
    ]
}
