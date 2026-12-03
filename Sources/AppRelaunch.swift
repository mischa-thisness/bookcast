import AppKit
import Foundation

/// Restarts BookCast from the menu bar. macOS applies a new Screen Recording grant to a process
/// only when it starts, so after enabling BookCast in System Settings the owner needs a way to
/// restart it that does not depend on how it was launched.
enum BookCastRelaunch {
    struct Command: Equatable {
        let executable: String
        let arguments: [String]
        /// True when the command itself stops this process (`launchctl kickstart -k`), so
        /// BookCast must not quit first: launchd would then not start it again.
        let stopsThisProcess: Bool
    }

    /// The LaunchAgent label when launchd started this process from BookCast's own agent, else nil.
    /// launchd puts the job label in XPC_SERVICE_NAME. Apps started with `open` get an
    /// `application.<bundle id>...` value, and a shell may pass on its own job's label, so only
    /// BookCast's own labels count: kickstarting another job would restart some other program.
    static func launchdLabel(environment: [String: String], ownLabels: Set<String>) -> String? {
        guard let label = environment["XPC_SERVICE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty,
              ownLabels.contains(label) else {
            return nil
        }
        return label
    }

    /// How to start a fresh copy of this process, or nil when there is no way to tell.
    static func command(
        environment: [String: String],
        ownLabels: Set<String>,
        bundleURL: URL,
        executableURL: URL?,
        arguments: [String],
        uid: uid_t
    ) -> Command? {
        if let label = launchdLabel(environment: environment, ownLabels: ownLabels) {
            return Command(executable: "/bin/launchctl", arguments: ["kickstart", "-k", "gui/\(uid)/\(label)"], stopsThisProcess: true)
        }
        if bundleURL.pathExtension == "app" {
            // -n starts a new instance even though this one is still running. It retries the
            // port until this process has quit and released it.
            return Command(executable: "/usr/bin/open", arguments: ["-n", bundleURL.path], stopsThisProcess: false)
        }
        guard let executableURL else { return nil }
        return Command(executable: executableURL.path, arguments: arguments, stopsThisProcess: false)
    }

    /// Main thread only. Starts the new copy, then quits this one unless launchd does that.
    static func relaunch() {
        // The LaunchAgent template's label, and the bundle ID in case the owner renamed it to match.
        let ownLabels: Set<String> = ["dev.bookcast.app", BookCastConfigStore.defaultBundleID]
        guard let cmd = command(
            environment: ProcessInfo.processInfo.environment,
            ownLabels: ownLabels,
            bundleURL: Bundle.main.bundleURL,
            executableURL: Bundle.main.executableURL,
            arguments: Array(CommandLine.arguments.dropFirst()),
            uid: getuid()
        ) else {
            fputs("[BookCast] Cannot tell how this copy was started; quit BookCast and start it again\n", stderr)
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd.executable)
        p.arguments = cmd.arguments
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { proc in
            if proc.terminationStatus != 0 {
                fputs("[BookCast] Restart command \(cmd.executable) exited with status \(proc.terminationStatus); quit BookCast and start it again\n", stderr)
            }
        }
        do {
            try p.run()
        } catch {
            fputs("[BookCast] Cannot restart: \(error). Quit BookCast and start it again\n", stderr)
            return
        }
        if !cmd.stopsThisProcess {
            NSApp.terminate(nil)
        }
    }
}
