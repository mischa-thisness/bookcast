import XCTest
@testable import BookCast

/// Streamable HTTP transport details of `/mcp`: request-body classification and route keys.
/// Mirrors the HTTP assertions in `python3 mcp/bookcast_mcp.py --self-test`.
final class McpTransportTests: XCTestCase {
    func testSingleRequestObjectIsAccepted() {
        let parsed = BookCastAgentServer.parseRpcRequestBody(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
        XCTAssertEqual(parsed.request?["method"] as? String, "ping")
        XCTAssertEqual(parsed.errorCode, 0)
    }

    func testBatchArrayIsInvalidRequestNotParseError() {
        let parsed = BookCastAgentServer.parseRpcRequestBody(Data(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#.utf8))
        XCTAssertNil(parsed.request)
        XCTAssertEqual(parsed.errorCode, -32600)
        XCTAssertEqual(parsed.message, BookCastAgentServer.rpcBatchUnsupportedMessage)
    }

    func testNonObjectJSONIsInvalidRequest() {
        XCTAssertEqual(BookCastAgentServer.parseRpcRequestBody(Data("42".utf8)).errorCode, -32600)
        XCTAssertEqual(BookCastAgentServer.parseRpcRequestBody(Data(#""ping""#.utf8)).errorCode, -32600)
    }

    func testMalformedOrEmptyBodyIsParseError() {
        XCTAssertEqual(BookCastAgentServer.parseRpcRequestBody(Data()).errorCode, -32700)
        XCTAssertEqual(BookCastAgentServer.parseRpcRequestBody(Data("{not json".utf8)).errorCode, -32700)
    }

    func testAllowHeaderListsPostAndDelete() {
        XCTAssertEqual(BookCastAgentServer.mcpAllowedMethods, "POST, DELETE")
    }

    func testTrailingSlashIsDroppedOnAgentRoutesOnly() {
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/mcp"), "mcp")
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/mcp/"), "mcp")
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/api/v1/status/"), "api/v1/status")
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/api/v1/events/"), "api/v1/events")
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/.well-known/agent.json/"), ".well-known/agent.json")
        // PWA paths keep their exact key
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/"), "")
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/app.js"), "app.js")
        XCTAssertEqual(BookCastServer.routeKey(forPath: "/static/"), "static/")
    }
}
