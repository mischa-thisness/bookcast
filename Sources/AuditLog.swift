import Foundation
import os

/// Append-only record of remote sessions in the macOS unified log (subsystem `dev.bookcast.app`):
/// who connected from where, which state-changing commands they sent, and what the owner did
/// from the menu bar. Review it with
/// `log show --predicate 'subsystem == "dev.bookcast.app"' --info --last 1d`.
///
/// Values the user typed, pasted or copied are never written: commands are logged by type,
/// and pointer/keyboard events only as a per-session count.
enum BookCastAudit {
    /// PWA sessions and owner actions. Agent tool calls use the `agent-audit` category.
    static let session = Logger(subsystem: BookCastConfigStore.defaultBundleID, category: "session-audit")

    /// WebSocket commands that change state on the Mac; each one gets an audit line.
    static let auditedCommands: Set<String> = [
        "clipboard_get", "clipboard_set", "config", "virtual_display", "display_preset", "privacy_curtain", "keep_awake",
    ]

    /// Pointer and keyboard commands; counted per session instead of logged one by one.
    static let inputCommands: Set<String> = [
        "mouse_move", "mouse_down", "mouse_up", "mouse_click", "scroll", "key", "combo", "text",
    ]

    /// Reduces a value to a short token that is safe to log: lowercase letters, digits and
    /// `_-:.` only, at most 48 characters.
    static func token(_ value: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_-:.")
        let cleaned = String(value.lowercased().filter { allowed.contains($0) }.prefix(48))
        return cleaned.isEmpty ? "-" : cleaned
    }

    /// Short, non-secret handle for a session, enough to match its connect and disconnect lines.
    static func sessionTag(_ id: String) -> String {
        token(String(id.prefix(8)))
    }

    static func viewerCommandLine(sessionID: String, type: String, refused: Bool) -> String {
        "viewer command session=\(sessionTag(sessionID)) type=\(token(type)) refused=\(refused)"
    }
}
