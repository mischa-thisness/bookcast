import XCTest
@testable import BookCast

final class ConfigStoreTests: XCTestCase {
    private var env: EnvironmentGuard!
    private var scratch: TemporaryDirectory!
    private var configURL: URL!

    override func setUpWithError() throws {
        env = EnvironmentGuard()
        env.clearServerVariables()
        scratch = try TemporaryDirectory()
        configURL = scratch.url.appendingPathComponent("config.json")
    }

    override func tearDown() {
        env.restore()
        scratch.remove()
    }

    private func makeStore() -> BookCastConfigStore {
        BookCastConfigStore(configURL: configURL)
    }

    // MARK: - Loading and merging

    func testDefaultsApplyWhenTheFileIsMissing() {
        let store = makeStore()
        let raw = store.loadRaw()
        XCTAssertEqual(raw["port"] as? Int, 18790)
        XCTAssertEqual(raw["agent_allow_input"] as? Bool, false)
        XCTAssertEqual(raw["agent_mcp_enabled"] as? Bool, true)
        XCTAssertEqual(store.resolvedPort(), 18790)
        XCTAssertTrue(store.isAgentMcpEnabled())
        XCTAssertFalse(store.isAgentInputAllowed(), "synthetic input is opt-in")
        XCTAssertTrue(store.isAdaptiveBitrateEnabled())
        XCTAssertEqual(store.agentRemoteToken(), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path), "reading must not create the file")
    }

    func testDefaultVirtualDisplayProfileIsReadFromTheConfig() throws {
        XCTAssertEqual(makeStore().defaultVirtualDisplayProfile(), "phone")
        try writeJSON(["default_virtual_display_profile": "16:9"], to: configURL)
        XCTAssertEqual(makeStore().defaultVirtualDisplayProfile(), "16:9")
        try writeJSON(["default_virtual_display_profile": "unknown"], to: configURL)
        XCTAssertEqual(makeStore().defaultVirtualDisplayProfile(), "phone")
    }

    func testFileValuesOverrideDefaultsAndUnknownKeysSurvive() throws {
        try writeJSON(["port": 20001, "host_name": "  Test Mac  ", "custom_key": "kept"], to: configURL)
        let store = makeStore()
        let raw = store.loadRaw()
        XCTAssertEqual(store.resolvedPort(), 20001)
        XCTAssertEqual(store.resolvedHostName(), "Test Mac")
        XCTAssertEqual(raw["custom_key"] as? String, "kept")
        XCTAssertEqual(raw["default_codec"] as? String, "h264", "keys missing from the file keep their defaults")
    }

    func testLoadIsCachedUntilAReloadIsForced() throws {
        let store = makeStore()
        XCTAssertEqual(store.loadRaw()["port"] as? Int, 18790)
        try writeJSON(["port": 20005], to: configURL)
        XCTAssertEqual(store.loadRaw()["port"] as? Int, 18790)
        XCTAssertEqual(store.loadRaw(forceReload: true)["port"] as? Int, 20005)
    }

    func testExplicitConfigURLWinsOverTheEnvironment() {
        let other = scratch.url.appendingPathComponent("from-env.json")
        env.set("BOOKCAST_CONFIG", other.path)
        XCTAssertEqual(makeStore().configURL, configURL)
        XCTAssertEqual(BookCastConfigStore().configURL.path, other.path)
    }

    // MARK: - Environment overrides

    func testPortEnvironmentOverride() throws {
        try writeJSON(["port": 20001], to: configURL)
        let store = makeStore()
        env.set("BOOKCAST_PORT", "20002")
        XCTAssertEqual(store.resolvedPort(), 20002)
        for invalid in ["0", "notaport", "70000", "-1", ""] {
            env.set("BOOKCAST_PORT", invalid)
            XCTAssertEqual(store.resolvedPort(), 20001, "BOOKCAST_PORT='\(invalid)' must fall back to the config file")
        }
    }

    func testOutOfRangeOrMistypedPortFallsBackToTheDefault() throws {
        let badPorts: [Any] = [0, 70000, -5, "8080"]
        for bad in badPorts {
            try writeJSON(["port": bad], to: configURL)
            XCTAssertEqual(makeStore().resolvedPort(), 18790, "port \(bad) must not be used")
        }
    }

    func testInputGateFollowsFileUnlessTheEnvironmentOverridesIt() throws {
        try writeJSON(["agent_allow_input": true], to: configURL)
        let store = makeStore()
        XCTAssertTrue(store.isAgentInputAllowed())

        for off in ["0", "false", "no", "off", "anything-else"] {
            env.set("BOOKCAST_AGENT_ALLOW_INPUT", off)
            XCTAssertFalse(store.isAgentInputAllowed(), "BOOKCAST_AGENT_ALLOW_INPUT='\(off)'")
        }
        for on in ["1", "true", "YES", " on "] {
            env.set("BOOKCAST_AGENT_ALLOW_INPUT", on)
            XCTAssertTrue(store.isAgentInputAllowed(), "BOOKCAST_AGENT_ALLOW_INPUT='\(on)'")
        }
        env.set("BOOKCAST_AGENT_ALLOW_INPUT", "   ")
        XCTAssertTrue(store.isAgentInputAllowed(), "a blank variable is ignored and the file decides")
    }

    func testInputGateStaysClosedForANonBooleanFileValue() throws {
        try writeJSON(["agent_allow_input": "true"], to: configURL)
        XCTAssertFalse(makeStore().isAgentInputAllowed(), "only a JSON boolean opens the gate")
    }

    func testInputGateIsReReadFromDiskOnEveryCall() throws {
        let store = makeStore()
        XCTAssertFalse(store.isAgentInputAllowed())
        try writeJSON(["agent_allow_input": true], to: configURL)
        XCTAssertTrue(store.isAgentInputAllowed())
        try writeJSON(["agent_allow_input": false], to: configURL)
        XCTAssertFalse(store.isAgentInputAllowed())
    }

    func testKillSwitchFollowsFileUnlessTheEnvironmentOverridesIt() throws {
        try writeJSON(["agent_mcp_enabled": false], to: configURL)
        let store = makeStore()
        XCTAssertFalse(store.isAgentMcpEnabled())
        env.set("BOOKCAST_AGENT_MCP_ENABLED", "true")
        XCTAssertTrue(store.isAgentMcpEnabled())
        env.set("BOOKCAST_AGENT_MCP_ENABLED", "0")
        XCTAssertFalse(store.isAgentMcpEnabled())
    }

    func testAgentTokenIsTrimmedAndTheEnvironmentWins() throws {
        try writeJSON(["agent_remote_token": "  from-file \n"], to: configURL)
        let store = makeStore()
        XCTAssertEqual(store.agentRemoteToken(), "from-file")
        env.set("BOOKCAST_AGENT_TOKEN", " from-env ")
        XCTAssertEqual(store.agentRemoteToken(), "from-env")
    }

    // MARK: - Saving

    func testUpdateWritesAMergedOwnerOnlyFile() throws {
        try writeJSON(["host_name": "Before", "custom_key": "kept"], to: configURL)
        let store = makeStore()
        let result = try store.update { $0["host_name"] = "After" }
        XCTAssertEqual(result["host_name"] as? String, "After")

        let onDisk = try readJSON(at: configURL)
        XCTAssertEqual(onDisk["host_name"] as? String, "After")
        XCTAssertEqual(onDisk["custom_key"] as? String, "kept")
        XCTAssertEqual(onDisk["port"] as? Int, 18790, "defaults are written out with the change")
        XCTAssertEqual(try posixPermissions(of: configURL), 0o600)
        XCTAssertEqual(try Data(contentsOf: configURL).last, 0x0A, "file ends with a newline")

        XCTAssertEqual(makeStore().loadRaw()["host_name"] as? String, "After", "a fresh store sees the saved value")
    }

    func testUpdateCreatesMissingParentDirectories() throws {
        let nested = scratch.url.appendingPathComponent("a/b/config.json")
        let store = BookCastConfigStore(configURL: nested)
        try store.update { $0["default_fps"] = 30 }
        XCTAssertEqual(try readJSON(at: nested)["default_fps"] as? Int, 30)
        XCTAssertEqual(try posixPermissions(of: nested), 0o600)
        XCTAssertEqual(try posixPermissions(of: nested.deletingLastPathComponent()), 0o700, "a new config directory is owner-only")
    }

    func testAnExistingDirectoryPickedForTheConfigIsLeftAlone() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.url.path)
        try makeStore().update { $0["default_fps"] = 30 }
        XCTAssertEqual(try posixPermissions(of: scratch.url), 0o755, "only BookCast's own directory is tightened")
        XCTAssertEqual(try posixPermissions(of: configURL), 0o600)
    }

    func testAConfigFileOtherUsersCanReadIsTightenedOnLoad() throws {
        try writeJSON(["agent_remote_token": String(repeating: "c3", count: 20)], to: configURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: configURL.path)
        let store = makeStore()
        XCTAssertEqual(store.agentRemoteToken(), String(repeating: "c3", count: 20))
        XCTAssertEqual(try posixPermissions(of: configURL), 0o600)
        XCTAssertNil(store.checkConfigFilePermissions(configURL))
    }

    // MARK: - Unparsable config files

    func testAnUnparsableConfigFailsClosed() throws {
        let broken = #"{"agent_mcp_enabled": false, "agent_allow_input": true, "agent_allow_clipboard_read": true, "port": 20001,}"#
        try Data(broken.utf8).write(to: configURL)
        let store = makeStore()
        XCTAssertFalse(store.isAgentMcpEnabled(), "a parse error must not turn the kill switch back on")
        XCTAssertFalse(store.isAgentInputAllowed())
        XCTAssertFalse(store.isAgentClipboardReadAllowed())
        XCTAssertEqual(store.resolvedPort(), 18790, "other settings fall back to the defaults")
        XCTAssertNotNil(store.configLoadProblem())
    }

    func testAConfigThatIsNotAJSONObjectFailsClosed() throws {
        try Data("[1, 2]\n".utf8).write(to: configURL)
        let store = makeStore()
        XCTAssertEqual(store.configLoadProblem(), "does not hold a JSON object")
        XCTAssertFalse(store.isAgentMcpEnabled())
    }

    func testAnEmptyConfigCountsAsMissing() throws {
        try Data(" \n".utf8).write(to: configURL)
        let store = makeStore()
        XCTAssertNil(store.configLoadProblem())
        XCTAssertTrue(store.isAgentMcpEnabled())
    }

    func testUpdateRefusesToOverwriteAnUnparsableConfig() throws {
        let broken = #"{"display_presets": {"desk": {"args": ["id:1 res:1920x1080"]}}, "agent_remote_token": "kept-token",}"#
        try Data(broken.utf8).write(to: configURL)
        let store = makeStore()
        XCTAssertThrowsError(try store.update { $0["default_fps"] = 30 })
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), broken, "the owner's file is left untouched")

        try writeJSON(["host_name": "Fixed"], to: configURL)
        XCTAssertNil(store.configLoadProblem(), "a fixed file is read again")
        try store.update { $0["default_fps"] = 30 }
        let onDisk = try readJSON(at: configURL)
        XCTAssertEqual(onDisk["host_name"] as? String, "Fixed")
        XCTAssertEqual(onDisk["default_fps"] as? Int, 30)
    }

    func testUpdateMergesHandEditsMadeAfterTheLastLoad() throws {
        let store = makeStore()
        XCTAssertEqual(store.loadRaw()["host_name"] as? String, "")
        try writeJSON(["host_name": "Edited By Hand"], to: configURL)
        try store.update { $0["default_fps"] = 30 }
        let onDisk = try readJSON(at: configURL)
        XCTAssertEqual(onDisk["host_name"] as? String, "Edited By Hand", "a save does not replace the file with a stale cache")
        XCTAssertEqual(onDisk["default_fps"] as? Int, 30)
    }

    func testKillSwitchStaysOffForANonBooleanFileValue() throws {
        for bad in ["false", "true", "off"] as [Any] {
            try writeJSON(["agent_mcp_enabled": bad], to: configURL)
            XCTAssertFalse(makeStore().isAgentMcpEnabled(), "agent_mcp_enabled \(bad) must keep the agent API off")
        }
        try writeJSON(["agent_mcp_enabled": NSNull()], to: configURL)
        XCTAssertFalse(makeStore().isAgentMcpEnabled(), "null keeps the agent API off")
    }

    func testGuardrailsCountOnlyJSONBooleansNotNumbers() throws {
        try writeJSON(["agent_mcp_enabled": 1, "agent_allow_input": 1, "agent_allow_clipboard_read": 1], to: configURL)
        let store = makeStore()
        XCTAssertFalse(store.isAgentMcpEnabled(), "the number 1 is not JSON true")
        XCTAssertFalse(store.isAgentInputAllowed())
        XCTAssertFalse(store.isAgentClipboardReadAllowed())

        try writeJSON(["agent_mcp_enabled": true, "agent_allow_input": true, "agent_allow_clipboard_read": true], to: configURL)
        XCTAssertTrue(store.isAgentMcpEnabled())
        XCTAssertTrue(store.isAgentInputAllowed())
        XCTAssertTrue(store.isAgentClipboardReadAllowed())
    }

    func testOneMalformedPresetDoesNotHideTheOthers() throws {
        try writeJSON([
            "display_presets": [
                "desk": ["args": ["id:1 res:1920x1080"]] as [String: Any],
                "broken": "not an object",
            ] as [String: Any],
        ], to: configURL)
        let presets = makeStore().displayPresets()
        XCTAssertEqual(Set(presets.keys), ["desk"])
    }

    // MARK: - Redaction

    func testRedactSecretsCoversSecretLookingKeysAtEveryDictionaryLevel() throws {
        let input: [String: Any] = [
            "agent_remote_token": "top-secret",
            "API_KEY": "key-value",
            "db_password": "pw-value",
            "client_secret": "secret-value",
            "empty_token": "",
            "blank_token": "   ",
            "host_name": "Mac",
            "port": 18790,
            "nested": [
                "inner_token": "nested-secret",
                "label": "fine",
                "deeper": ["Password": "deep-secret", "note": "ok"],
            ] as [String: Any],
        ]
        let out = BookCastConfigStore.redactSecrets(input)

        for key in ["agent_remote_token", "API_KEY", "db_password", "client_secret"] {
            XCTAssertEqual(out[key] as? String, "***REDACTED***", key)
        }
        XCTAssertEqual(out["empty_token"] as? String, "", "an unset secret is shown as unset")
        XCTAssertEqual(out["blank_token"] as? String, "")
        XCTAssertEqual(out["host_name"] as? String, "Mac")
        XCTAssertEqual(out["port"] as? Int, 18790)

        let nested = try XCTUnwrap(out["nested"] as? [String: Any])
        XCTAssertEqual(nested["inner_token"] as? String, "***REDACTED***")
        XCTAssertEqual(nested["label"] as? String, "fine")
        let deeper = try XCTUnwrap(nested["deeper"] as? [String: Any])
        XCTAssertEqual(deeper["Password"] as? String, "***REDACTED***")
        XCTAssertEqual(deeper["note"] as? String, "ok")
    }

    func testRedactSecretsDescendsIntoArrays() throws {
        let input: [String: Any] = [
            "hosts": [
                ["name": "first", "auth_token": "array-secret"] as [String: Any],
                [["api_key": "nested-array-secret"] as [String: Any]] as [Any],
                "plain string",
                7,
            ] as [Any],
        ]
        let out = BookCastConfigStore.redactSecrets(input)
        let hosts = try XCTUnwrap(out["hosts"] as? [Any])
        XCTAssertEqual(hosts.count, 4)
        let first = try XCTUnwrap(hosts[0] as? [String: Any])
        XCTAssertEqual(first["auth_token"] as? String, "***REDACTED***")
        XCTAssertEqual(first["name"] as? String, "first")
        let inner = try XCTUnwrap((hosts[1] as? [Any])?.first as? [String: Any])
        XCTAssertEqual(inner["api_key"] as? String, "***REDACTED***")
        XCTAssertEqual(hosts[2] as? String, "plain string")
        XCTAssertEqual(hosts[3] as? Int, 7)
    }

    func testSanitizedConfigNeverContainsSecretValues() throws {
        try writeJSON([
            "agent_remote_token": "s3cret-agent-value",
            "host_name": "Visible Name",
            "service": ["api_key": "s3cret-nested-value", "name": "visible"],
        ], to: configURL)
        let sanitized = makeStore().sanitizedConfig()
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: sanitized), encoding: .utf8))
        XCTAssertFalse(text.contains("s3cret-agent-value"))
        XCTAssertFalse(text.contains("s3cret-nested-value"))
        XCTAssertTrue(text.contains("Visible Name"))
        XCTAssertEqual(sanitized["agent_remote_token"] as? String, "***REDACTED***")
        XCTAssertEqual(sanitized["service"] as? String, "***REDACTED***", "keys BookCast does not know are masked whole")
    }

    func testSanitizeIsAnAllowList() throws {
        let out = BookCastConfigStore.sanitize([
            "host_name": "Visible",
            "default_fps": 60,
            "agent_allowed_hosts": ["*.ts.net"],
            "display_presets": ["desk": ["args": [] as [String], "api_key": "s3cret-in-preset"] as [String: Any]],
            "webhook_url": "https://hooks.example.invalid/s3cret-url",
            "extra_list": [["auth": "s3cret-list"]] as [Any],
            "empty_unknown": "",
            "null_unknown": NSNull(),
        ])
        XCTAssertEqual(out["host_name"] as? String, "Visible")
        XCTAssertEqual(out["default_fps"] as? Int, 60)
        XCTAssertEqual(out["agent_allowed_hosts"] as? [String], ["*.ts.net"])
        XCTAssertEqual(out["webhook_url"] as? String, "***REDACTED***")
        XCTAssertEqual(out["extra_list"] as? String, "***REDACTED***")
        XCTAssertEqual(out["empty_unknown"] as? String, "")
        XCTAssertEqual(out["null_unknown"] as? String, "")
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: out), encoding: .utf8))
        XCTAssertFalse(text.contains("s3cret"))
    }

    func testDisplayPathHidesTheHomeDirectory() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(BookCastConfigStore.displayPath(home.appendingPathComponent(".config/bookcast/config.json")), "~/.config/bookcast/config.json")
        XCTAssertEqual(BookCastConfigStore.displayPath(URL(fileURLWithPath: "/etc/bookcast/config.json")), "/etc/bookcast/config.json")
    }

    // MARK: - Typed accessors

    func testDefaultStreamConfigClampsValuesFromTheFile() throws {
        try writeJSON([
            "default_codec": "HEVC",
            "default_fps": 500,
            "default_bitrate_mbps": 0.1,
            "default_width": 99999,
            "default_height": -5,
            "default_sharp_text": true,
            "default_audio_enabled": true,
        ], to: configURL)
        let stream = makeStore().defaultStreamConfig()
        XCTAssertEqual(stream.codec, "hevc")
        XCTAssertEqual(stream.fps, 120)
        XCTAssertEqual(stream.bitrateMbps, 1.5)
        XCTAssertEqual(stream.width, 3840)
        XCTAssertEqual(stream.height, 0)
        XCTAssertTrue(stream.sharpText)
        XCTAssertTrue(stream.audioEnabled)
    }

    func testDefaultStreamConfigIgnoresUnknownCodecAndAcceptsNumericStrings() throws {
        try writeJSON(["default_codec": "vp9", "default_fps": "30", "default_bitrate_mbps": "6.5"], to: configURL)
        let stream = makeStore().defaultStreamConfig()
        XCTAssertEqual(stream.codec, "h264")
        XCTAssertEqual(stream.fps, 30)
        XCTAssertEqual(stream.bitrateMbps, 6.5)
    }

    func testDisplayplacerPathOutsideTheAllowListIsNeverUsed() throws {
        let rogue = scratch.url.appendingPathComponent("displayplacer").path
        FileManager.default.createFile(atPath: rogue, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])

        try writeJSON(["displayplacer_path": rogue], to: configURL)
        let fromConfig = makeStore().resolveDisplayplacer()
        XCTAssertTrue(fromConfig.ignoredCustomPath)
        XCTAssertNotEqual(fromConfig.path, rogue)
        XCTAssertTrue(fromConfig.path.isEmpty || BookCastConfigStore.displayplacerAllowedPaths.contains(fromConfig.path))

        try writeJSON([:], to: configURL)
        env.set("DISPLAYPLACER_BIN", "/bin/sh")
        let fromEnv = makeStore().resolveDisplayplacer()
        XCTAssertTrue(fromEnv.ignoredCustomPath)
        XCTAssertNotEqual(fromEnv.path, "/bin/sh")
        XCTAssertTrue(fromEnv.path.isEmpty || BookCastConfigStore.displayplacerAllowedPaths.contains(fromEnv.path))
    }

    func testHelperTrustRequiresARootOwnedNonWritableLocation() throws {
        XCTAssertTrue(BookCastConfigStore.isProtectedHelperPath("/bin/sh"), "SIP-protected system binaries are trusted")
        let userOwned = scratch.url.appendingPathComponent("helper").path
        FileManager.default.createFile(atPath: userOwned, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        XCTAssertFalse(BookCastConfigStore.isProtectedHelperPath(userOwned), "a binary in a user-owned directory is not trusted")
        XCTAssertFalse(BookCastConfigStore.isProtectedHelperPath("relative/helper"))
        XCTAssertFalse(BookCastConfigStore.isProtectedHelperPath("/nonexistent-bookcast-helper"))
    }

    func testUserWritableDisplayplacerOptInIsOffByDefault() throws {
        XCTAssertFalse(makeStore().isUserWritableDisplayplacerAllowed())
        try writeJSON(["displayplacer_allow_user_writable": "true"], to: configURL)
        XCTAssertFalse(makeStore().isUserWritableDisplayplacerAllowed(), "only a JSON true opts in")
        try writeJSON(["displayplacer_allow_user_writable": true], to: configURL)
        XCTAssertTrue(makeStore().isUserWritableDisplayplacerAllowed())
    }

    func testCaptureExclusionListIsCleanedAndCapped() throws {
        XCTAssertEqual(makeStore().captureExcludedBundleIDs(), [])
        try writeJSON(["capture_excluded_bundle_ids": [" com.example.mail ", "", 7, "com.example.chat"] as [Any]], to: configURL)
        XCTAssertEqual(makeStore().captureExcludedBundleIDs(), ["com.example.mail", "com.example.chat"])
        try writeJSON(["capture_excluded_bundle_ids": "com.example.mail"], to: configURL)
        XCTAssertEqual(makeStore().captureExcludedBundleIDs(), [], "only a JSON array is read")
        let many = (0..<100).map { "com.example.app\($0)" }
        try writeJSON(["capture_excluded_bundle_ids": many], to: configURL)
        XCTAssertEqual(makeStore().captureExcludedBundleIDs().count, BookCastConfigStore.maxCaptureExclusions)
    }

    func testResolvedDisplayplacerIsAlwaysTrustedOrOptedIn() {
        let resolution = makeStore().resolveDisplayplacer()
        if !resolution.path.isEmpty {
            XCTAssertTrue(BookCastConfigStore.isProtectedHelperPath(resolution.path), "without the opt-in only protected locations resolve")
        }
        for path in resolution.untrustedPaths {
            XCTAssertTrue(BookCastConfigStore.displayplacerAllowedPaths.contains(path))
        }
    }

    func testTailscaleIsOnlyRunFromTheAppBundle() {
        XCTAssertEqual(BookCastConfigStore.tailscaleAppExecutable, "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
        XCTAssertFalse(BookCastConfigStore.satisfiesCodeRequirement(path: "/bin/sh", requirement: BookCastConfigStore.tailscaleCodeRequirement),
                       "an Apple system binary does not satisfy the Tailscale team requirement")
    }

    func testNoCustomDisplayplacerPathMeansNothingWasIgnored() {
        XCTAssertFalse(makeStore().resolveDisplayplacer().ignoredCustomPath)
    }

    func testOutOfRangeConfigNumbersDoNotCrashLaunch() throws {
        // A hand-edited config.json with huge numbers used to trap in Int(Double) on every launch
        let raw = #"{"default_fps":1e300,"default_width":-1e300,"default_height":1e19,"default_bitrate_mbps":1e308}"#
        try Data(raw.utf8).write(to: configURL)
        let stream = makeStore().defaultStreamConfig()
        XCTAssertEqual(stream.fps, 120)
        XCTAssertEqual(stream.width, 0)
        XCTAssertEqual(stream.height, 2160)
        XCTAssertEqual(stream.bitrateMbps, 50.0)
        XCTAssertNil(BookCastConfigStore.intVal(Double.nan))
        XCTAssertNil(BookCastConfigStore.intVal("inf"))
        XCTAssertEqual(BookCastConfigStore.intVal("1e300"), Int(BookCastConfigStore.intConversionLimit))
        XCTAssertNil(BookCastConfigStore.doubleVal(Double.infinity))
    }

    func testNumericCoercionHelpers() {
        XCTAssertEqual(BookCastConfigStore.intVal(42), 42)
        XCTAssertEqual(BookCastConfigStore.intVal(41.6), 42)
        XCTAssertEqual(BookCastConfigStore.intVal(" 7 "), 7)
        XCTAssertNil(BookCastConfigStore.intVal("seven"))
        XCTAssertNil(BookCastConfigStore.intVal(nil))
        XCTAssertEqual(BookCastConfigStore.doubleVal(2.5), 2.5)
        XCTAssertEqual(BookCastConfigStore.doubleVal(3), 3.0)
        XCTAssertEqual(BookCastConfigStore.doubleVal("1.25"), 1.25)
        XCTAssertNil(BookCastConfigStore.doubleVal([1]))
    }
}
