import XCTest
@testable import BookCast

/// `InputAndSystem.runOnMain` replaces DispatchQueue.main.sync for clipboard access from the
/// server queue: it must give up after its deadline and must never run the work late.
final class MainThreadDeadlineTests: XCTestCase {
    func testRunsInlineOnTheMainThread() {
        var ran = false
        XCTAssertTrue(InputAndSystem.runOnMain(timeout: 0.1) { ran = true })
        XCTAssertTrue(ran)
    }

    func testRunsOnTheMainThreadFromAnotherQueue() {
        let finished = expectation(description: "runOnMain returned")
        var onMain = false
        var result = false
        DispatchQueue.global().async {
            result = InputAndSystem.runOnMain(timeout: 2) { onMain = Thread.isMainThread }
            finished.fulfill()
        }
        // wait(for:) spins the main run loop, so the main queue is free to run the work
        wait(for: [finished], timeout: 5)
        XCTAssertTrue(result)
        XCTAssertTrue(onMain)
    }

    func testGivesUpAndCancelsWhileTheMainThreadIsBusy() {
        var ran = false
        var result = true
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            result = InputAndSystem.runOnMain(timeout: 0.2) { ran = true }
            finished.signal()
        }
        // Blocking here keeps the main thread busy past the deadline
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(result)
        // The queued block reaches the main thread now; it must skip the cancelled work
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(ran, "work reported as not done must never run later")
    }
}
