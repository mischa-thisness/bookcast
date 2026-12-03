# Contributing to BookCast

Thank you for contributing to **BookCast**!

## Development Setup

1. **Prerequisites (macOS Apple Silicon):**
   - macOS 14+ with Xcode Command Line Tools (`swiftc`)
   - Python 3.9+ (for `mcp/bookcast_mcp.py` & self-tests; zero pip dependencies)
   - Node.js 20+ (optional, for `node --check` and the zero-dependency `node --test` PWA unit tests)
   - Optional: `brew install displayplacer` and Tailscale (`tailscale serve`)
2. **Build locally:**
   ```bash
   BOOKCAST_SKIP_INSTALL=1 ./scripts/build.sh
   ```
   The repository is also a dependency-free Swift package (`Package.swift`): `swift build` compiles the same `Sources/*.swift`, `swift test` runs the unit tests in `Tests/BookCastTests/` (XCTest needs a full Xcode install, not only the Command Line Tools), and Xcode or SourceKit-LSP can open the folder directly for indexing. `BOOKCAST_USE_SWIFTPM=1 ./scripts/build.sh` builds the release binary through SwiftPM instead of the direct `swiftc` call. Both builds compile every file in `Sources/`, so a new source file needs no build-script change.
3. **Run verification checks before opening a PR:**
   ```bash
   node --check Resources/app.js
   node --check Resources/stream-core.js
   node --test Tests/js/stream-core.test.js
   python3 -m json.tool Resources/manifest.webmanifest > /dev/null
   python3 -m py_compile mcp/bookcast_mcp.py
   python3 mcp/bookcast_mcp.py --self-test
   swift test    # macOS with Xcode
   ```

## Engineering Guidelines

- **Zero External Runtime Dependencies:** Keep the Swift server pure macOS frameworks (`ScreenCaptureKit`, `VideoToolbox`, `CoreGraphics`, `Network`, `AppKit`, `CryptoKit`) and `mcp/bookcast_mcp.py` pure Python 3.9+ stdlib.
- **Zero Personal Data / Secrets:** Never commit personal hostnames, private LAN/Tailscale IPs, display UUIDs, bundle IDs tied to private domains, or auth tokens. Runtime configuration belongs strictly in `~/.config/bookcast/config.json` (schema in `config/config.example.json`). CI fails on user home paths, UUIDs, token and key formats, credential-looking assignments, e-mail addresses and tailnet host names; use placeholders such as `user@example.com`, `mac.example-tailnet.ts.net` and test tokens containing `0123456789abcdef`.
- **Pinned CI Actions:** Workflow actions are pinned to full commit SHAs with the release tag in a comment, the workflow token is read-only (`permissions: contents: read`), and Dependabot (`.github/dependabot.yml`) proposes pin updates weekly. Keep new actions pinned the same way.
- **Keep Embedded Swift MCP & Python MCP in 1:1 Parity:** Any new tool, resource, prompt, or safety guardrail added to `Sources/BookCastAgentServer.swift` should be mirrored in `mcp/bookcast_mcp.py`, `mcp/README.md`, `skills/bookcast/SKILL.md`, and `llms.txt`.
- **Preserve Safety Guardrails:** Never relax the Bearer-token requirement on agent routes (loopback included), browser `Origin:` rejection (`403`), `Cache-Control: no-store`, secret redaction, or the opt-in `agent_allow_input` input gate. Never make `agent_allow_input`, `agent_allow_clipboard_read`, `agent_mcp_enabled`, `agent_remote_token`, or `displayplacer_path` writable through MCP/REST, and never treat the caller-supplied `confirm` flag as an approval.

## Manual Device Checks

Some behaviour can only be checked on a real Mac. Before a release, and after changing capture or the Privacy Curtain, check on each supported macOS version (14, 15.4 or later, 26):

- **Privacy Curtain stays out of the stream:** connect the PWA, start capture, then enable the curtain. The Mac's screens must go black while the phone keeps showing the desktop. Repeat with the curtain enabled before the first viewer connects, and after attaching a display. The log should show `Capture content filter refreshed` when the curtain goes up.
- **Local escape:** enable the curtain through the agent API with no viewer connected, then press Control-Command-Q. After unlocking, the curtain must be gone.
