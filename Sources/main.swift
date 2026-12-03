import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Where the PWA is served from. When BookCast runs from an app bundle, only the bundle's own
/// (signed) Resources are used: the page and the JavaScript that handles the token cannot be
/// swapped by pointing BOOKCAST_RESOURCES or a working copy at other files. BOOKCAST_RESOURCES
/// and the working-copy fallbacks apply only to a development binary such as .build/BookCast.
func resolveResourcesDir() -> URL {
    let fm = FileManager.default
    let env = ProcessInfo.processInfo.environment["BOOKCAST_RESOURCES"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if Bundle.main.bundleURL.pathExtension == "app", let res = Bundle.main.resourceURL {
        if !env.isEmpty {
            fputs("[BookCast] Ignoring BOOKCAST_RESOURCES: an app bundle serves only its own Resources\n", stderr)
        }
        return res
    }
    if !env.isEmpty {
        let u = URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        if fm.fileExists(atPath: u.appendingPathComponent("index.html").path) {
            return u
        }
    }
    let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    let candidates: [URL] = [
        execDir.appendingPathComponent("../Resources").standardizedFileURL,
        execDir.appendingPathComponent("Resources"),
        URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources"),
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Projects/bookcast/Resources"),
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Projects/BookCast/Resources"),
    ]
    for c in candidates {
        if fm.fileExists(atPath: c.appendingPathComponent("index.html").path) {
            return c
        }
    }
    return fm.homeDirectoryForCurrentUser.appendingPathComponent("Projects/bookcast/Resources")
}

// Handle lightweight CLI flags before launching the accessory NSApplication loop
let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.contains("--version") || cliArgs.contains("-v") {
    print("BookCast \(BookCastConfigStore.version)")
    exit(0)
}
if cliArgs.contains("--help") || cliArgs.contains("-h") {
    print("""
    BookCast \(BookCastConfigStore.version) — Native Apple Silicon ScreenCaptureKit + VideoToolbox Remote Desktop & Embedded MCP Server

    Usage:
      BookCast                           Start HTTP/WebSocket + Embedded MCP server on 127.0.0.1:\(BookCastConfigStore.shared.resolvedPort())
      BookCast --mcp-config [client]     Print MCP client config JSON (http|stdio|claude|cursor|antigravity|codex|vscode)
                                         Add --show-token to embed the real agent Bearer token instead of a placeholder
      BookCast --rotate-token [server|agent]
                                         Replace ~/.config/bookcast/token (server, the PWA login; restart
                                         BookCast and pair devices again) or ~/.config/bookcast/agent-token
                                         (agent API; used at once). Add --show-token to print the new token
      BookCast --version                 Print version and exit
      BookCast --help                    Show this help message

    Environment Variables:
      BOOKCAST_PORT                      Listener port (default: 18790)
      BOOKCAST_TOKEN                     PWA/WebSocket auth token, at least 32 characters (fallback: ~/.config/bookcast/token)
      BOOKCAST_HOST_NAME                 Display hostname override (default: config host_name or macOS localizedName)
      BOOKCAST_CONFIG                    Path to config.json (default: ~/.config/bookcast/config.json)
      BOOKCAST_RESOURCES                 PWA Resources directory (development binaries only; ignored inside an .app)
      BOOKCAST_AGENT_TOKEN               Bearer token for MCP and /api/v1/* (fallback: agent_remote_token, then ~/.config/bookcast/agent-token)
    """)
    exit(0)
}
if let idx = cliArgs.firstIndex(of: "--mcp-config") {
    var client = "http"
    if idx + 1 < cliArgs.count, !cliArgs[idx + 1].hasPrefix("-") {
        client = cliArgs[idx + 1]
    }
    let p = BookCastConfigStore.shared.resolvedPort()
    // The agent API requires a Bearer token on every request. The credential is only written to
    // stdout when explicitly requested, so it does not end up in logs or shared terminals by accident.
    // It is the agent token, never the PWA token.
    var bearer: String? = nil
    if cliArgs.contains("--show-token") {
        bearer = BookCastConfigStore.shared.ensureAgentToken()?.value
        if bearer == nil {
            fputs("[BookCast] No agent token is available; printing a placeholder.\n", stderr)
        }
    } else {
        fputs("[BookCast] Replace the placeholder with your agent token (or re-run with --show-token). Token file: ~/.config/bookcast/agent-token\n", stderr)
    }
    print(BookCastAgentServer.formatMcpClientConfig(client: client, port: p, token: bearer))
    exit(0)
}
if let idx = cliArgs.firstIndex(of: "--rotate-token") {
    var kindName = "server"
    if idx + 1 < cliArgs.count, !cliArgs[idx + 1].hasPrefix("-") {
        kindName = cliArgs[idx + 1].lowercased()
    }
    guard let kind = BookCastConfigStore.TokenKind(rawValue: kindName) else {
        fputs("[BookCast] --rotate-token takes 'server' (the PWA login) or 'agent' (the agent API token)\n", stderr)
        exit(2)
    }
    do {
        let rotated = try BookCastConfigStore.shared.rotateToken(kind)
        fputs("[BookCast] Wrote a new 256-bit \(kind.rawValue) token to \(rotated.source) (mode 0600). The old one no longer works", stderr)
        if kind == .server {
            fputs(" once BookCast restarts (launchctl kickstart -k gui/$(id -u)/\(BookCastConfigStore.defaultBundleID)). Then open the PWA on each device and enter the new token.\n", stderr)
        } else {
            fputs(". Update MCP clients that embed it (BookCast --mcp-config <client> --show-token); the stdio proxy reads the file itself.\n", stderr)
        }
        if cliArgs.contains("--show-token") {
            print(rotated.value)
        }
        exit(0)
    } catch {
        fputs("[BookCast] Cannot rotate the \(kind.rawValue) token: \(error)\n", stderr)
        exit(1)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let port = BookCastConfigStore.shared.resolvedPort()
// Refuse to run with a PWA token that is too short or readable by other users
let resolvedToken: BookCastConfigStore.ResolvedToken = {
    do {
        return try BookCastConfigStore.shared.loadOrCreateAuthToken()
    } catch {
        fputs("[BookCast] FATAL: \(error)\n", stderr)
        exit(EXIT_FAILURE)
    }
}()
let agentToken = BookCastConfigStore.shared.ensureAgentToken()
let resDir = resolveResourcesDir()
let capture = CaptureEngine()
let input = InputAndSystem()
// Curtain windows created after capture started are excluded from the stream explicitly,
// not only through their sharingType (which some macOS releases ignore).
input.onCurtainWindowsCreated = {
    capture.refreshContentFilter()
}
let server = BookCastServer(
    port: port,
    token: resolvedToken.value,
    tokenSource: resolvedToken.source,
    resourceDir: resDir,
    capture: capture,
    input: input
)

let srOk = CGPreflightScreenCaptureAccess()
let axOk = AXIsProcessTrusted()
// Ask for missing permissions now, while the owner is likely at the Mac, rather than on the first
// remote connection. The requests also list BookCast in System Settings so it can be switched on.
// macOS shows each prompt only once; a Screen Recording grant applies after a restart
// (menu bar: Restart BookCast).
if !srOk {
    _ = CGRequestScreenCaptureAccess()
}
if !axOk {
    let promptOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(promptOptions)
}
let hostName = BookCastConfigStore.shared.resolvedHostName()
fputs("[BookCast] Starting v\(BookCastConfigStore.version) (\(hostName)) on 127.0.0.1:\(port) | mcp=http://127.0.0.1:\(port)/mcp | token=\(resolvedToken.source) | agent_token=\(agentToken?.source ?? "none") | resources=\(BookCastConfigStore.displayPath(resDir)) | ScreenRecording=\(srOk) Accessibility=\(axOk)\n", stderr)

// Menu-bar indicator with the session list and owner controls (disconnect, refuse, quit)
let statusMenu = StatusMenuController(server: server, port: port)
server.onClientsChanged = {
    DispatchQueue.main.async { statusMenu.refresh() }
}

do {
    try server.start()
} catch {
    fputs("[BookCast] Failed to start listener: \(error)\n", stderr)
    exit(1)
}

app.run()
