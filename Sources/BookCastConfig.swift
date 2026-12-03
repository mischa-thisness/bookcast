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
    private let credentialsDirectoryOverride: URL?

    /// `configURL` pins the store to one file and bypasses `BOOKCAST_CONFIG`, and
    /// `credentialsDirectory` replaces `~/.config/bookcast` for the token files (both used by tests).
    /// The shared instance passes nil and resolves the paths from the environment and home folder.
    init(configURL: URL? = nil, credentialsDirectory: URL? = nil) {
        self.configURLOverride = configURL
        self.credentialsDirectoryOverride = credentialsDirectory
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
            "capture_excluded_bundle_ids": [] as [String],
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

    /// Guardrails forced off while the config file exists but cannot be used, so a typo in a hand
    /// edit never turns the agent API, agent input or clipboard reads back on. Keep in step with
    /// CONFIG_FAIL_CLOSED in bookcast_mcp.py.
    static var failClosedValues: [String: Any] {
        [
            "agent_mcp_enabled": false,
            "agent_allow_input": false,
            "agent_allow_clipboard_read": false,
        ]
    }

    /// Why the config file could not be used at the last read, or nil (fine or missing).
    private var loadProblem: String?

    enum ConfigFileContents {
        case missing
        case values([String: Any])
        case invalid(String)
    }

    /// Reads the config file. A missing or empty file is `.missing`; one that exists but cannot be
    /// read, is not valid JSON or does not hold a JSON object is `.invalid` with the reason.
    static func readConfigFile(_ url: URL) -> ConfigFileContents {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        guard let data = try? Data(contentsOf: url) else {
            return .invalid("cannot be read")
        }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) {
            return .missing
        }
        let obj: Any
        do {
            obj = try JSONSerialization.jsonObject(with: data)
        } catch {
            let detail = ((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String) ?? error.localizedDescription
            return .invalid("is not valid JSON (\(detail))")
        }
        guard let dict = obj as? [String: Any] else {
            return .invalid("does not hold a JSON object")
        }
        return .values(dict)
    }

    /// Thrown by `update` when the config cannot be saved; the file on disk is left as it was.
    struct ConfigSaveError: Error, CustomStringConvertible {
        let description: String
    }

    func loadRaw(forceReload: Bool = false) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if loaded && !forceReload {
            return cached
        }
        var merged = Self.defaults
        let url = configURL
        checkConfigFilePermissions(url)
        switch Self.readConfigFile(url) {
        case .missing:
            loadProblem = nil
        case .values(let obj):
            for (k, v) in obj {
                merged[k] = v
            }
            loadProblem = nil
        case .invalid(let why):
            for (k, v) in Self.failClosedValues {
                merged[k] = v
            }
            loadProblem = why
            warnOnce("ERROR: \(Self.displayPath(url)) \(why). Using defaults with the agent API, agent input and clipboard reads turned off; settings are not saved over the file until it is fixed.")
        }
        cached = merged
        loaded = true
        return merged
    }

    /// Why the config file cannot be used (BookCast then runs on defaults with the agent
    /// guardrails off and refuses to save over it), or nil when it is fine or missing.
    func configLoadProblem() -> String? {
        _ = loadRaw(forceReload: true)
        lock.lock()
        defer { lock.unlock() }
        return loadProblem
    }

    /// Re-reads the file, applies `mutate` and saves the result. Throws, and leaves the file
    /// untouched, when the existing file cannot be parsed (saving would replace the owner's presets
    /// and token with defaults) or when the write fails.
    @discardableResult
    func update(_ mutate: (inout [String: Any]) -> Void) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let url = configURL
        checkConfigFilePermissions(url)
        var current = Self.defaults
        switch Self.readConfigFile(url) {
        case .missing:
            break
        case .values(let obj):
            for (k, v) in obj {
                current[k] = v
            }
        case .invalid(let why):
            loadProblem = why
            throw ConfigSaveError(description: "\(Self.displayPath(url)) \(why); fix or remove it on the Mac before changing settings")
        }
        loadProblem = nil
        mutate(&current)
        // Written under the lock so concurrent updates cannot drop each other's changes
        try saveToDisk(current, at: url)
        cached = current
        loaded = true
        return current
    }

    /// Writes the config owner-only from the moment the file exists (it can hold
    /// `agent_remote_token`). BookCast's own `~/.config/bookcast` is created, or tightened, to mode
    /// 0700; a directory picked with `BOOKCAST_CONFIG` is created 0700 but otherwise left alone.
    private func saveToDisk(_ dict: [String: Any], at url: URL) throws {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            fputs("[BookCast] WARNING: could not encode the config; \(Self.displayPath(url)) was not saved\n", stderr)
            throw ConfigSaveError(description: "the settings could not be encoded; \(Self.displayPath(url)) was not saved")
        }
        var out = data
        out.append(0x0A)
        let dir = url.deletingLastPathComponent().standardizedFileURL
        let isOwnDirectory = dir.path == credentialsDirectory.standardizedFileURL.path
        do {
            try AuthTokenFile.writeOwnerOnly([UInt8](out), to: url, tightenDirectory: isOwnDirectory)
        } catch {
            fputs("[BookCast] WARNING: could not save \(Self.displayPath(url)): \(error)\n", stderr)
            throw ConfigSaveError(description: "could not save \(Self.displayPath(url)): \(error)")
        }
    }

    private let warningLock = NSLock()
    private var shownWarnings: Set<String> = []

    /// Prints `message` to stderr the first time it comes up (config reads happen on every request).
    private func warnOnce(_ message: String) {
        warningLock.lock()
        let isNew = shownWarnings.insert(message).inserted
        warningLock.unlock()
        if isNew {
            fputs("[BookCast] \(message)\n", stderr)
        }
    }

    /// The config file can hold `agent_remote_token`, so one that other users can read is changed
    /// to mode 0600 when it is loaded. Returns why a token stored in it must not be used (the file
    /// stays readable by others, for example because another user owns it), or nil.
    @discardableResult
    func checkConfigFilePermissions(_ url: URL) -> String? {
        let fm = FileManager.default
        let path = url.resolvingSymlinksInPath().path
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              perms & 0o077 != 0 else {
            return nil
        }
        let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value
        if owner == getuid(), (try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)) != nil {
            fputs("[BookCast] Changed \(Self.displayPath(url)) to mode 0600 (other users could read it)\n", stderr)
            return nil
        }
        return "can be read by other users and could not be changed to mode 0600"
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
        "capture_excluded_bundle_ids",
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
        let value = loadRaw(forceReload: true)["agent_mcp_enabled"]
        if let enabled = Self.jsonBool(value) {
            return enabled
        }
        if value == nil {
            return true
        }
        // Fail closed: a value that is not a JSON boolean (such as the string "false") keeps it off
        warnOnce("WARNING: agent_mcp_enabled in \(displayConfigPath) is not true or false; the agent API stays off until it is fixed")
        return false
    }

    func isAgentInputAllowed() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_ALLOW_INPUT"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return Self.jsonBool(cfg["agent_allow_input"]) ?? false
    }

    /// A JSON `true` or `false` from the config file, else nil. `as? Bool` alone would also accept
    /// the numbers 0 and 1 (JSONSerialization returns both as NSNumber); the guardrails count only
    /// real booleans, like `bookcast_mcp.py`.
    static func jsonBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// Owner opt-in for `bookcast_clipboard(action="get")` (default off): whatever was last copied on
    /// the Mac (passwords, keys) would otherwise go to the agent's model provider. Read-only through
    /// the agent API, like `agent_allow_input`.
    func isAgentClipboardReadAllowed() -> Bool {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_ALLOW_CLIPBOARD_READ"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !env.isEmpty {
            return env == "1" || env == "true" || env == "yes" || env == "on"
        }
        let cfg = loadRaw(forceReload: true)
        return Self.jsonBool(cfg["agent_allow_clipboard_read"]) ?? false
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

    /// Profile `bookcast_virtual_display` enables when the call names none
    /// (`default_virtual_display_profile`: "phone" or "16:9").
    func defaultVirtualDisplayProfile() -> String {
        let cfg = loadRaw(forceReload: true)
        return VirtualDisplayManager.normalizeProfile((cfg["default_virtual_display_profile"] as? String) ?? "phone")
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

    static let maxCaptureExclusions = 64

    /// Bundle IDs of apps whose windows (and app audio) are left out of the stream, from
    /// `capture_excluded_bundle_ids`. Read when capture starts. Not writable through the agent API.
    func captureExcludedBundleIDs() -> Set<String> {
        guard let raw = loadRaw(forceReload: true)["capture_excluded_bundle_ids"] as? [Any] else { return [] }
        let ids = raw.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 255 }
        return Set(ids.prefix(Self.maxCaptureExclusions))
    }

    func agentRemoteToken() -> String {
        if let env = ProcessInfo.processInfo.environment["BOOKCAST_AGENT_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        let cfg = loadRaw(forceReload: true)
        let token = (cfg["agent_remote_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !token.isEmpty, let problem = checkConfigFilePermissions(configURL) {
            warnOnce("WARNING: \(displayConfigPath) \(problem); its agent_remote_token is ignored until the file is fixed (chmod 600, owned by you)")
            return ""
        }
        return token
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
        guard let raw = cfg["display_presets"] as? [String: Any] else { return [:] }
        // Checked per entry, so one malformed preset does not hide the others
        var presets: [String: [String: Any]] = [:]
        var skipped: [String] = []
        for (name, value) in raw {
            if let entry = value as? [String: Any] {
                presets[name] = entry
            } else {
                skipped.append(name)
            }
        }
        if !skipped.isEmpty {
            warnOnce("WARNING: display_presets \(skipped.sorted().joined(separator: ", ")) in \(displayConfigPath) are not JSON objects and are ignored")
        }
        return presets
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

    /// A credential BookCast must not run with (too short, or a file other users can read).
    struct TokenError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The two credentials BookCast keeps. `server` is the PWA / WebSocket login; `agent` is the
    /// Bearer token of the agent API (MCP, REST v1, SSE). Neither is ever accepted for the other.
    enum TokenKind: String {
        case server
        case agent
    }

    /// Directory holding the credential files (`token`, `agent-token`).
    var credentialsDirectory: URL {
        if let credentialsDirectoryOverride {
            return credentialsDirectoryOverride
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/bookcast", isDirectory: true)
    }

    func tokenFileURL(_ kind: TokenKind) -> URL {
        credentialsDirectory.appendingPathComponent(kind == .server ? "token" : "agent-token")
    }

    private static func environmentValue(_ name: String) -> String? {
        guard let v = ProcessInfo.processInfo.environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
            return nil
        }
        return v
    }

    /// The PWA / WebSocket credential: `BOOKCAST_TOKEN`, else `~/.config/bookcast/token`, which is
    /// created (256-bit, mode 0600) on first run. Throws instead of running with a token that is too
    /// short or a file that other users can read and that could not be tightened.
    func loadOrCreateAuthToken() throws -> ResolvedToken {
        if let env = Self.environmentValue("BOOKCAST_TOKEN") {
            if let problem = AuthTokenFile.validationProblem(env) {
                throw TokenError("BOOKCAST_TOKEN \(problem). Unset it, or set a random value of at least \(AuthTokenFile.minimumLength) characters (for example the output of: openssl rand -hex 32).")
            }
            return ResolvedToken(value: env, source: "env:BOOKCAST_TOKEN")
        }

        let url = tokenFileURL(.server)
        let display = Self.displayPath(url)
        switch AuthTokenFile.load(url) {
        case .value(let value):
            if let problem = AuthTokenFile.validationProblem(value) {
                throw TokenError("\(display) \(problem). Run `BookCast --rotate-token` to replace it with a new random token, then pair your devices again.")
            }
            return ResolvedToken(value: value, source: display)
        case .refused(let why):
            throw TokenError("\(display) \(why). Fix it (chmod 600, owned by you) or replace it with `BookCast --rotate-token`.")
        case .missing:
            break
        }

        // ~/.config/antigravity-mesh/token belongs to another program and is no longer read
        let legacy = credentialsDirectory.deletingLastPathComponent().appendingPathComponent("antigravity-mesh/token")
        if FileManager.default.fileExists(atPath: legacy.path) {
            fputs("[BookCast] \(Self.displayPath(legacy)) is no longer used as the BookCast token. A new token is being generated; pair your devices again with it.\n", stderr)
        }

        let generated = AuthTokenFile.generate()
        do {
            try AuthTokenFile.store(generated, to: url)
        } catch {
            fputs("[BookCast] ERROR: could not save the new auth token to \(display) (\(error)); it is held in memory only, and a new one is made at every launch until the file can be written\n", stderr)
            return ResolvedToken(value: generated, source: "in memory only (could not write \(display))")
        }
        fputs("[BookCast] Generated new 256-bit auth token at \(display) (mode 0600)\n", stderr)
        return ResolvedToken(value: generated, source: "\(display) (auto-generated)")
    }

    /// The agent API credential, read on every agent request: `BOOKCAST_AGENT_TOKEN`, else
    /// `agent_remote_token` in the config, else `~/.config/bookcast/agent-token`. Nil when none is
    /// available (agent requests are then refused). The PWA token is never used here.
    func agentCredential() -> ResolvedToken? {
        if let env = Self.environmentValue("BOOKCAST_AGENT_TOKEN") {
            return ResolvedToken(value: env, source: "env:BOOKCAST_AGENT_TOKEN")
        }
        let configured = agentRemoteToken()
        if !configured.isEmpty {
            return ResolvedToken(value: configured, source: "config:agent_remote_token")
        }
        let url = tokenFileURL(.agent)
        if case .value(let value) = AuthTokenFile.load(url) {
            return ResolvedToken(value: value, source: Self.displayPath(url))
        }
        return nil
    }

    /// Called at startup: creates `~/.config/bookcast/agent-token` (256-bit, mode 0600) when no
    /// agent credential is configured, so agent clients have a token that is not the PWA login.
    @discardableResult
    func ensureAgentToken() -> ResolvedToken? {
        if let existing = agentCredential() {
            if let problem = AuthTokenFile.validationProblem(existing.value) {
                fputs("[BookCast] WARNING: the agent token from \(existing.source) \(problem); agent requests are refused until it is replaced (BookCast --rotate-token agent)\n", stderr)
            }
            return existing
        }
        let url = tokenFileURL(.agent)
        let display = Self.displayPath(url)
        if case .refused(let why) = AuthTokenFile.load(url) {
            fputs("[BookCast] WARNING: \(display) \(why); agent requests are refused until it is fixed (chmod 600) or replaced (BookCast --rotate-token agent)\n", stderr)
            return nil
        }
        let generated = AuthTokenFile.generate()
        do {
            try AuthTokenFile.store(generated, to: url)
        } catch {
            fputs("[BookCast] WARNING: could not create \(display) (\(error)); set BOOKCAST_AGENT_TOKEN or agent_remote_token\n", stderr)
            return nil
        }
        fputs("[BookCast] Generated new 256-bit agent token at \(display) (mode 0600)\n", stderr)
        return ResolvedToken(value: generated, source: "\(display) (auto-generated)")
    }

    /// Replaces the credential file for `kind` with a new random token and returns it. Refuses when
    /// an environment variable or config key overrides that file, since rotating it would change
    /// nothing. A running BookCast reads the agent token on every request; the server token is read
    /// at startup, so BookCast must be restarted after rotating it.
    func rotateToken(_ kind: TokenKind) throws -> ResolvedToken {
        let url = tokenFileURL(kind)
        let display = Self.displayPath(url)
        switch kind {
        case .server:
            if Self.environmentValue("BOOKCAST_TOKEN") != nil {
                throw TokenError("BOOKCAST_TOKEN is set and overrides \(display); change or unset that variable instead")
            }
        case .agent:
            if Self.environmentValue("BOOKCAST_AGENT_TOKEN") != nil {
                throw TokenError("BOOKCAST_AGENT_TOKEN is set and overrides \(display); change or unset that variable instead")
            }
            if !agentRemoteToken().isEmpty {
                throw TokenError("agent_remote_token in \(displayConfigPath) overrides \(display); replace or clear it there instead")
            }
        }
        let value = AuthTokenFile.generate()
        do {
            try AuthTokenFile.store(value, to: url)
        } catch {
            throw TokenError("cannot write \(display): \(error)")
        }
        return ResolvedToken(value: value, source: display)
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

/// One credential per file (`~/.config/bookcast/token`, `agent-token`), owner-only. Kept apart
/// from the config store so per-device tokens can later add files or another backing store
/// (such as the Keychain) behind the same load / store / validate calls.
enum AuthTokenFile {
    /// Shortest token accepted from a file, the environment or the config (32 characters; the
    /// generated tokens are 64 hex characters, 256 bits).
    static let minimumLength = 32

    enum LoadResult: Equatable {
        case missing
        case value(String)
        case refused(String)
    }

    /// Why `token` is not acceptable as a credential, or nil when it is.
    static func validationProblem(_ token: String) -> String? {
        if token.count < minimumLength {
            return "is shorter than \(minimumLength) characters"
        }
        let disallowed = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        if token.unicodeScalars.contains(where: { disallowed.contains($0) }) {
            return "contains spaces or control characters"
        }
        return nil
    }

    /// 32 random bytes as 64 lower-case hex characters.
    static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            // SystemRandomNumberGenerator is a cryptographically secure generator on macOS too
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Reads one credential file. A file that other users can read is changed to mode 0600 first
    /// (and refused if that fails); a file owned by another user, or anything that is not a regular
    /// file (symbolic links are not followed), is refused. An empty file counts as missing.
    static func load(_ url: URL) -> LoadResult {
        let fm = FileManager.default
        let path = url.path
        guard let attrs = try? fm.attributesOfItem(atPath: path) else {
            return .missing
        }
        guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
            return .refused("is not a regular file (symbolic links are not followed)")
        }
        if let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value, owner != getuid() {
            return .refused("is owned by another user")
        }
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o777
        if perms & 0o077 != 0 {
            do {
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                fputs("[BookCast] Changed \(BookCastConfigStore.displayPath(url)) to mode 0600 (other users could read it)\n", stderr)
            } catch {
                return .refused("can be read by other users and could not be changed to mode 0600")
            }
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return .refused("cannot be read as UTF-8 text")
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? .missing : .value(value)
    }

    struct StoreError: Error, CustomStringConvertible {
        let description: String
    }

    /// Writes `value` to `url` so that the file is owner-only from the moment it exists: a
    /// temporary file is created with mode 0600 in the same directory and renamed over the target.
    static func store(_ value: String, to url: URL) throws {
        try writeOwnerOnly(Array((value + "\n").utf8), to: url, tightenDirectory: true)
    }

    /// Creates `dir` (and missing parents) with mode 0700. With `tightenExisting`, an existing
    /// directory owned by this user that others can list is changed to 0700 too; this is only
    /// asked for BookCast's own credentials directory, which older versions left at 0755.
    static func ensurePrivateDirectory(_ dir: URL, tightenExisting: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard tightenExisting,
              let attrs = try? fm.attributesOfItem(atPath: dir.path),
              (attrs[.type] as? FileAttributeType) == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              perms & 0o077 != 0 else {
            return
        }
        do {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            fputs("[BookCast] Changed \(BookCastConfigStore.displayPath(dir)) to mode 0700 (other users could list it)\n", stderr)
        } catch {
            fputs("[BookCast] WARNING: could not change \(BookCastConfigStore.displayPath(dir)) to mode 0700: \(error)\n", stderr)
        }
    }

    /// Writes `bytes` to `url` so that the file is owner-only from the moment it exists: a
    /// temporary file is created with mode 0600 (O_EXCL, so an existing file or link is never
    /// reused) in the same directory, its mode is set explicitly, and it is renamed over the target.
    /// Throws when any step fails, including setting the mode.
    static func writeOwnerOnly(_ bytes: [UInt8], to url: URL, tightenDirectory: Bool) throws {
        let dir = url.deletingLastPathComponent()
        try ensurePrivateDirectory(dir, tightenExisting: tightenDirectory)
        let tmpPath = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(generate().prefix(8)).tmp").path
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw StoreError(description: "cannot create a temporary file: \(String(cString: strerror(errno)))")
        }
        guard fchmod(fd, 0o600) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            unlink(tmpPath)
            throw StoreError(description: "cannot set mode 0600 on the temporary file: \(reason)")
        }
        let written = bytes.withUnsafeBytes { buffer in
            Darwin.write(fd, buffer.baseAddress, buffer.count)
        }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == bytes.count, synced else {
            unlink(tmpPath)
            throw StoreError(description: "cannot write the temporary file")
        }
        guard rename(tmpPath, url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(tmpPath)
            throw StoreError(description: "cannot replace the file: \(reason)")
        }
    }
}

/// Simple brute-force brake for one credential (PWA or agent). Failed checks are counted over a
/// sliding window; once `maxFailures` fall inside it, further checks are refused (HTTP 429)
/// without comparing the token, until the oldest failure leaves the window. This caps guessing at
/// `maxFailures` per window. While someone keeps guessing, the real owner is refused too, for
/// at most one window after the guessing stops.
final class AuthFailureThrottle: @unchecked Sendable {
    static let pwa = AuthFailureThrottle()
    static let agent = AuthFailureThrottle()

    let maxFailures: Int
    let window: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()
    private var failures: [Date] = []

    init(maxFailures: Int = 20, window: TimeInterval = 60, now: @escaping () -> Date = { Date() }) {
        self.maxFailures = max(1, maxFailures)
        self.window = window
        self.now = now
    }

    /// True while checks must be refused without looking at the token.
    func isLocked() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        prune()
        return failures.count >= maxFailures
    }

    func recordFailure() {
        lock.lock()
        defer { lock.unlock() }
        prune()
        if failures.count < maxFailures {
            failures.append(now())
        }
    }

    /// Forgets every failure (tests).
    func reset() {
        lock.lock()
        failures.removeAll()
        lock.unlock()
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-window)
        failures.removeAll { $0 <= cutoff }
    }
}
