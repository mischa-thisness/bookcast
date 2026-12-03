import XCTest
@testable import BookCast

final class ServerIdentityTests: XCTestCase {
    private let nonce = "00112233445566778899aabbccddeeff"

    func testProofMatchesTheSharedVectors() {
        // The same vectors are checked by the Python self-test (bookcast_mcp.py), so the Swift
        // server and the Python proxy agree on the message format. The PWA does not check the
        // proof: a listener squatting on the port would also serve the PWA's own page.
        XCTAssertEqual(
            BookCastServer.identityProof(token: "example-token-0123456789", label: "server", nonce: nonce),
            "f5cdceae04f8c094e486b3f6387853dbd2b8cd470493ee78595219dac9d5c0da"
        )
        XCTAssertEqual(
            BookCastServer.identityProof(token: "example-token-0123456789", label: "agent", nonce: nonce),
            "298eff0dfc134b88fe3c0df644bc3058a902a8c7541e5a9d6290a1757f4248c3"
        )
    }

    func testProofDependsOnTokenAndNonce() {
        let a = BookCastServer.identityProof(token: "token-a", label: "server", nonce: nonce)
        XCTAssertNotEqual(a, BookCastServer.identityProof(token: "token-b", label: "server", nonce: nonce))
        XCTAssertNotEqual(a, BookCastServer.identityProof(token: "token-a", label: "server", nonce: String(nonce.reversed())))
        XCTAssertFalse(a.contains("token-a"))
    }

    func testNonceMustBeLongLowerCaseHex() {
        XCTAssertTrue(BookCastServer.isValidIdentityNonce(nonce))
        XCTAssertTrue(BookCastServer.isValidIdentityNonce(String(repeating: "a", count: 128)))
        XCTAssertFalse(BookCastServer.isValidIdentityNonce(String(nonce.prefix(31))), "too short to be unpredictable")
        XCTAssertFalse(BookCastServer.isValidIdentityNonce(String(repeating: "a", count: 129)))
        XCTAssertFalse(BookCastServer.isValidIdentityNonce(nonce.uppercased()))
        XCTAssertFalse(BookCastServer.isValidIdentityNonce(String(nonce.dropLast(2)) + ":x"))
    }
}
