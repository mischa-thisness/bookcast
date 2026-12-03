import XCTest
@testable import BookCast

/// Truth table for the agent API auth policy (MCP, REST v1, SSE, OpenAPI, manifest).
/// Mirrors the HTTP assertions in `python3 mcp/bookcast_mcp.py --self-test`.
final class AgentAuthTests: XCTestCase {
    private let serverToken = "server-token-for-tests"
    private let agentToken = "agent-token-for-tests"

    private func evaluate(
        _ headers: [String: String],
        agentRemoteToken: String = ""
    ) -> (allowed: Bool, status: Int, error: String, hint: String) {
        BookCastAgentServer.evaluateAgentAuth(
            headers: headers,
            serverAuthToken: serverToken,
            agentRemoteToken: agentRemoteToken
        )
    }

    func testMissingAuthorizationIsRejectedWith401() {
        let result = evaluate([:])
        XCTAssertFalse(result.allowed)
        XCTAssertEqual(result.status, 401)
        XCTAssertEqual(result.error, "bearer_token_required")
        XCTAssertFalse(result.hint.isEmpty)
    }

    func testValidServerTokenIsAccepted() {
        let result = evaluate(["authorization": "Bearer \(serverToken)"])
        XCTAssertTrue(result.allowed)
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(result.error, "")
    }

    func testBearerSchemeIsCaseInsensitiveAndTokenIsTrimmed() {
        XCTAssertTrue(evaluate(["authorization": "bearer \(serverToken)"]).allowed)
        XCTAssertTrue(evaluate(["authorization": "BEARER   \(serverToken)  "]).allowed)
    }

    func testWrongTokenIsRejectedWith401() {
        for wrong in ["nope", serverToken + "x", String(serverToken.dropLast()), serverToken.uppercased()] {
            let result = evaluate(["authorization": "Bearer \(wrong)"])
            XCTAssertFalse(result.allowed, "token '\(wrong)' must not be accepted")
            XCTAssertEqual(result.status, 401)
            XCTAssertEqual(result.error, "invalid_bearer_token")
        }
    }

    func testOtherAuthSchemesAndEmptyBearerCountAsMissing() {
        for value in ["Basic dXNlcjpwYXNz", "Token \(serverToken)", serverToken, "Bearer ", "Bearer    "] {
            let result = evaluate(["authorization": value])
            XCTAssertFalse(result.allowed, "Authorization '\(value)' must not be accepted")
            XCTAssertEqual(result.status, 401)
            XCTAssertEqual(result.error, "bearer_token_required")
        }
    }

    func testBrowserOriginIsRejectedWith403EvenWithAValidToken() {
        for origin in ["https://evil.example", "http://127.0.0.1:18790", "null"] {
            let result = evaluate(["origin": origin, "authorization": "Bearer \(serverToken)"])
            XCTAssertFalse(result.allowed, "Origin '\(origin)' must be rejected")
            XCTAssertEqual(result.status, 403)
            XCTAssertEqual(result.error, "browser_origin_forbidden")
        }
        XCTAssertEqual(evaluate(["origin": "https://evil.example"]).status, 403, "Origin is checked before the token")
    }

    func testBlankOriginHeaderIsNotTreatedAsABrowser() {
        XCTAssertTrue(evaluate(["origin": "   ", "authorization": "Bearer \(serverToken)"]).allowed)
        XCTAssertEqual(evaluate(["origin": ""]).status, 401)
    }

    func testForwardingHeadersNeitherGrantNorDenyAccess() {
        // Trust is never inferred from proxy headers (or their absence): a raw TCP forwarder that
        // adds none of them must still need the bearer, and a proxied caller with it is accepted.
        let forwarding: [[String: String]] = [
            [:],
            ["x-forwarded-for": "100.64.0.20"],
            ["forwarded": "for=100.64.0.20"],
            ["x-real-ip": "100.64.0.20"],
            ["tailscale-user-login": "user@example.com"],
            ["x-forwarded-host": "example.invalid"],
        ]
        for extra in forwarding {
            let without = evaluate(extra)
            XCTAssertFalse(without.allowed, "headers \(extra) must not stand in for a bearer token")
            XCTAssertEqual(without.status, 401)

            var withToken = extra
            withToken["authorization"] = "Bearer \(serverToken)"
            XCTAssertTrue(evaluate(withToken).allowed, "headers \(extra) must not block a valid bearer token")
        }
    }

    func testLoopbackAndAllowedHostsAreAccepted() {
        let good = "Bearer \(serverToken)"
        for host in ["127.0.0.1:18790", "127.0.0.1", "localhost:18790", "LOCALHOST.", "[::1]:18790", "[::1]",
                     "mac.example-tailnet.ts.net", "mac.example-tailnet.ts.net:8444"] {
            XCTAssertTrue(evaluate(["host": host, "authorization": good]).allowed, "Host '\(host)' must be accepted")
        }
        XCTAssertTrue(evaluate(["authorization": good]).allowed, "a request without Host is not a browser")
    }

    func testForeignHostIsRejectedWith403EvenWithAValidToken() {
        for host in ["evil.example", "evil.example:18790", "127.0.0.1.evil.example", "ts.net", "evilts.net",
                     "localhost.evil.example", "[::1", "127.0.0.1:abc", "127.0.0.1:", "a b", "::1"] {
            let result = evaluate(["host": host, "authorization": "Bearer \(serverToken)"])
            XCTAssertFalse(result.allowed, "Host '\(host)' must be rejected")
            XCTAssertEqual(result.status, 403)
            XCTAssertEqual(result.error, "host_not_allowed")
        }
    }

    func testConfiguredAllowedHostsReplaceTheDefault() {
        let headers = ["host": "bookcast.example.internal", "authorization": "Bearer \(serverToken)"]
        XCTAssertFalse(evaluate(headers).allowed)
        let exact = BookCastAgentServer.evaluateAgentAuth(
            headers: headers, serverAuthToken: serverToken, agentRemoteToken: "",
            allowedHosts: ["bookcast.example.internal"])
        XCTAssertTrue(exact.allowed)
        let wildcard = BookCastAgentServer.evaluateAgentAuth(
            headers: headers, serverAuthToken: serverToken, agentRemoteToken: "",
            allowedHosts: ["*.example.internal"])
        XCTAssertTrue(wildcard.allowed)
        let noTailnet = BookCastAgentServer.evaluateAgentAuth(
            headers: ["host": "mac.example-tailnet.ts.net", "authorization": "Bearer \(serverToken)"],
            serverAuthToken: serverToken, agentRemoteToken: "", allowedHosts: [])
        XCTAssertFalse(noTailnet.allowed, "an empty list leaves only loopback names")
        XCTAssertTrue(BookCastAgentServer.evaluateAgentAuth(
            headers: ["host": "localhost:18790", "authorization": "Bearer \(serverToken)"],
            serverAuthToken: serverToken, agentRemoteToken: "", allowedHosts: []).allowed)
    }

    func testBrowserFetchMetadataIsRejectedWith403() {
        for site in ["same-origin", "same-site", "cross-site", "Cross-Site"] {
            let result = evaluate(["sec-fetch-site": site, "host": "127.0.0.1:18790", "authorization": "Bearer \(serverToken)"])
            XCTAssertFalse(result.allowed, "Sec-Fetch-Site '\(site)' must be rejected")
            XCTAssertEqual(result.status, 403)
            XCTAssertEqual(result.error, "browser_fetch_forbidden")
        }
        XCTAssertTrue(evaluate(["sec-fetch-site": "none", "authorization": "Bearer \(serverToken)"]).allowed)
    }

    func testAgentTokenReplacesTheServerTokenWhenConfigured() {
        let withAgentToken = evaluate(["authorization": "Bearer \(agentToken)"], agentRemoteToken: agentToken)
        XCTAssertTrue(withAgentToken.allowed)

        let withServerToken = evaluate(["authorization": "Bearer \(serverToken)"], agentRemoteToken: agentToken)
        XCTAssertFalse(withServerToken.allowed, "the server token is no longer valid on agent routes")
        XCTAssertEqual(withServerToken.status, 401)
        XCTAssertEqual(withServerToken.error, "invalid_bearer_token")

        let agentTokenNotConfigured = evaluate(["authorization": "Bearer \(agentToken)"])
        XCTAssertFalse(agentTokenNotConfigured.allowed)
    }

    func testNothingIsAcceptedWhenNoCredentialIsConfigured() {
        // Fail closed: an empty expected token never matches, whatever the caller sends
        for value in ["Bearer ", "Bearer x", "Bearer \(serverToken)"] {
            let result = BookCastAgentServer.evaluateAgentAuth(
                headers: ["authorization": value],
                serverAuthToken: "",
                agentRemoteToken: ""
            )
            XCTAssertFalse(result.allowed, "Authorization '\(value)' must not be accepted")
            XCTAssertEqual(result.status, 401)
        }
    }

    func testConstantTimeEquals() {
        XCTAssertTrue(BookCastAgentServer.constantTimeEquals("abc123", "abc123"))
        XCTAssertFalse(BookCastAgentServer.constantTimeEquals("abc123", "abc124"))
        XCTAssertFalse(BookCastAgentServer.constantTimeEquals("abc123", "abc12"))
        XCTAssertFalse(BookCastAgentServer.constantTimeEquals("abc123", ""))
        XCTAssertFalse(BookCastAgentServer.constantTimeEquals("", ""), "two empty strings never authenticate")
        XCTAssertTrue(BookCastAgentServer.constantTimeEquals("tökén", "tökén"))
    }

    func testMcpClientConfigUsesAPlaceholderUnlessATokenIsPassed() throws {
        let placeholder = BookCastAgentServer.formatMcpClientConfig(client: "http", port: 18790, token: nil)
        XCTAssertTrue(placeholder.contains(BookCastAgentServer.tokenPlaceholder))
        XCTAssertTrue(placeholder.contains("http://127.0.0.1:18790/mcp"))

        let explicit = BookCastAgentServer.formatMcpClientConfig(client: "vscode", port: 20001, token: "shown-token")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(explicit.utf8)) as? [String: Any])
        let servers = try XCTUnwrap(object["servers"] as? [String: Any])
        let entry = try XCTUnwrap(servers["bookcast"] as? [String: Any])
        XCTAssertEqual(entry["url"] as? String, "http://127.0.0.1:20001/mcp")
        XCTAssertEqual((entry["headers"] as? [String: String])?["Authorization"], "Bearer shown-token")

        let stdio = BookCastAgentServer.formatMcpClientConfig(client: "stdio", port: 18790, token: "shown-token")
        XCTAssertFalse(stdio.contains("shown-token"), "the stdio proxy reads the credential itself")
    }
}
