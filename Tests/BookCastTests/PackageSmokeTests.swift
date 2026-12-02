import XCTest
@testable import BookCast

/// Proves that the test bundle links against the server sources and can reach internal API.
final class PackageSmokeTests: XCTestCase {
    func testVersionIsSemanticVersion() {
        let parts = BookCastConfigStore.version.split(separator: ".")
        XCTAssertEqual(parts.count, 3, "expected MAJOR.MINOR.PATCH, got \(BookCastConfigStore.version)")
        for part in parts {
            XCTAssertNotNil(Int(part), "version component '\(part)' is not a number")
        }
    }

    func testVirtualDisplayProfileNormalisation() {
        XCTAssertEqual(VirtualDisplayManager.normalizeProfile("16:9"), "16:9")
        XCTAssertEqual(VirtualDisplayManager.normalizeProfile(" Desktop "), "16:9")
        XCTAssertEqual(VirtualDisplayManager.normalizeProfile("4K"), "16:9")
        XCTAssertEqual(VirtualDisplayManager.normalizeProfile("phone"), "phone")
        XCTAssertEqual(VirtualDisplayManager.normalizeProfile("anything else"), "phone")
    }
}
