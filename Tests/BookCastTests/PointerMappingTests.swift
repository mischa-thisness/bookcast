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

/// Buttons and keys a viewer leaves pressed are released when it disconnects; these pin the
/// names and codes that bookkeeping relies on.
final class HeldInputReleaseTests: XCTestCase {
    func testButtonNamesAreNormalisedLikeMouseButtonDoes() {
        XCTAssertEqual(InputAndSystem.normalizedMouseButton("right"), "right")
        XCTAssertEqual(InputAndSystem.normalizedMouseButton("middle"), "middle")
        XCTAssertEqual(InputAndSystem.normalizedMouseButton("left"), "left")
        XCTAssertEqual(InputAndSystem.normalizedMouseButton("other"), "left")
    }

    func testEveryModifierKeyIsRecognisedForTheFlagsReset() {
        for code in ["ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight", "MetaLeft", "MetaRight"] {
            let vk = InputAndSystem.resolveKeyCode(key: "", code: code)
            XCTAssertNotNil(vk, code)
            XCTAssertTrue(InputAndSystem.modifierKeyCodes.contains(vk ?? 0), code)
        }
        XCTAssertFalse(InputAndSystem.modifierKeyCodes.contains(0)) // KeyA
    }
}
