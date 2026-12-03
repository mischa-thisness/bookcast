import XCTest
@testable import BookCast

/// Restart BookCast must start a fresh copy the same way the current one was started, and must
/// never kickstart a launchd job that is not BookCast's own.
final class AppRelaunchTests: XCTestCase {
    private let ownLabels: Set<String> = ["dev.bookcast.app"]
    private let bundle = URL(fileURLWithPath: "/Applications/BookCast.app")
    private let binary = URL(fileURLWithPath: "/Applications/BookCast.app/Contents/MacOS/BookCast")

    func testLaunchAgentIsKickstarted() {
        let cmd = BookCastRelaunch.command(
            environment: ["XPC_SERVICE_NAME": "dev.bookcast.app"],
            ownLabels: ownLabels, bundleURL: bundle, executableURL: binary, arguments: [], uid: 501
        )
        XCTAssertEqual(cmd, BookCastRelaunch.Command(
            executable: "/bin/launchctl",
            arguments: ["kickstart", "-k", "gui/501/dev.bookcast.app"],
            stopsThisProcess: true
        ))
    }

    func testForeignOrMissingJobLabelOpensANewInstance() {
        for env in [
            ["XPC_SERVICE_NAME": "application.dev.bookcast.app.1234.5678"],
            ["XPC_SERVICE_NAME": "com.example.terminal"],
            ["XPC_SERVICE_NAME": "0"],
            [:],
        ] {
            let cmd = BookCastRelaunch.command(
                environment: env, ownLabels: ownLabels, bundleURL: bundle, executableURL: binary, arguments: [], uid: 501
            )
            XCTAssertEqual(cmd, BookCastRelaunch.Command(
                executable: "/usr/bin/open",
                arguments: ["-n", "/Applications/BookCast.app"],
                stopsThisProcess: false
            ), "environment: \(env)")
        }
    }

    func testDevelopmentBinaryIsStartedAgainWithItsArguments() {
        let dev = URL(fileURLWithPath: "/tmp/bookcast/.build/BookCast")
        let cmd = BookCastRelaunch.command(
            environment: [:], ownLabels: ownLabels,
            bundleURL: URL(fileURLWithPath: "/tmp/bookcast/.build"), executableURL: dev,
            arguments: ["--example"], uid: 501
        )
        XCTAssertEqual(cmd, BookCastRelaunch.Command(executable: dev.path, arguments: ["--example"], stopsThisProcess: false))
        XCTAssertNil(BookCastRelaunch.command(
            environment: [:], ownLabels: ownLabels,
            bundleURL: URL(fileURLWithPath: "/tmp/bookcast/.build"), executableURL: nil,
            arguments: [], uid: 501
        ))
    }
}
