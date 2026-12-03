import XCTest
@testable import BookCast

/// Typed text is posted as Unicode keyboard events in small UTF-16 chunks. A chunk boundary
/// must never fall inside a character, or an emoji is typed as two invalid surrogate halves.
final class TextChunkingTests: XCTestCase {
    func testChunksNeverSplitASurrogatePair() {
        // 15 ASCII units then an emoji (2 units): a fixed 16-unit cut would split the emoji.
        let text = String(repeating: "a", count: 15) + "\u{1F600}" + "b"
        let chunks = InputAndSystem.unicodeChunks(text, maxUnits: 16)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].count, 15)
        for chunk in chunks {
            XCTAssertNotNil(String(utf16CodeUnits: chunk, count: chunk.count).unicodeScalars.first)
            XCTAssertFalse(UTF16.isTrailSurrogate(chunk[0]), "chunk starts with a trailing surrogate")
            XCTAssertFalse(UTF16.isLeadSurrogate(chunk[chunk.count - 1]), "chunk ends with a leading surrogate")
        }
        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
    }

    func testChunksRespectTheSizeLimitAndKeepEveryUnit() {
        let text = String(repeating: "xyz", count: 20)
        let chunks = InputAndSystem.unicodeChunks(text, maxUnits: 16)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 16 })
        XCTAssertEqual(chunks.flatMap { $0 }, Array(text.utf16))
        XCTAssertTrue(InputAndSystem.unicodeChunks("").isEmpty)
    }

    func testAComposedCharacterLongerThanTheLimitStaysWhole() {
        // Family emoji: four people joined by zero-width joiners, 11 UTF-16 units.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let chunks = InputAndSystem.unicodeChunks("a" + family, maxUnits: 8)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[1], Array(family.utf16))
    }
}
