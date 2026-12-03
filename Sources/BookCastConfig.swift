import Foundation
import Security

/// Thread-safe configuration, token resolution, and AI agent safety guardrails for BookCast.
/// Reads and writes `~/.config/bookcast/config.json` (overridable via `BOOKCAST_CONFIG`).
final class BookCastConfigStore: @unchecked Sendable {
    static let shared = BookCastConfigStore()
    static let version = "1.2.0"

    private let lock = NSLock()
    private var cached: [String: Any] = [:]
    private var loaded = false
    private let configURLOverride: URL?

    /// `configURL` pins the store to one file and bypasses `BOOKCAST_CONFIG` (used by tests).
    /// The shared instance passes nil and resolves the path from the environment.
    init(configURL: URL? = nil) {
        self.configURLOverride = configURL
    }

    var configURL: URL {
        if let configURLOverride {
            return configURLOverride
        }
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/bookcast/config.json")
    }

    static var defaultBundleID: String {
        if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
            return bid
        }
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_BUNDLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        let cfg = shared.loadRaw()
        if let bid = cfg["bundle_id"] as? String, !bid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return bid.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "dev.bookcast.app"
    }

    static var defaults: [String: Any] {
        [
            "host_name": "",
            "bundle_id": "dev.bookcast.app",
            "port": 18790,
            "default_codec": "h264",
            "default_width": 1600,
            "default_height": 900,
            "default_fps": 60,
            "default_bitrate_mbps": 10.0,
            "default_sharp_text": false,
            "default_audio_enabled": false,
            "adaptive_bitrate": true,
            "default_virtual_display_profile": "phone",
            "displayplacer_path": "",
            "displayplacer_allow_user_writable": false,
            "display_presets": [
                "phone": [
                    "description": "Mobile-friendly HiDPI 1080p @ 120Hz preset",
                    "args": [] as [String],
                ],
                "desk": [
                    "description": "Native desktop monitor layout preset",
                    "args": [] as [String],
                ],
            ],
            "remote_view_only": false,
            "agent_mcp_enabled": true,
            "agent_allow_input": false,
            "agent_allow_clipboard_read": false,
            "agent_remote_token": "",
            "agent_allowed_hosts": defaultAgentAllowedHosts,
        ]
    }

    /// Host names (besides 127.0.0.1, localhost and [::1], which are always accepted) that agent
    /// routes answer to. `*.suffix` matches any sub-domain. The default covers `tailscale serve`,
    /// which forwards the original `<machine>.<tailnet>.ts.net` Host header.
    static let defaultAgentAllowedHosts: [String] = ["*.ts.net"]

    func loadRaw(forceReload: Bool = false) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if loaded && !forceReload {
            return cached
        }
        var merged = Self.defaults
        let url = configURL
        if let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (k, v) in obj {
                merged[k] = v
            }
        }
        cached = merged
        loaded = true
        return merged
    }

    @discardableResult
    func update(_ mutate: (inout [String: Any]) -> Void) -> [String: Any] {
        lock.lock()
        var current = loaded ? cached : Self.defaults
        if !loaded {
            if let data = try? Data(contentsOf: configURL),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for (k, v) in obj {
                    current[k] = v
                }
            }
        }
        mutate(&current)
        cached = current
        loaded = true
        let url = configURL
        lock.unlock()

        saveToDisk(current, at: url)
        return current
    }

    private func saveToDisk(_ dict: [String: Any], at url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return
        }
        var out = data
        out.append(0x0A)
        try? out.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Top-level config keys whose values the agent API may return. Everything else (including
    /// `agent_remote_token` and any key BookCast does not know) is masked, so a secret saved under
    /// an unexpected name is never handed to an agent. Values of listed keys still go through the
    /// name-based `redactSecrets` pass. Keep in step with PUBLIC_CONFIG_KEYS in bookcast_mcp.py.
    static let publicConfigKeys: Set<String> = [
        "host_name", "bundle_id", "port",
        "default_codec", "default_width", "default_height", "default_fps", "default_bitrate_mbps",
        "default_sharp_text", "default_audio_enabled", "adaptive_bitrate", "default_virtual_display_profile",
        "displayplacer_path", "displayplacer_allow_user_writable", "display_presets", "remote_view_only",
        "agent_mcp_enabled", "agent_allow_input", "agent_allow_clipboard_read", "agent_allowed_hosts",
    ]

    static let redactedPlaceholder = "***REDACTED***"

    func sanitizedConfig() -> [String: Any] {
        Self.sanitize(loadRaw(forceReload: true))
    }

    /// Allow-list redaction used for every config value returned through the agent API.
    static func sanitize(_ raw: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in raw {
            if publicConfigKeys.contains(k) {
                out[k] = redactNested(v)
            } else if v is NSNull || ((v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false) {
                out[k] = ""
            } else {
                out[k] = redactedPlaceholder
            }
        }
        return out
    }

    /// `config_path` as shown to agents: under the home directory it is written as `~/...`, so the
    /// macOS account name is not disclosed.
    static func displayPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if !home.isEmpty, home != "/", path == home || path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    var displayConfigPath: String {
        Self.displayPath(configURL)
    }

    static func redactSecrets(_ obj: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in obj {
            let lower = k.lowercased()
            if lower.contains("token") || lower.contains("secret") || lower.contains("password") || lower.contains("api_key") {
                if let s = v as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out[k] = "***REDACTED***"
                } else {
                    out[k] = ""
                }
            } else {
                out[k] = redactNested(v)
            }
        }
        return out
    }

    /// Redacts dictionaries nested at any depth, including inside arrays (same as the Python
    /// server's `redact_secrets`).
    private static func redactNested(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            return redactSecrets(dict)
        }
        if let array = value as? [Any] {
            return array.map { redactNested($0) }
        }
        return value
    }

    // MARK: - Typed Accessors

    func resolvedHostName() -> String {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_HOST_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        let cfg = loadRaw()
        if let custom = (cfg["host_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let local = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !local.isEmpty {
            return local
        }
        return "Mac"
    }

    func resolvedPort() -> UInt16 {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let p = UInt16(env), p > 0 {
            return p
        }
        let cfg = loadRaw()
        if let p = cfg["port"] as? Int, p > 0, p <= 65535 {
            return UInt16(p)
        }
        if let p = cfg["port"] as? Double, p > 0, p <= 65535 {
            return UInt16(Int(p.rounded()))
        }
        return 18790
    }

    func isAgentMcpEnabled() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_MCP_ENABLED"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return (cfg["agent_mcp_enabled"] as? Bool) ?? true
    }

    func isAgentInputAllowed() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_ALLOW_INPUT"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return (cfg["agent_allow_input"] as? Bool) ?? false
    }

    /// Owner opt-in for `bookcast_clipboard(action="get")` (default off): whatever was last copied on
    /// the Mac (passwords, keys) would otherwise go to the agent's model provider. Read-only through
    /// the agent API, like `agent_allow_input`.
    func isAgentClipboardReadAllowed() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_ALLOW_CLIPBOARD_READ"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return (cfg["agent_allow_clipboard_read"] as? Bool) ?? false
    }

    /// Whether the encoder bitrate follows viewer congestion feedback (default on). When off
    /// the encoder stays at the configured bitrate.
    func isAdaptiveBitrateEnabled() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_ADAPTIVE_BITRATE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return (cfg["adaptive_bitrate"] as? Bool) ?? true
    }

    /// Owner opt-in (default off) that makes PWA WebSocket sessions view-only: the stream and its
    /// settings work, but input, clipboard, display, curtain and keep-awake commands are refused.
    /// Read when a session connects. Applies to every token holder (per-token roles need per-device
    /// tokens). Not writable through the agent API.
    func isRemoteViewOnly() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_VIEW_ONLY"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return (cfg["remote_view_only"] as? Bool) ?? false
    }

    func agentRemoteToken() -> String {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        let cfg = loadRaw(forceReload: true)
        return (cfg["agent_remote_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Extra Host header names accepted on agent routes (DNS-rebinding defence), from
    /// `BOOKCAST_AGENT_ALLOWED_HOSTS` (comma-separated) or `agent_allowed_hosts` in config.
    /// Set on the Mac only; the agent API cannot write it.
    func agentAllowedHosts() -> [String] {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_ALLOWED_HOSTS"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        let cfg = loadRaw(forceReload: true)
        if let list = cfg["agent_allowed_hosts"] as? [Any] {
            return list.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return Self.defaultAgentAllowedHosts
    }

    /// Fixed allow-list of locations the `displayplacer` helper may be launched from
    /// (Homebrew arm64 / Intel, MacPorts, system). BookCast never executes a free-form path:
    /// `DISPLAYPLACER_BIN` and the `displayplacer_path` config key can only pick one of these
    /// entries, and neither is writable through the agent API.
    static let displayplacerAllowedPaths: [String] = [
        "/opt/homebrew/bin/displayplacer",
        "/usr/local/bin/displayplacer",
        "/opt/local/bin/displayplacer",
        "/usr/bin/displayplacer",
    ]

    /// True when `path`, the file it links to, and every directory above either of them are owned
    /// by root and not writable by group or others. A helper that passes cannot be swapped by
    /// same-user software, so launching it does not lend BookCast's Screen Recording and
    /// Accessibility grants to code the user never approved.
    static func isProtectedHelperPath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var items: [String] = []
        for start in [path, resolved] {
            var current = start
            while true {
                if !items.contains(current) { items.append(current) }
                if current == "/" { break }
                let parent = (current as NSString).deletingLastPathComponent
                current = parent.isEmpty ? "/" : parent
            }
        }
        let fm = FileManager.default
        for item in items {
            guard let attrs = try? fm.attributesOfItem(atPath: item),
                  let owner = (attrs[.ownerAccountID] as? NSNumber)?.intValue,
                  let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
                return false
            }
            let isSymlink = (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
            // A symlink's own mode bits are not used for access checks; its directory is checked
            if owner != 0 || (!isSymlink && (perms & 0o022) != 0) {
                return false
            }
        }
        return true
    }

    /// Owner opt-in (config file only, read-only through the agent API) to launch a displayplacer
    /// that lives in a user-writable location such as a Homebrew prefix. Off by default.
    func isUserWritableDisplayplacerAllowed() -> Bool {
        (loadRaw()["displayplacer_allow_user_writable"] as? Bool) ?? false
    }

    /// Resolves the displayplacer binary. `ignoredCustomPath` is true when `DISPLAYPLACER_BIN`
    /// or `displayplacer_path` names a location outside the allow-list (it is then not used).
    /// `untrustedPaths` lists installed copies that were skipped because their file or a parent
    /// directory is user-writable and `displayplacer_allow_user_writable` is not set.
    func resolveDisplayplacer() -> (path: String, ignoredCustomPath: Bool, untrustedPaths: [String]) {
        let fm = FileManager.default
        let allowUserWritable = isUserWritableDisplayplacerAllowed()
        var untrusted: [String] = []
        func usable(_ candidate: String) -> Bool {
            guard fm.isExecutableFile(atPath: candidate) else { return false }
            if allowUserWritable || Self.isProtectedHelperPath(candidate) { return true }
            if !untrusted.contains(candidate) { untrusted.append(candidate) }
            return false
        }
        var requested: [String] = []
        if let env = ProcessInfo.processInfo.environment["DISPLAYPLACER_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            requested.append(env)
        }
        let cfg = loadRaw()
        if let configured = (cfg["displayplacer_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty {
            requested.append((configured as NSString).expandingTildeInPath)
        }
        var ignored = false
        var resolved = ""
        for candidate in requested {
            guard Self.displayplacerAllowedPaths.contains(candidate) else {
                ignored = true
                continue
            }
            if resolved.isEmpty, usable(candidate) {
                resolved = candidate
            }
        }
        if resolved.isEmpty {
            for path in Self.displayplacerAllowedPaths where usable(path) {
                resolved = path
                break
            }
        }
        return (resolved, ignored, untrusted)
    }

    /// Tailscale's CLI is only run from the app bundle, and only when its code signature is valid
    /// and issued to Tailscale Inc.: the Developer ID build (Apple team W5364U7YZB in the leaf
    /// certificate) or the Mac App Store build (Apple's shared App Store leaf, so matched by its
    /// bundle identifier plus the App Store marker). Homebrew or `~/.local/bin` copies are
    /// user-writable and are never executed. Keep in step with TAILSCALE_CODE_REQUIREMENT in bookcast_mcp.py.
    static let tailscaleAppExecutable = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    static let tailscaleCodeRequirement =
        "anchor apple generic and (certificate leaf[subject.OU] = \"W5364U7YZB\" or " +
        "(identifier \"io.tailscale.ipn.macos\" and certificate leaf[field.1.2.840.113635.100.6.1.9] exists))"

    /// Validates the code signature of the bundle or binary at `path` against a code requirement.
    static func satisfiesCodeRequirement(path: String, requirement: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, SecCSFlags(), &parsed) == errSecSuccess,
              let req = parsed else {
            return false
        }
        return SecStaticCodeCheckValidity(code, SecCSFlags(), req) == errSecSuccess
    }

    func displayplacerPath() -> String {
        resolveDisplayplacer().path
    }

    func displayPresets() -> [String: [String: Any]] {
        let cfg = loadRaw(forceReload: true)
        return (cfg["display_presets"] as? [String: [String: Any]]) ?? [:]
    }

    func defaultStreamConfig() -> StreamConfig {
        let cfg = loadRaw()
        var sc = StreamConfig()
        if let c = (cfg["default_codec"] as? String)?.lowercased(), c == "h264" || c == "hevc" {
            sc.codec = c
        }
        if let w = Self.intVal(cfg["default_width"]) {
            sc.width = max(0, min(3840, w))
        }
        if let h = Self.intVal(cfg["default_height"]) {
            sc.height = max(0, min(2160, h))
        }
        if let fps = Self.intVal(cfg["default_fps"]) {
            sc.fps = max(15, min(120, fps))
        }
        if let br = Self.doubleVal(cfg["default_bitrate_mbps"]) {
            sc.bitrateMbps = max(1.5, min(50.0, br))
        }
        if let st = cfg["default_sharp_text"] as? Bool {
            sc.sharpText = st
        }
        if let au = cfg["default_audio_enabled"] as? Bool {
            sc.audioEnabled = au
        }
        return sc
    }

    // MARK: - Token Resolution

    struct ResolvedToken {
        let value: String
        let source: String
    }

    func loadOrCreateAuthToken() -> ResolvedToken {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return ResolvedToken(value: env, source: "env:BOOKCAST_TOKEN")
        }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let primaryURL = home.appendingPathComponent(".config/bookcast/token")
        if let s = try? String(contentsOf: primaryURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return ResolvedToken(value: s, source: "~/.config/bookcast/token")
        }

        // Backward-compatible fallback for existing installations sharing a mesh token
        let fallbackURL = home.appendingPathComponent(".config/antigravity-mesh/token")
        if let s = try? String(contentsOf: fallbackURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return ResolvedToken(value: s, source: "~/.config/antigravity-mesh/token")
        }

        // First-run zero-friction secure token generation (32 random bytes -> 64 hex chars, 0600)
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let generated: String
        if status == errSecSuccess {
            generated = bytes.map { String(format: "%02x", $0) }.joined()
        } else {
            generated = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        }
        try? fm.createDirectory(at: primaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (generated + "\n").write(to: primaryURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: primaryURL.path)
        fputs("[BookCast] Generated new 256-bit auth token at ~/.config/bookcast/token (chmod 600)\n", stderr)
        return ResolvedToken(value: generated, source: "~/.config/bookcast/token (auto-generated)")
    }

    /// Bound applied to doubles before they become `Int`. `Int(Double)` traps when the value is
    /// not representable (JSON allows exponents such as 1e300), so values are clamped to a range
    /// far outside every caller's own limits; each caller still clamps to its real range.
    static let intConversionLimit: Double = 1_000_000_000

    /// Rounds a double to `Int` without trapping: nil for NaN/infinity, clamped otherwise.
    static func safeInt(_ d: Double) -> Int? {
        guard d.isFinite else { return nil }
        return Int(max(-intConversionLimit, min(intConversionLimit, d.rounded())))
    }

    static func intVal(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return safeInt(d) }
        if let s = any as? String {
            let t = s.trimmingCharacters(in: .whitespaces)
            if let i = Int(t) { return i }
            if let d = Double(t) { return safeInt(d) }
        }
        return nil
    }

    static func doubleVal(_ any: Any?) -> Double? {
        if let d = any as? Double { return d.isFinite ? d : nil }
        if let i = any as? Int { return Double(i) }
        if let s = any as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite { return d }
        return nil
    }
}
