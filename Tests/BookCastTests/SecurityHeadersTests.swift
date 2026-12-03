import XCTest
@testable import BookCast

final class SecurityHeadersTests: XCTestCase {
    private func directives(_ headers: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for part in (headers["Content-Security-Policy"] ?? "").split(separator: ";") {
            let words = part.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard let name = words.first else { continue }
            out[String(name)] = words.count > 1 ? String(words[1]) : ""
        }
        return out
    }

    func testStaticFilesGetALockedDownPolicy() {
        let headers = BookCastServer.staticSecurityHeaders(host: "127.0.0.1:18790")
        let csp = directives(headers)
        XCTAssertEqual(csp["default-src"], "'self'")
        XCTAssertEqual(csp["script-src"], "'self'")
        XCTAssertEqual(csp["style-src"], "'self'", "no 'unsafe-inline': the page has no inline style")
        XCTAssertEqual(csp["frame-ancestors"], "'none'")
        XCTAssertEqual(csp["object-src"], "'none'")
        XCTAssertEqual(headers["X-Frame-Options"], "DENY")
        XCTAssertEqual(headers["Cross-Origin-Opener-Policy"], "same-origin")
    }

    func testPwaLoginOnlyDeletesTheLegacyTokenCookie() {
        let cookie = BookCastServer.legacyTokenCookieDeletion
        XCTAssertTrue(cookie.hasPrefix("bookcast_token=;"), "the value is empty: no token is ever put in a cookie")
        XCTAssertTrue(cookie.contains("Max-Age=0"))
        XCTAssertTrue(cookie.contains("Path=/"), "same path as the cookie earlier builds set, or the browser keeps it")
    }

    func testConnectSrcNamesTheRequestHostsWebSocketOrigin() {
        let csp = directives(BookCastServer.staticSecurityHeaders(host: "Mac.example-tailnet.ts.net:8444"))
        XCTAssertEqual(csp["connect-src"], "'self' ws://mac.example-tailnet.ts.net:8444 wss://mac.example-tailnet.ts.net:8444")
        let v6 = directives(BookCastServer.staticSecurityHeaders(host: "[::1]:18790"))
        XCTAssertEqual(v6["connect-src"], "'self' ws://[::1]:18790 wss://[::1]:18790")
    }

    func testHostileHostHeadersCannotAddDirectives() {
        for host in ["evil.example;script-src *", "a b", "x'y", "*.example", "", "evil.example:80;img-src *"] {
            let csp = directives(BookCastServer.staticSecurityHeaders(host: host))
            XCTAssertEqual(csp["connect-src"], "'self'", "Host \(host)")
            XCTAssertEqual(csp["script-src"], "'self'", "Host \(host)")
        }
        XCTAssertEqual(directives(BookCastServer.staticSecurityHeaders(host: nil))["connect-src"], "'self'")
    }
}
