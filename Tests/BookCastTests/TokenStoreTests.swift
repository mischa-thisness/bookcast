import XCTest
@testable import BookCast

/// Credential files, token strength, rotation, the failed-attempt throttle and the in-band
/// WebSocket login message. Mirrors the token checks in `python3 mcp/bookcast_mcp.py --self-test`.
final class TokenStoreTests: XCTestCase {
    private var env: EnvironmentGuard!
    private var scratch: TemporaryDirectory!
    private var credentials: URL!
    private var configURL: URL!

    override func setUpWithError() throws {
        env = EnvironmentGuard()
        env.clearServerVariables()
        scratch = try TemporaryDirectory()
        credentials = scratch.url.appendingPathComponent("bookcast", isDirectory: true)
        configURL = credentials.appendingPathComponent("config.json")
    }

    override func tearDown() {
        env.restore()
        scratch.remove()
    }

    private func makeStore() -> BookCastConfigStore {
        BookCastConfigStore(configURL: configURL, credentialsDirectory: credentials)
    }

    private func writeSecret(_ value: String, to url: URL, mode: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((value + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private let strongToken = String(repeating: "a1", count: 20)

    // MARK: - Strength

    func testTokensNeedAMinimumLengthAndNoSpaces() {
        XCTAssertNotNil(AuthTokenFile.validationProblem(""))
        XCTAssertNotNil(AuthTokenFile.validationProblem(String(repeating: "x", count: AuthTokenFile.minimumLength - 1)))
        XCTAssertNil(AuthTokenFile.validationProblem(String(repeating: "x", count: AuthTokenFile.minimumLength)))
        XCTAssertNotNil(AuthTokenFile.validationProblem(String(repeating: "x", count: 20) + " " + String(repeating: "y", count: 20)))
        XCTAssertNotNil(AuthTokenFile.validationProblem(String(repeating: "x", count: 40) + "\u{7}"))
    }

    func testGeneratedTokensAre256BitHexAndDistinct() {
        let a = AuthTokenFile.generate()
        let b = AuthTokenFile.generate()
        XCTAssertEqual(a.count, 64)
        XCTAssertTrue(a.unicodeScalars.allSatisfy { "0123456789abcdef".unicodeScalars.contains($0) })
        XCTAssertNotEqual(a, b)
        XCTAssertNil(AuthTokenFile.validationProblem(a))
    }

    // MARK: - Files

    func testStoreWritesAnOwnerOnlyFileAndLoadReadsIt() throws {
        let url = credentials.appendingPathComponent("token")
        try AuthTokenFile.store(strongToken, to: url)
        XCTAssertEqual(try posixPermissions(of: url), 0o600)
        XCTAssertEqual(AuthTokenFile.load(url), .value(strongToken))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: credentials.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertTrue(leftovers.isEmpty, "no temporary file is left behind")
    }

    func testTheCredentialsDirectoryIsCreatedAndTightenedToOwnerOnly() throws {
        try AuthTokenFile.store(strongToken, to: credentials.appendingPathComponent("token"))
        XCTAssertEqual(try posixPermissions(of: credentials), 0o700, "a new credentials directory is owner-only")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: credentials.path)
        try makeStore().update { $0["default_fps"] = 30 }
        XCTAssertEqual(try posixPermissions(of: credentials), 0o700, "a config save tightens a directory older versions left at 0755")
        XCTAssertEqual(try posixPermissions(of: configURL), 0o600)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: credentials.path)
        _ = try makeStore().rotateToken(.agent)
        XCTAssertEqual(try posixPermissions(of: credentials), 0o700, "a token write tightens it too")
    }

    func testAFileOtherUsersCanReadIsTightenedBeforeUse() throws {
        let url = credentials.appendingPathComponent("token")
        try writeSecret(strongToken, to: url, mode: 0o644)
        XCTAssertEqual(AuthTokenFile.load(url), .value(strongToken))
        XCTAssertEqual(try posixPermissions(of: url), 0o600)
    }

    func testMissingEmptyAndSymlinkedFiles() throws {
        let url = credentials.appendingPathComponent("token")
        XCTAssertEqual(AuthTokenFile.load(url), .missing)
        try writeSecret("", to: url, mode: 0o600)
        XCTAssertEqual(AuthTokenFile.load(url), .missing, "an empty file counts as missing")

        let target = scratch.url.appendingPathComponent("elsewhere")
        try writeSecret(strongToken, to: target, mode: 0o600)
        let link = credentials.appendingPathComponent("agent-token")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        guard case .refused = AuthTokenFile.load(link) else {
            return XCTFail("a symbolic link is not followed")
        }
    }

    // MARK: - Server (PWA) token

    func testServerTokenIsGeneratedOnFirstRun() throws {
        let store = makeStore()
        let resolved = try store.loadOrCreateAuthToken()
        XCTAssertEqual(resolved.value.count, 64)
        XCTAssertEqual(AuthTokenFile.load(store.tokenFileURL(.server)), .value(resolved.value))
        XCTAssertEqual(try posixPermissions(of: store.tokenFileURL(.server)), 0o600)
        XCTAssertEqual(try store.loadOrCreateAuthToken().value, resolved.value, "the second run reads the same token")
    }

    func testAServerTokenThatCannotBeSavedIsReportedAsInMemory() throws {
        // A regular file where the credentials directory should be makes every write fail
        let blocker = scratch.url.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let store = BookCastConfigStore(configURL: configURL, credentialsDirectory: blocker.appendingPathComponent("bookcast", isDirectory: true))
        let resolved = try store.loadOrCreateAuthToken()
        XCTAssertEqual(resolved.value.count, 64)
        XCTAssertTrue(resolved.source.hasPrefix("in memory only"), "the source must not claim the token file: \(resolved.source)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.tokenFileURL(.server).path))
    }

    func testTheLegacySharedTokenFileIsNotRead() throws {
        let legacy = scratch.url.appendingPathComponent("antigravity-mesh/token")
        try writeSecret(strongToken, to: legacy, mode: 0o600)
        let resolved = try makeStore().loadOrCreateAuthToken()
        XCTAssertNotEqual(resolved.value, strongToken, "another program's token file is never the BookCast token")
    }

    func testWeakServerTokensAreRefused() throws {
        let store = makeStore()
        try writeSecret("short", to: store.tokenFileURL(.server), mode: 0o600)
        XCTAssertThrowsError(try store.loadOrCreateAuthToken())
        env.set("BOOKCAST_TOKEN", "also-short")
        XCTAssertThrowsError(try store.loadOrCreateAuthToken())
        env.set("BOOKCAST_TOKEN", strongToken)
        XCTAssertEqual(try store.loadOrCreateAuthToken().source, "env:BOOKCAST_TOKEN")
    }

    func testRotationReplacesTheServerTokenUnlessTheEnvironmentOverridesIt() throws {
        let store = makeStore()
        let first = try store.loadOrCreateAuthToken().value
        let rotated = try store.rotateToken(.server)
        XCTAssertNotEqual(rotated.value, first)
        XCTAssertEqual(try store.loadOrCreateAuthToken().value, rotated.value)
        XCTAssertEqual(try posixPermissions(of: store.tokenFileURL(.server)), 0o600)

        env.set("BOOKCAST_TOKEN", strongToken)
        XCTAssertThrowsError(try store.rotateToken(.server), "rotating a file that BOOKCAST_TOKEN overrides changes nothing")
    }

    // MARK: - Agent token

    func testAgentTokenIsSeparateFromTheServerToken() throws {
        let store = makeStore()
        XCTAssertNil(store.agentCredential())
        let server = try store.loadOrCreateAuthToken()
        XCTAssertNil(store.agentCredential(), "the PWA token is never an agent credential")
        let agent = try XCTUnwrap(store.ensureAgentToken())
        XCTAssertNotEqual(agent.value, server.value)
        XCTAssertEqual(store.agentCredential()?.value, agent.value)
        XCTAssertEqual(try posixPermissions(of: store.tokenFileURL(.agent)), 0o600)
    }

    func testAgentTokenOrderIsEnvironmentThenConfigThenFile() throws {
        let store = makeStore()
        let fileToken = try XCTUnwrap(store.ensureAgentToken()).value
        try writeJSON(["agent_remote_token": "config-agent-token-0123456789abcdef"], to: configURL)
        XCTAssertEqual(store.agentCredential()?.value, "config-agent-token-0123456789abcdef")
        env.set("BOOKCAST_AGENT_TOKEN", "env-agent-token-0123456789abcdef0")
        XCTAssertEqual(store.agentCredential()?.value, "env-agent-token-0123456789abcdef0")
        env.set("BOOKCAST_AGENT_TOKEN", nil)
        try writeJSON([:], to: configURL)
        XCTAssertEqual(store.agentCredential()?.value, fileToken)
    }

    func testAgentRotationIsRefusedWhileAnOverrideIsSet() throws {
        let store = makeStore()
        let first = try XCTUnwrap(store.ensureAgentToken()).value
        let rotated = try store.rotateToken(.agent)
        XCTAssertNotEqual(rotated.value, first)
        XCTAssertEqual(store.agentCredential()?.value, rotated.value, "a running server picks up the new agent token at once")

        try writeJSON(["agent_remote_token": "config-agent-token-0123456789abcdef"], to: configURL)
        XCTAssertThrowsError(try store.rotateToken(.agent))
        try writeJSON([:], to: configURL)
        env.set("BOOKCAST_AGENT_TOKEN", strongToken)
        XCTAssertThrowsError(try store.rotateToken(.agent))
    }

    // MARK: - Throttle

    func testThrottleLocksAfterTheLimitAndReopensAfterTheWindow() {
        var now = Date(timeIntervalSince1970: 1_000)
        let throttle = AuthFailureThrottle(maxFailures: 3, window: 60, now: { now })
        for _ in 0..<3 {
            XCTAssertFalse(throttle.isLocked())
            throttle.recordFailure()
        }
        XCTAssertTrue(throttle.isLocked())
        now = now.addingTimeInterval(30)
        XCTAssertTrue(throttle.isLocked(), "still inside the window")
        now = now.addingTimeInterval(31)
        XCTAssertFalse(throttle.isLocked(), "the failures have left the window")
        throttle.recordFailure()
        throttle.reset()
        XCTAssertFalse(throttle.isLocked())
    }

    // MARK: - WebSocket login message

    func testWebSocketAuthMessageParsing() {
        XCTAssertEqual(WebSocketAuth.token(fromAuthMessage: #"{"type":"auth","token":"  abc  "}"#), "abc")
        XCTAssertNil(WebSocketAuth.token(fromAuthMessage: #"{"type":"auth","token":"   "}"#))
        XCTAssertNil(WebSocketAuth.token(fromAuthMessage: #"{"type":"auth"}"#))
        XCTAssertNil(WebSocketAuth.token(fromAuthMessage: #"{"type":"auth","token":5}"#))
        XCTAssertNil(WebSocketAuth.token(fromAuthMessage: #"{"type":"ping","token":"abc"}"#))
        XCTAssertNil(WebSocketAuth.token(fromAuthMessage: "not json"))
        XCTAssertNil(WebSocketAuth.token(fromAuthMessage: #"["auth","abc"]"#))
        XCTAssertNotEqual(WebSocketAuth.closeInvalidToken, WebSocketAuth.closeAuthRequired)
        XCTAssertNotEqual(WebSocketAuth.closeInvalidToken, WebSocketAuth.closeThrottled)
    }
}
