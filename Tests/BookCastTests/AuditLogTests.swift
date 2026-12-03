import XCTest
@testable import BookCast

final class AuditLogTests: XCTestCase {
    func testEveryControlCommandIsAuditedOrCounted() {
        // Anything view-only mode refuses changes the Mac, so it must leave a trace.
        let traced = BookCastAudit.auditedCommands.union(BookCastAudit.inputCommands)
        XCTAssertTrue(BookCastServer.viewOnlyRefusedCommands.isSubset(of: traced))
        XCTAssertTrue(BookCastAudit.auditedCommands.isDisjoint(with: BookCastAudit.inputCommands))
    }

    func testCommandLinesCarryTheTypeOnly() {
        let line = BookCastAudit.viewerCommandLine(sessionID: "ABCDEF12-rest-of-id", type: "clipboard_set", refused: false)
        XCTAssertEqual(line, "viewer command session=abcdef12 type=clipboard_set refused=false")
    }

    func testTokensAreReducedToSafeCharacters() {
        XCTAssertEqual(BookCastAudit.token("Display_Preset"), "display_preset")
        XCTAssertEqual(BookCastAudit.token("a b\nc\"d"), "abcd")
        XCTAssertEqual(BookCastAudit.token(""), "-")
        XCTAssertEqual(BookCastAudit.token(String(repeating: "x", count: 100)).count, 48)
    }
}
