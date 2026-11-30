import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

func resolveResourcesDir() -> URL {
    let fm = FileManager.default
    if let env = ProcessInfo.processInfo.environment["BOOKCAST_RESOURCES"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
        let u = URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        if fm.fileExists(atPath: u.appendingPathComponent("index.html").path) {
            return u
        }
    }
    if let res = Bundle.main.resourceURL, fm.fileExists(atPath: res.appendingPathComponent("index.html").path) {
        return res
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
      BookCast --version                 Print version and exit
      BookCast --help                    Show this help message

    Environment Variables:
      BOOKCAST_PORT                      Listener port (default: 18790)
      BOOKCAST_TOKEN                     PWA/WebSocket auth token (fallback: ~/.config/bookcast/token)
      BOOKCAST_HOST_NAME                 Display hostname override (default: config host_name or macOS localizedName)
      BOOKCAST_CONFIG                    Path to config.json (default: ~/.config/bookcast/config.json)
      BOOKCAST_RESOURCES                 Path to PWA Resources directory
      BOOKCAST_AGENT_TOKEN               Optional remote Bearer token for proxied/remote MCP calls
    """)
    exit(0)
}
if let idx = cliArgs.firstIndex(of: "--mcp-config") {
    let client = (idx + 1 < cliArgs.count) ? cliArgs[idx + 1] : "http"
    let p = BookCastConfigStore.shared.resolvedPort()
    print(BookCastAgentServer.formatMcpClientConfig(client: client, port: p))
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let port = BookCastConfigStore.shared.resolvedPort()
let resolvedToken = BookCastConfigStore.shared.loadOrCreateAuthToken()
let resDir = resolveResourcesDir()
let capture = CaptureEngine()
let input = InputAndSystem()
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
let hostName = BookCastConfigStore.shared.resolvedHostName()
fputs("[BookCast] Starting v\(BookCastConfigStore.version) (\(hostName)) on 127.0.0.1:\(port) | mcp=http://127.0.0.1:\(port)/mcp | token=\(resolvedToken.source) | resources=\(resDir.path) | ScreenRecording=\(srOk) Accessibility=\(axOk)\n", stderr)

do {
    try server.start()
} catch {
    fputs("[BookCast] Failed to start listener: \(error)\n", stderr)
    exit(1)
}

app.run()
