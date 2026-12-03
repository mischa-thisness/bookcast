# BookCast — Workspace Context

Read `README.md`, `mcp/README.md`, and `SECURITY.md` for architecture, protocol, and setup details.

## Quick Orientation
- **Public Repo (MIT):** `https://github.com/mischa-thisness/bookcast`
- **Components:**
  - **Native macOS Server (`Sources/`):** Zero-dependency Apple Silicon Swift server built on `ScreenCaptureKit`, `VideoToolbox`, `CoreGraphics` (`CGVirtualDisplay` + `CGEvent`), `AppKit` (`NSWindow` Privacy Curtain + `NSPasteboard`), `CryptoKit`, and `Network.framework`.
    - `Sources/BookCastConfig.swift` — Thread-safe config (`~/.config/bookcast/config.json`), dynamic host name, bundle ID, token resolution (`BOOKCAST_TOKEN` -> `~/.config/bookcast/token` -> `~/.config/antigravity-mesh/token` fallback -> auto-gen), secret redaction, guardrails.
    - `Sources/CaptureEngine.swift` — `SCStream` capture + `VTCompressionSession` low-latency H.264/HEVC Annex-B hardware encoder + 48 kHz PCM16 system audio + VideoToolbox HW probe.
    - `Sources/VirtualDisplayManager.swift` — Dynamic `CGVirtualDisplay` 120Hz HiDPI virtual screens (`phone` 20:9 `1496x672 @2x` and `16:9` `1920x1080 @2x`).
    - `Sources/InputAndSystem.swift` — `CGEvent` input injection, `NSPasteboard` clipboard, `NSWindow` (`sharingType = .none`) Privacy Curtain, `caffeinate` wake/keep-awake, and config-driven `displayplacer` presets.
    - `Sources/BookCastAgentServer.swift` — Embedded Streamable HTTP MCP (`/mcp`), REST API v1 (`/api/v1/*`), OpenAPI 3.1 (`/openapi.json`), Agent Manifest (`/.well-known/agent.json`), and SSE status payload builder.
    - `Sources/WebSocketServer.swift` — Pure `Network.framework` HTTP/1.1 + RFC 6455 WebSocket + SSE listener bound to `127.0.0.1:18790`.
    - `Sources/main.swift` — App entry point, resource resolution, and CLI flags (`--version`, `--mcp-config`, `--help`).
  - **Mobile WebCodecs PWA (`Resources/`):** Installable zero-build HTML/JS PWA (`index.html`, `app.css`, `app.js`, `stream-core.js` (pure packet/pointer helpers, unit-tested with `node --test Tests/js/stream-core.test.js`), `manifest.webmanifest`, `icon.svg`) using Chrome `WebCodecs` `VideoDecoder` + Web Audio PCM16 + trackpad/touch gestures + pinch-zoom + macOS modifier bar.
  - **Build & Packaging (`scripts/build.sh`, `macos/`):** Single-command `swiftc` arm64 app bundler (`/Applications/BookCast.app`), dependency-free `Package.swift` (one executable target over `Sources/`, test target `Tests/BookCastTests/`, run with `swift test`), `macos/Info.plist`, and LaunchAgent template `macos/launchagents/dev.bookcast.app.plist`.
  - **AI / MCP (`mcp/`, `skills/`, `llms.txt`):** Universal zero-dependency Python 3.9+ stdlib stdio + `--http` MCP server (`mcp/bookcast_mcp.py`), portable skill (`skills/bookcast/SKILL.md`), and embedded Streamable HTTP MCP (`http://127.0.0.1:18790/mcp`).
- **Configuration & Hygiene:** All host names, displayplacer persistent screen UUIDs, and auth tokens live strictly outside the repo in `~/.config/bookcast/config.json` and `~/.config/bookcast/token` (`chmod 0600`). Never commit personal hostnames, IPs, monitor UUIDs, or tokens.
- **Safety Invariants:** Loopback-only (`127.0.0.1`) by default, browser `Origin:` / `Sec-Fetch-Site` and non-allow-listed `Host` (`agent_allowed_hosts`, default `*.ts.net`) rejected with `403` on agent routes, `Cache-Control: no-store`, constant-time Bearer token auth on every agent request (loopback included), `agent_mcp_enabled` kill switch (`503`), secret redaction in config outputs, and `agent_allow_input` (default `false`) gating `bookcast_input`. `agent_allow_input`, `agent_allow_clipboard_read` (default `false`, gates clipboard reads), `agent_mcp_enabled`, `agent_remote_token`, `displayplacer_path`, and `displayplacer_allow_user_writable` are read-only through MCP/REST; helpers in user-writable locations are not run (Homebrew `displayplacer` needs the owner opt-in, Tailscale only from the signed app bundle); `confirm: true` is a caller acknowledgement, not a control.
