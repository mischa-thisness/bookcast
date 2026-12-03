import XCTest
@testable import BookCast

/// Helper programs run on the queue that serves agent requests, so a helper that hangs or
/// prints a lot must never block it: output is drained while the child runs and a deadline
/// stops the child.
final class HelperProcessTests: XCTestCase {
    func testCapturesOutputAndExitStatus() throws {
        let ok = try HelperProcess.run("/bin/sh", arguments: ["-c", "echo hello"], timeout: 5)
        XCTAssertFalse(ok.timedOut)
        XCTAssertEqual(ok.status, 0)
        XCTAssertEqual(String(decoding: ok.output, as: UTF8.self), "hello\n")

        let failed = try HelperProcess.run("/bin/sh", arguments: ["-c", "echo oops >&2; exit 3"], timeout: 5)
        XCTAssertEqual(failed.status, 3)
        XCTAssertEqual(String(decoding: failed.output, as: UTF8.self), "oops\n")

        let quiet = try HelperProcess.run("/bin/sh", arguments: ["-c", "echo oops >&2"], timeout: 5, includeStandardError: false)
        XCTAssertTrue(quiet.output.isEmpty)
    }

    func testOutputLargerThanThePipeBufferDoesNotBlock() throws {
        // 256 KiB is well past the 64 KiB pipe buffer that used to deadlock waitUntilExit()
        let start = Date()
        let result = try HelperProcess.run("/bin/sh", arguments: ["-c", "head -c 262144 /dev/zero"], timeout: 10)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output.count, 262_144)
        XCTAssertLessThan(Date().timeIntervalSince(start), 9)
    }

    func testOutputIsCapped() throws {
        let result = try HelperProcess.run("/bin/sh", arguments: ["-c", "head -c 3000000 /dev/zero"], timeout: 10)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output.count, HelperProcess.maxOutputBytes)
    }

    func testHelperThatHangsIsStoppedAtTheDeadline() throws {
        let start = Date()
        let result = try HelperProcess.run("/bin/sleep", arguments: ["30"], timeout: 0.5)
        XCTAssertTrue(result.timedOut)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testMissingExecutableThrows() {
        XCTAssertThrowsError(try HelperProcess.run("/nonexistent/helper", arguments: [], timeout: 1))
    }
}
