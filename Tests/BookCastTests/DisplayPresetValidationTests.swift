import XCTest
@testable import BookCast

/// The preset grammar is what keeps options, paths and shell fragments away from the
/// `displayplacer` child process, so both the accepted and the rejected side are pinned here.
final class DisplayPresetValidationTests: XCTestCase {
    private func assertValid(_ args: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(InputAndSystem.validateDisplayplacerArgs(args), "\(args) should be accepted", file: file, line: line)
    }

    private func assertRejected(_ args: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(InputAndSystem.validateDisplayplacerArgs(args), "\(args) should be rejected", file: file, line: line)
    }

    func testTypicalDisplaySpecsAreAccepted() {
        assertValid(["id:ABC-123 res:1920x1080 hz:60 color_depth:8 enabled:true scaling:on origin:(0,0) degree:0"])
        assertValid(["id:1 res:2560x1440 hz:59.94 scaling:off origin:(-2560,0) degree:90", "id:2 res:1920x1080"])
        assertValid(["id:A1+B2 res:1920x1080"])
        assertValid(["id:A1 mode:12 quiet:true"])
        assertValid(["id:A1"])
        assertValid(["id:A1   res:1920x1080"])
    }

    func testEmptyInputIsRejected() {
        assertRejected([])
        assertRejected([""])
        assertRejected(["id:A1", ""])
    }

    func testEverySpecMustStartWithAnID() {
        assertRejected(["res:1920x1080"])
        assertRejected(["res:1920x1080 id:A1"])
        assertRejected(["id:A1 res:1920x1080", "hz:60"])
    }

    func testOptionsPathsAndShellFragmentsAreRejected() {
        let hostile = [
            "--help",
            "-v",
            "id:A1 --quiet",
            "id:A1 ; rm -rf /",
            "id:A1 $(whoami)",
            "id:A1 `id`",
            "id:A1 | cat",
            "id:A1 path:/bin/sh",
            "id:A1 /bin/sh",
            "id:../../bin/sh",
            "id:A1 res:1920x1080;reboot",
            "id:A1\n",
            "id:A1\nres:1920x1080",
            "id:A1\tres:1920x1080",
            "id:A1 degree:45",
            "id:A1 enabled:maybe",
            "id:A1 res:1920",
            "id:A1 origin:(0;0)",
        ]
        for arg in hostile {
            assertRejected([arg])
        }
    }

    func testRepeatedTokensAreRejected() {
        assertRejected(["id:A1 res:1920x1080 res:1280x720"])
        assertRejected(["id:A1 id:B2"])
    }

    func testCountAndLengthLimits() {
        let atLimit = (0..<InputAndSystem.maxDisplayPresetArgs).map { "id:D\($0)" }
        assertValid(atLimit)
        assertRejected(atLimit + ["id:extra"])

        let tooLong = "id:" + String(repeating: "A", count: InputAndSystem.maxDisplayPresetArgLength)
        assertRejected([tooLong])
    }

    func testPresetNames() {
        for name in ["phone", "desk", "My Desk 2", "a", "ok-name_1.2", String(repeating: "a", count: 48)] {
            XCTAssertTrue(InputAndSystem.isValidDisplayPresetName(name), "'\(name)' should be accepted")
        }
        let invalid = [
            "", " leading-space", "-dash-first", ".dot-first", "../etc", "name/with/slash",
            "semi;colon", "new\nline", "trailing-newline\n", "quote\"", String(repeating: "a", count: 49),
        ]
        for name in invalid {
            XCTAssertFalse(InputAndSystem.isValidDisplayPresetName(name), "'\(name)' should be rejected")
        }
    }

    /// The layout `displayplacer list` reports is remembered so an unsaved 'desk' can restore it,
    /// and the 'phone' fallback targets the main display (the one at origin (0,0)).
    func testCurrentLayoutCommandParsesIntoSpecs() {
        let command = #"displayplacer "id:CCC res:2560x1440 hz:60 scaling:on origin:(-2560,0) degree:0" "id:DDD res:1440x900 scaling:on origin:(0,0) degree:0""#
        let specs = InputAndSystem.parseDisplayplacerCommand(command)
        XCTAssertEqual(specs, [
            "id:CCC res:2560x1440 hz:60 scaling:on origin:(-2560,0) degree:0",
            "id:DDD res:1440x900 scaling:on origin:(0,0) degree:0",
        ])
        XCTAssertNil(InputAndSystem.validateDisplayplacerArgs(specs))
        XCTAssertEqual(InputAndSystem.mainDisplayID(inSpecs: specs), "DDD")
        XCTAssertEqual(InputAndSystem.parseDisplayplacerCommand(""), [])
        XCTAssertEqual(InputAndSystem.parseDisplayplacerCommand(#"echo "id:A1""#), [])
        XCTAssertNil(InputAndSystem.mainDisplayID(inSpecs: ["id:A1 origin:(10,0)"]))
    }
}
