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

/// Absolute pointer positions (Direct Touch, desktop mouse, agent moves) must stay on the
/// captured display, including at its right and bottom edges.
final class AbsolutePointTests: XCTestCase {
    private let display = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

    func testEdgesLandOnTheLastPointInsideTheDisplay() {
        XCTAssertEqual(InputAndSystem.absolutePoint(nx: 1, ny: 1, bounds: display), CGPoint(x: 1440 + 1919, y: 1079))
        XCTAssertEqual(InputAndSystem.absolutePoint(nx: 0, ny: 0, bounds: display), CGPoint(x: 1440, y: 0))
    }

    func testInteriorPointsScaleAndOutOfRangeValuesClamp() {
        XCTAssertEqual(InputAndSystem.absolutePoint(nx: 0.5, ny: 0.5, bounds: display), CGPoint(x: 1440 + 960, y: 540))
        XCTAssertEqual(InputAndSystem.absolutePoint(nx: 7, ny: -3, bounds: display), CGPoint(x: 1440 + 1919, y: 0))
        XCTAssertEqual(InputAndSystem.absolutePoint(nx: .nan, ny: .infinity, bounds: display), CGPoint(x: 1440, y: 0))
    }
}
