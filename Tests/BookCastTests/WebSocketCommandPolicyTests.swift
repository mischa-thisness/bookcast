import XCTest
@testable import BookCast

final class WebSocketCommandPolicyTests: XCTestCase {
    func testViewOnlyRefusesEveryControlCommand() {
        for command in [
            "mouse_move", "mouse_down", "mouse_up", "mouse_click", "scroll", "key", "combo", "text",
            "clipboard_get", "clipboard_set", "virtual_display", "display_preset", "privacy_curtain", "keep_awake",
        ] {
            XCTAssertTrue(BookCastServer.viewOnlyRefusedCommands.contains(command), "\(command) must be refused in view-only mode")
        }
    }

    func testViewOnlyKeepsViewingCommands() {
        for command in ["ping", "config", "request_keyframe", "wake"] {
            XCTAssertFalse(BookCastServer.viewOnlyRefusedCommands.contains(command), "\(command) is needed to watch the stream")
        }
    }

    func testWebSocketAndAgentInputLimitsMatch() {
        XCTAssertEqual(BookCastAgentServer.maxInputTextChars, 4096)
        XCTAssertEqual(BookCastAgentServer.maxClipboardWriteBytes, 262_144)
        // A maximal clipboard upload, even with every byte JSON-escaped, still fits in one client frame
        XCTAssertGreaterThanOrEqual(WebSocketFraming.maxClientPayloadBytes, 2 * BookCastAgentServer.maxClipboardWriteBytes + 1024)
    }
}
