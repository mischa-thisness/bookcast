import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Menu-bar item for the owner at the Mac: shows that BookCast is running and how many viewers
/// are connected, lists them, and can disconnect everyone, refuse new viewers, lock the screen,
/// or quit.
/// Every action here is written to the session audit log (see `BookCastAudit`).
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let server: BookCastServer
    private let port: UInt16
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    /// Main thread only.
    init(server: BookCastServer, port: UInt16) {
        self.server = server
        self.port = port
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        refresh()
    }

    /// Updates the icon and count. Main thread only.
    func refresh() {
        let snapshot = server.connectedClientsSnapshot()
        guard let button = statusItem.button else { return }
        let symbol = snapshot.paused ? "pause.rectangle" : (snapshot.viewers.isEmpty ? "display" : "dot.radiowaves.left.and.right")
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "BookCast")
        button.imagePosition = .imageLeading
        button.title = snapshot.viewers.isEmpty ? "" : " \(snapshot.viewers.count)"
        if snapshot.paused {
            button.toolTip = "BookCast: remote viewers refused"
        } else if snapshot.viewers.isEmpty {
            button.toolTip = "BookCast: no viewers connected"
        } else {
            button.toolTip = "BookCast: \(snapshot.viewers.count) viewer(s) connected"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let snapshot = server.connectedClientsSnapshot()
        let timeFormatter = DateFormatter()
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short

        addInfo("BookCast \(BookCastConfigStore.version) on 127.0.0.1:\(port)")
        menu.addItem(.separator())
        if snapshot.viewers.isEmpty {
            addInfo(snapshot.paused ? "Remote viewers are refused" : "No viewers connected")
        } else {
            for viewer in snapshot.viewers {
                let source = viewer.remoteHost.isEmpty ? "unknown address" : viewer.remoteHost
                let mode = viewer.viewOnly ? ", view-only" : ""
                addInfo("Viewer from \(source) since \(timeFormatter.string(from: viewer.connectedAt))\(mode)")
            }
        }
        if snapshot.agentStreams > 0 {
            addInfo("Agent event streams: \(snapshot.agentStreams)")
        }
        menu.addItem(.separator())

        let disconnect = NSMenuItem(title: "Disconnect All Clients", action: #selector(disconnectAll), keyEquivalent: "")
        disconnect.target = self
        disconnect.isEnabled = !snapshot.viewers.isEmpty || snapshot.agentStreams > 0
        menu.addItem(disconnect)

        let pause = NSMenuItem(title: "Refuse New Viewers", action: #selector(togglePause), keyEquivalent: "")
        pause.target = self
        pause.state = snapshot.paused ? .on : .off
        menu.addItem(pause)

        // Same effect as Control-Command-Q. The lock also lowers a Privacy Curtain that no viewer
        // is using, so the person at the Mac unlocks with the password and gets the desktop back.
        let lockTitle = server.privacyCurtainRequested ? "Lock Screen (Lowers Privacy Curtain)" : "Lock Screen"
        let lock = NSMenuItem(title: lockTitle, action: #selector(lockScreen), keyEquivalent: "")
        lock.target = self
        menu.addItem(lock)

        menu.addItem(.separator())
        // macOS applies a new Screen Recording grant only when BookCast starts again.
        var missing: [String] = []
        if !CGPreflightScreenCaptureAccess() { missing.append("Screen Recording") }
        if !AXIsProcessTrusted() { missing.append("Accessibility") }
        if !missing.isEmpty {
            addInfo("Needs \(missing.joined(separator: " & ")): enable BookCast in System Settings, then Restart")
        }
        let restartItem = NSMenuItem(title: "Restart BookCast", action: #selector(restartBookCast), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        let quit = NSMenuItem(title: "Quit BookCast", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func addInfo(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    @objc private func disconnectAll() {
        server.disconnectAllClients()
    }

    @objc private func togglePause() {
        let paused = server.connectedClientsSnapshot().paused
        server.setRemoteViewersPaused(!paused)
    }

    @objc private func lockScreen() {
        server.lockScreenForOwner()
    }

    @objc private func restartBookCast() {
        BookCastAudit.session.notice("owner restarted BookCast from the menu bar")
        BookCastRelaunch.relaunch()
    }

    @objc private func quit() {
        BookCastAudit.session.notice("owner quit BookCast from the menu bar")
        NSApp.terminate(nil)
    }
}
