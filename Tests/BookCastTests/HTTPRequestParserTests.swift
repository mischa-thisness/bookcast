import XCTest
@testable import BookCast

final class HTTPRequestParserTests: XCTestCase {
    private func parsed(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> ParsedHTTPRequest? {
        parsed(Data(text.utf8), file: file, line: line)
    }

    private func parsed(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> ParsedHTTPRequest? {
        if case .request(let request) = HTTPRequestParser.parse(data) {
            return request
        }
        XCTFail("expected a complete request", file: file, line: line)
        return nil
    }

    /// True while more bytes are needed: the head has not arrived, or the body has not.
    private func isIncomplete(_ data: Data) -> Bool {
        switch HTTPRequestParser.parse(data) {
        case .incomplete, .awaitingBody: return true
        default: return false
        }
    }

    private func isHeadTooLarge(_ data: Data) -> Bool {
        if case .headTooLarge = HTTPRequestParser.parse(data) { return true }
        return false
    }

    private func duplicateHeaderName(_ text: String) -> String? {
        if case .duplicateHeader(let name) = HTTPRequestParser.parse(Data(text.utf8)) { return name }
        return nil
    }

    private func isUnsupportedTransferEncoding(_ text: String) -> Bool {
        if case .unsupportedTransferEncoding = HTTPRequestParser.parse(Data(text.utf8)) { return true }
        return false
    }

    private func isMalformed(_ data: Data) -> Bool {
        if case .malformed = HTTPRequestParser.parse(data) { return true }
        return false
    }

    private func isInvalidContentLength(_ data: Data) -> Bool {
        if case .invalidContentLength = HTTPRequestParser.parse(data) { return true }
        return false
    }

    func testSimpleGetWithQueryAndHeaders() {
        let text = "GET /api/status?token=abc&x=1 HTTP/1.1\r\nHost: localhost:18790\r\nX-Thing:   spaced value  \r\n\r\n"
        guard let request = parsed(text) else { return }
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.target, "/api/status?token=abc&x=1")
        XCTAssertEqual(request.path, "/api/status")
        XCTAssertEqual(request.query, ["token": "abc", "x": "1"])
        XCTAssertEqual(request.headers["host"], "localhost:18790")
        XCTAssertEqual(request.headers["x-thing"], "spaced value")
        XCTAssertTrue(request.body.isEmpty)
        XCTAssertEqual(request.bytesConsumed, text.utf8.count)
    }

    func testMethodIsUpperCasedAndHeaderNamesLowerCased() {
        guard let request = parsed("post /mcp HTTP/1.1\r\nAUTHORIZATION: Bearer abc\r\nOrigin: https://example.com\r\n\r\n") else { return }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/mcp")
        XCTAssertEqual(request.headers["authorization"], "Bearer abc")
        XCTAssertEqual(request.headers["origin"], "https://example.com")
        XCTAssertNil(request.headers["Origin"])
    }

    func testHeaderValueKeepsColonsAfterTheFirst() {
        guard let request = parsed("GET / HTTP/1.1\r\nReferer: http://127.0.0.1:18790/\r\n\r\n") else { return }
        XCTAssertEqual(request.headers["referer"], "http://127.0.0.1:18790/")
        XCTAssertEqual(request.path, "/")
        XCTAssertTrue(request.query.isEmpty)
    }

    func testEveryPrefixOfTheHeadIsIncomplete() {
        let head = Data("GET /health HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n".utf8)
        for cut in 0..<head.count {
            XCTAssertTrue(isIncomplete(head.prefix(cut)), "a \(cut)-byte prefix must wait for more data")
        }
        XCTAssertNotNil(parsed(head))
    }

    func testBodyArrivingInALaterRead() {
        let head = "POST /api/v1/input HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 16\r\n\r\n"
        let body = "{\"confirm\":true}"
        XCTAssertEqual(body.utf8.count, 16)

        var buffer = Data(head.utf8)
        XCTAssertTrue(isIncomplete(buffer), "head only")
        buffer.append(Data(body.utf8.prefix(7)))
        XCTAssertTrue(isIncomplete(buffer), "head plus half of the body")
        buffer.append(Data(body.utf8.dropFirst(7)))

        guard let request = parsed(buffer) else { return }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.body, Data(body.utf8))
        XCTAssertEqual(request.bytesConsumed, buffer.count)
    }

    func testBytesAfterTheDeclaredBodyAreNotConsumed() {
        let first = "POST /api/auth HTTP/1.1\r\nContent-Length: 4\r\n\r\nabcd"
        let trailing = "GET /health HTTP/1.1\r\n\r\n"
        guard let request = parsed(first + trailing) else { return }
        XCTAssertEqual(request.body, Data("abcd".utf8))
        XCTAssertEqual(request.bytesConsumed, first.utf8.count)
    }

    func testMissingContentLengthMeansNoBody() {
        let head = "POST /api/wake HTTP/1.1\r\nHost: localhost\r\n\r\n"
        guard let request = parsed(head + "ignored-bytes") else { return }
        XCTAssertTrue(request.body.isEmpty)
        XCTAssertEqual(request.bytesConsumed, head.utf8.count)
    }

    func testNegativeContentLengthIsRejected() {
        XCTAssertTrue(isInvalidContentLength(Data("POST /mcp HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)))
    }

    func testContentLengthAboveTheLimitIsRejectedBeforeTheBodyArrives() {
        let tooLarge = HTTPRequestParser.maxBodyBytes + 1
        guard case .bodyTooLarge = HTTPRequestParser.parse(Data("POST /mcp HTTP/1.1\r\nContent-Length: \(tooLarge)\r\n\r\n".utf8)) else {
            return XCTFail("a body over the limit is refused as too large (413), not as malformed")
        }
    }

    func testContentLengthAtTheLimitWaitsForTheBody() {
        let atLimit = HTTPRequestParser.maxBodyBytes
        XCTAssertTrue(isIncomplete(Data("POST /mcp HTTP/1.1\r\nContent-Length: \(atLimit)\r\n\r\npartial".utf8)))
    }

    func testRequestLineWithoutATargetIsMalformed() {
        XCTAssertTrue(isMalformed(Data("GARBAGE\r\n\r\n".utf8)))
        XCTAssertTrue(isMalformed(Data("\r\n\r\n".utf8)))
    }

    func testHeadThatIsNotUTF8IsMalformed() {
        var data = Data("GET / HTTP/1.1\r\nX-Bad: ".utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0xC0])
        data.append(Data("\r\n\r\n".utf8))
        XCTAssertTrue(isMalformed(data))
    }

    func testBinaryBodyIsReturnedUntouched() {
        let body = Data([0x00, 0xFF, 0x0D, 0x0A, 0x0D, 0x0A, 0x80])
        var data = Data("POST /api/v1/clipboard HTTP/1.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        data.append(body)
        guard let request = parsed(data) else { return }
        XCTAssertEqual(request.body, body)
        XCTAssertEqual(request.bytesConsumed, data.count)
    }

    // MARK: - Framing ambiguity (request smuggling) and size limits

    func testTransferEncodingIsRefusedInAnyForm() {
        XCTAssertTrue(isUnsupportedTransferEncoding("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nabcd\r\n0\r\n\r\n"))
        XCTAssertTrue(isUnsupportedTransferEncoding("POST /mcp HTTP/1.1\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\nabcd"))
        XCTAssertTrue(isUnsupportedTransferEncoding("POST /mcp HTTP/1.1\r\ntransfer-encoding: identity\r\n\r\n"))
    }

    func testRepeatedFramingAndCredentialHeadersAreRefused() {
        XCTAssertEqual(duplicateHeaderName("POST /mcp HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx"), "content-length")
        XCTAssertEqual(duplicateHeaderName("GET / HTTP/1.1\r\nHost: a\r\nhost: b\r\n\r\n"), "host")
        XCTAssertEqual(duplicateHeaderName("GET / HTTP/1.1\r\nAuthorization: Bearer a\r\nAuthorization: Bearer b\r\n\r\n"), "authorization")
        XCTAssertEqual(duplicateHeaderName("GET /ws HTTP/1.1\r\nOrigin: https://a.example\r\nOrigin: https://b.example\r\n\r\n"), "origin")
        // Other repeated fields still keep their last value
        guard let request = parsed("GET / HTTP/1.1\r\nAccept: a\r\nAccept: b\r\n\r\n") else { return }
        XCTAssertEqual(request.headers["accept"], "b")
    }

    func testContentLengthMustBePlainDigits() {
        for value in ["abc", "+4", "4 4", "0x10", "", "4.0", "99999999999"] {
            XCTAssertTrue(
                isInvalidContentLength(Data("POST /mcp HTTP/1.1\r\nContent-Length: \(value)\r\n\r\nabcd".utf8)),
                "Content-Length '\(value)' must be refused, not read as 0"
            )
        }
    }

    func testHeaderLinesMustBeNameColonValue() {
        XCTAssertTrue(isMalformed(Data("GET / HTTP/1.1\r\nNoColonHere\r\n\r\n".utf8)), "line without a colon")
        XCTAssertTrue(isMalformed(Data("GET / HTTP/1.1\r\nContent-Length : 4\r\n\r\nabcd".utf8)), "white space before the colon")
        XCTAssertTrue(isMalformed(Data("GET / HTTP/1.1\r\nX-A: 1\r\n folded: 2\r\n\r\n".utf8)), "obs-fold continuation line")
        XCTAssertTrue(isMalformed(Data("GET / HTTP/1.1\r\n: empty-name\r\n\r\n".utf8)), "empty field name")
        XCTAssertTrue(isMalformed(Data("GET / HTTP/1.1\r\nX-A: 1\nContent-Length: 4\r\n\r\nabcd".utf8)), "bare LF inside the head")
        XCTAssertTrue(isMalformed(Data("GET / HTTP/1.1\r\nX-A: 1\rX-B: 2\r\n\r\n".utf8)), "bare CR inside the head")
    }

    func testRequestLineNeedsMethodTargetAndHTTP1Version() {
        XCTAssertTrue(isMalformed(Data("GET /\r\n\r\n".utf8)))
        XCTAssertTrue(isMalformed(Data("GET / HTTP/2.0\r\n\r\n".utf8)))
        XCTAssertTrue(isMalformed(Data("GET  / HTTP/1.1\r\n\r\n".utf8)))
        XCTAssertNotNil(parsed("GET / HTTP/1.0\r\n\r\n"))
    }

    func testUnterminatedHeadIsCappedAndAnOversizedHeadIsRefused() {
        let filler = String(repeating: "a", count: HTTPRequestParser.maxHeadBytes)
        XCTAssertTrue(isHeadTooLarge(Data("GET / HTTP/1.1\r\nX-Fill: \(filler)".utf8)), "no blank line after the cap")
        XCTAssertTrue(isHeadTooLarge(Data("GET / HTTP/1.1\r\nX-Fill: \(filler)\r\n\r\n".utf8)), "complete but oversized head")
        let fits = String(repeating: "a", count: HTTPRequestParser.maxHeadBytes - 200)
        XCTAssertNotNil(parsed("GET / HTTP/1.1\r\nX-Fill: \(fits)\r\n\r\n"))
    }

    func testAwaitingBodyReportsTheHeadAndTotalSize() {
        let head = "POST /api/v1/clipboard HTTP/1.1\r\nAuthorization: Bearer abc\r\nContent-Length: 10\r\n\r\n"
        guard case .awaitingBody(let parsedHead, let total) = HTTPRequestParser.parse(Data((head + "12345").utf8)) else {
            return XCTFail("expected awaitingBody")
        }
        XCTAssertEqual(total, head.utf8.count + 10)
        XCTAssertEqual(parsedHead.path, "/api/v1/clipboard")
        XCTAssertEqual(parsedHead.headers["authorization"], "Bearer abc")
        XCTAssertTrue(parsedHead.body.isEmpty)
    }

    func testResumedHeadSearchFindsASeparatorSplitAcrossReads() {
        let text = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n"
        let data = Data(text.utf8)
        for cut in 1..<data.count {
            let first = data.prefix(cut)
            XCTAssertTrue(isIncomplete(first))
            let resumeFrom = max(0, first.count - 3)
            guard case .request(let request) = HTTPRequestParser.parse(data, headSearchFrom: resumeFrom) else {
                XCTFail("resuming the search at \(resumeFrom) must still find the blank line")
                continue
            }
            XCTAssertEqual(request.bytesConsumed, data.count)
        }
    }

    func testParsingASliceThatDoesNotStartAtIndexZero() {
        let text = "POST /api/auth HTTP/1.1\r\nContent-Length: 2\r\n\r\nok"
        let padded = Data("junk".utf8) + Data(text.utf8) + Data("tail".utf8)
        let slice = padded.dropFirst(4)
        XCTAssertNotEqual(slice.startIndex, 0)
        guard let request = parsed(slice) else { return }
        XCTAssertEqual(request.path, "/api/auth")
        XCTAssertEqual(request.body, Data("ok".utf8))
        XCTAssertEqual(request.bytesConsumed, text.utf8.count)
    }
}
