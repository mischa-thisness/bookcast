import XCTest
@testable import BookCast

final class WebSocketFramingTests: XCTestCase {
    /// Builds a frame the way a browser sends it: FIN set, optionally masked.
    private func clientFrame(opcode: UInt8, payload: Data, maskKey: [UInt8]?) -> Data {
        var out = Data([0x80 | (opcode & 0x0F)])
        let maskBit: UInt8 = maskKey == nil ? 0x00 : 0x80
        let count = payload.count
        if count < 126 {
            out.append(maskBit | UInt8(count))
        } else if count <= 65535 {
            out.append(maskBit | 126)
            out.append(UInt8((count >> 8) & 0xFF))
            out.append(UInt8(count & 0xFF))
        } else {
            out.append(maskBit | 127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((UInt64(count) >> UInt64(shift)) & 0xFF))
            }
        }
        if let maskKey {
            out.append(contentsOf: maskKey)
            var masked = [UInt8](payload)
            for i in 0..<masked.count {
                masked[i] ^= maskKey[i % 4]
            }
            out.append(contentsOf: masked)
        } else {
            out.append(payload)
        }
        return out
    }

    private func patternedPayload(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    func testAcceptKeyMatchesRFC6455Example() {
        XCTAssertEqual(
            WebSocketFraming.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        )
        // Surrounding whitespace in the header value is ignored
        XCTAssertEqual(
            WebSocketFraming.acceptKey(for: "  dGhlIHNhbXBsZSBub25jZQ== "),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        )
    }

    func testEncodeFrameHeaderLengths() {
        // payload size -> expected header size (2, 2+2 or 2+8 bytes; server frames are unmasked)
        let cases: [(size: Int, header: Int, lengthByte: UInt8)] = [
            (0, 2, 0), (125, 2, 125), (126, 4, 126), (65535, 4, 126), (65536, 10, 127),
        ]
        for c in cases {
            let frame = WebSocketFraming.encodeFrame(opcode: 0x02, payload: patternedPayload(c.size))
            XCTAssertEqual(frame.count, c.header + c.size, "size \(c.size)")
            XCTAssertEqual(frame[0], 0x82, "FIN + binary opcode, size \(c.size)")
            XCTAssertEqual(frame[1], c.lengthByte, "length byte without mask bit, size \(c.size)")
        }
        let frame126 = WebSocketFraming.encodeFrame(opcode: 0x01, payload: patternedPayload(300))
        XCTAssertEqual(frame126[0], 0x81)
        XCTAssertEqual([frame126[2], frame126[3]], [0x01, 0x2C], "300 as 16-bit big-endian")
    }

    func testUnmaskedRoundTripAcrossLengthBoundaries() {
        for size in [0, 1, 125, 126, 127, 65535, 65536] {
            let payload = patternedPayload(size)
            let frame = WebSocketFraming.encodeFrame(opcode: 0x02, payload: payload)
            guard let parsed = WebSocketFraming.parseNextFrame(from: frame) else {
                XCTFail("frame with \(size)-byte payload did not parse")
                continue
            }
            XCTAssertEqual(parsed.opcode, 0x02, "size \(size)")
            XCTAssertEqual(parsed.payload, payload, "size \(size)")
            XCTAssertEqual(parsed.bytesConsumed, frame.count, "size \(size)")
        }
    }

    func testMaskedClientFramesAreUnmasked() {
        let key: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        for size in [0, 5, 125, 126, 65535, 65536] {
            let payload = patternedPayload(size)
            let frame = clientFrame(opcode: 0x01, payload: payload, maskKey: key)
            guard let parsed = WebSocketFraming.parseNextFrame(from: frame) else {
                XCTFail("masked frame with \(size)-byte payload did not parse")
                continue
            }
            XCTAssertEqual(parsed.opcode, 0x01, "size \(size)")
            XCTAssertEqual(parsed.payload, payload, "size \(size)")
            XCTAssertEqual(parsed.bytesConsumed, frame.count, "size \(size)")
        }
    }

    func testMaskedHelloFromRFC6455() {
        // RFC 6455 section 5.7: a single-frame masked text message containing "Hello"
        let frame = Data([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58])
        let parsed = WebSocketFraming.parseNextFrame(from: frame)
        XCTAssertEqual(parsed?.opcode, 0x01)
        XCTAssertEqual(parsed?.payload, Data("Hello".utf8))
        XCTAssertEqual(parsed?.bytesConsumed, 11)
    }

    func testIncompleteFramesReturnNil() {
        let key: [UInt8] = [1, 2, 3, 4]
        let frames = [
            clientFrame(opcode: 0x01, payload: patternedPayload(10), maskKey: key),
            clientFrame(opcode: 0x02, payload: patternedPayload(300), maskKey: key),
            clientFrame(opcode: 0x02, payload: patternedPayload(300), maskKey: nil),
            clientFrame(opcode: 0x02, payload: patternedPayload(70000), maskKey: key),
        ]
        for frame in frames {
            // Every strict prefix around the header, plus one byte short of complete
            let cuts = Array(0..<min(16, frame.count)) + [frame.count - 1]
            for cut in cuts {
                XCTAssertNil(
                    WebSocketFraming.parseNextFrame(from: frame.prefix(cut)),
                    "prefix of \(cut) bytes out of \(frame.count) must not parse"
                )
            }
            XCTAssertNotNil(WebSocketFraming.parseNextFrame(from: frame))
        }
    }

    func testDeclaredLengthAboveSixteenMebibytesIsNotParsed() {
        let limit: UInt64 = 16 * 1024 * 1024
        func header(declaring length: UInt64) -> Data {
            var out = Data([0x82, 127])
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((length >> UInt64(shift)) & 0xFF))
            }
            return out
        }
        // One byte over the limit, and the largest value the wire format can express
        XCTAssertNil(WebSocketFraming.parseNextFrame(from: header(declaring: limit + 1) + Data(count: 64)))
        XCTAssertNil(WebSocketFraming.parseNextFrame(from: header(declaring: UInt64.max) + Data(count: 64)))
    }

    func testConsecutiveFramesAreConsumedOneAtATime() {
        let key: [UInt8] = [9, 8, 7, 6]
        let first = clientFrame(opcode: 0x01, payload: Data("one".utf8), maskKey: key)
        let second = clientFrame(opcode: 0x09, payload: Data("ping".utf8), maskKey: key)
        var buffer = first + second

        let a = WebSocketFraming.parseNextFrame(from: buffer)
        XCTAssertEqual(a?.payload, Data("one".utf8))
        XCTAssertEqual(a?.bytesConsumed, first.count)
        buffer.removeFirst(a?.bytesConsumed ?? 0)

        let b = WebSocketFraming.parseNextFrame(from: buffer)
        XCTAssertEqual(b?.opcode, 0x09)
        XCTAssertEqual(b?.payload, Data("ping".utf8))
        buffer.removeFirst(b?.bytesConsumed ?? 0)

        XCTAssertTrue(buffer.isEmpty)
        XCTAssertNil(WebSocketFraming.parseNextFrame(from: buffer))
    }

    func testParsingASliceThatDoesNotStartAtIndexZero() {
        let frame = clientFrame(opcode: 0x01, payload: Data("slice".utf8), maskKey: [4, 3, 2, 1])
        let padded = Data([0xEE, 0xEE, 0xEE]) + frame
        let slice = padded.dropFirst(3)
        XCTAssertNotEqual(slice.startIndex, 0)
        let parsed = WebSocketFraming.parseNextFrame(from: slice)
        XCTAssertEqual(parsed?.payload, Data("slice".utf8))
        XCTAssertEqual(parsed?.bytesConsumed, frame.count)
    }

    func testOpcodeIgnoresReservedBits() {
        // FIN + RSV1 set, opcode 0x2
        let frame = Data([0xC2, 0x01, 0xAB])
        XCTAssertEqual(WebSocketFraming.parseNextFrame(from: frame)?.opcode, 0x02)
    }
}
