import CoreGraphics
import XCTest
@testable import BookCast

/// Pointer motion from the PWA: absolute moves (desktop mouse, Direct Touch) and relative moves
/// (Trackpad) both become drags while a button is held.
final class PointerMappingTests: XCTestCase {
    func testMotionWhileAButtonIsHeldIsADrag() {
        XCTAssertTrue(InputAndSystem.motionEvent(draggingButton: "left") == (.leftMouseDragged, .left))
        XCTAssertTrue(InputAndSystem.motionEvent(draggingButton: "right") == (.rightMouseDragged, .right))
        XCTAssertTrue(InputAndSystem.motionEvent(draggingButton: "middle") == (.otherMouseDragged, .center))
    }

    func testMotionWithoutAButtonIsAPlainMove() {
        XCTAssertTrue(InputAndSystem.motionEvent(draggingButton: nil) == (.mouseMoved, .left))
        XCTAssertTrue(InputAndSystem.motionEvent(draggingButton: "bogus") == (.mouseMoved, .left))
    }
}
