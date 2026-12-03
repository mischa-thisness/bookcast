import XCTest
@testable import BookCast

/// Hardware-keyboard events from the PWA carry the browser's physical key code. These tests pin
/// the code-to-virtual-key table and the fallbacks used when a client sends no usable code.
final class KeyMappingTests: XCTestCase {
    func testPhysicalCodeWinsOverTheProducedCharacter() {
        // Shift+1 arrives as key "!" with code "Digit1": the Mac must press its 1 key.
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "!", code: "Digit1"), 18)
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "{", code: "BracketLeft"), 33)
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "\"", code: "Quote"), 39)
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "Shift", code: "ShiftRight"), 60)
    }

    func testForwardDeleteIsNotBackspace() {
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "Delete", code: "Delete"), 117)
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "forwarddelete", code: nil), 117)
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "Backspace", code: "Backspace"), 51)
        // The agent API's "delete" keeps meaning the Mac's Delete (Backspace) key.
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "delete", code: nil), 51)
    }

    func testNamedKeysStillResolveWithoutACode() {
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "Enter", code: nil), 36)
        XCTAssertEqual(InputAndSystem.resolveKeyCode(key: "a", code: "Unidentified"), 0)
        XCTAssertNil(InputAndSystem.resolveKeyCode(key: "!", code: nil))
    }

    func testUnicodeFallbackOnlyForPlainPrintableCharacters() {
        XCTAssertEqual(InputAndSystem.unicodeFallbackText(key: "!", modifiers: ["shift"]), "!")
        XCTAssertEqual(InputAndSystem.unicodeFallbackText(key: "é", modifiers: []), "é")
        XCTAssertNil(InputAndSystem.unicodeFallbackText(key: "!", modifiers: ["cmd"]))
        XCTAssertNil(InputAndSystem.unicodeFallbackText(key: "F13", modifiers: []))
        XCTAssertNil(InputAndSystem.unicodeFallbackText(key: "\u{7F}", modifiers: []))
    }

    func testPhysicalTableAgreesWithTheNamedTable() {
        // A physical code that is also a named-key spelling must mean the same key, except
        // "Delete": the browser's forward delete versus the Mac's Delete (Backspace) key.
        for (code, vk) in InputAndSystem.physicalKeyCodeMap where code != "Delete" {
            if let named = InputAndSystem.keyCodeMap[code.lowercased()] {
                XCTAssertEqual(named, vk, code)
            }
        }
    }
}
