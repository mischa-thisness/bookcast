import XCTest
@testable import BookCast

final class BrowserOriginPolicyTests: XCTestCase {
    func testSameOriginMatchesHostAndPort() {
        XCTAssertTrue(BrowserOriginPolicy.isSameOrigin(origin: "http://127.0.0.1:18790", host: "127.0.0.1:18790"))
        XCTAssertTrue(BrowserOriginPolicy.isSameOrigin(origin: "https://mac.example-tailnet.ts.net", host: "mac.example-tailnet.ts.net"))
        XCTAssertTrue(BrowserOriginPolicy.isSameOrigin(origin: "https://mac.example-tailnet.ts.net", host: "mac.example-tailnet.ts.net:443"))
        XCTAssertTrue(BrowserOriginPolicy.isSameOrigin(origin: "https://mac.example-tailnet.ts.net:8444", host: "MAC.example-tailnet.ts.net:8444"))
        XCTAssertTrue(BrowserOriginPolicy.isSameOrigin(origin: "http://[::1]:18790", host: "[::1]:18790"))
    }

    func testOtherPortsHostsAndSchemesDoNotMatch() {
        // Same site, different origin: another port on the Mac, another machine in the tailnet
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "http://127.0.0.1:8080", host: "127.0.0.1:18790"))
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "https://other.example-tailnet.ts.net", host: "mac.example-tailnet.ts.net"))
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "https://mac.example-tailnet.ts.net:8444", host: "mac.example-tailnet.ts.net"))
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "null", host: "127.0.0.1:18790"))
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "file://", host: "127.0.0.1:18790"))
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "http://127.0.0.1:18790", host: nil))
        XCTAssertFalse(BrowserOriginPolicy.isSameOrigin(origin: "http://127.0.0.1:18790/path", host: "127.0.0.1:18790"))
    }

    func testRefusalAllowsNonBrowserAndSameOriginRequests() {
        XCTAssertNil(BrowserOriginPolicy.refusal(headers: ["host": "127.0.0.1:18790"]), "scripts send no Origin")
        XCTAssertNil(BrowserOriginPolicy.refusal(headers: [
            "host": "mac.example-tailnet.ts.net", "origin": "https://mac.example-tailnet.ts.net", "sec-fetch-site": "same-origin",
        ]))
        XCTAssertNil(BrowserOriginPolicy.refusal(headers: ["host": "127.0.0.1:18790", "sec-fetch-site": "none"]))
    }

    func testRefusalBlocksCrossOriginAndSameSitePages() {
        XCTAssertEqual(BrowserOriginPolicy.refusal(headers: [
            "host": "mac.example-tailnet.ts.net", "origin": "https://other.example-tailnet.ts.net",
        ]), "cross_origin_forbidden")
        XCTAssertEqual(BrowserOriginPolicy.refusal(headers: [
            "host": "127.0.0.1:18790", "sec-fetch-site": "same-site",
        ]), "cross_origin_forbidden")
        XCTAssertEqual(BrowserOriginPolicy.refusal(headers: [
            "host": "127.0.0.1:18790", "sec-fetch-site": "cross-site",
        ]), "cross_origin_forbidden")
    }
}
