<!-- sovereign-studio:hero:start -->
<p align="center">
  <img src="docs/assets/hero-banner.png" alt="BookCast — APPLE SILICON REMOTE DESKTOP" width="100%" />
</p>
<!-- sovereign-studio:hero:end -->

# BookCast (v1.2.0)

[![Release](https://img.shields.io/github/v/release/mischa-thisness/bookcast?style=flat-square)](https://github.com/mischa-thisness/bookcast/releases)
[![CI](https://github.com/mischa-thisness/bookcast/actions/workflows/ci.yml/badge.svg)](https://github.com/mischa-thisness/bookcast/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg?style=flat-square)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%2014%2B%20Apple%20Silicon%20%7C%20WebCodecs%20PWA-222222?style=flat-square)](#quick-start)
[![MCP](https://img.shields.io/badge/MCP-Streamable%20HTTP%20%26%20Stdio-6E56CF?style=flat-square)](#ai-agent--mcp-integration)
[![Zero Cloud](https://img.shields.io/badge/Cloud-Zero%20Cloud%20Loopback%20%2B%20Tailscale-16A34A?style=flat-square)](#security-model)

Zero-cloud, ultra-low-latency native **Apple Silicon macOS remote desktop server**, native **`CGVirtualDisplay` 120Hz HiDPI virtual display manager**, installable **Chrome WebCodecs mobile PWA**, and **embedded Streamable HTTP MCP / REST v1 / OpenAPI 3.1 / SSE AI agent server**.

[Highlights](#highlights) · [AI Agent & MCP](#ai-agent--mcp-integration) · [Repository Layout](#repository-layout) · [Quick Start](#quick-start) · [Configuration](#configuration-configbookcastconfigjson) · [Security Model](#security-model) · [Documentation](#documentation)

Licensed under the [MIT License](LICENSE).

---

<!-- sovereign-studio:showcase:start -->
## Visual Showcase

<p align="center">
  <img src="docs/assets/showcase-desktop.png" alt="BookCast Visual Showcase" width="100%" />
</p>
<!-- sovereign-studio:showcase:end -->

---

## Highlights

- **AI-Native / Full Embedded MCP Controllability (Zero Dependencies):**
  - **Embedded Streamable HTTP MCP (`http://127.0.0.1:18790/mcp`):** Built directly into `BookCastServer` in Swift — connect Antigravity, Cursor, Claude Code, Codex, VS Code, Windsurf, or OpenAI Agents with zero Python or Node install.
  - **Universal Zero-Dependency Python MCP (`mcp/bookcast_mcp.py`):** Pure Python 3.9+ stdlib stdio & `--http` server (macOS / Windows / Linux) that proxies live `:18790/mcp`, with an opt-in (`--local-fallback`) local `~/.config/bookcast/config.json` & diagnostics engine for when the app is offline.
  - **10 Read & Write Tools + 4 Live Resources + 3 Prompts:** Full programmatic control over capture start/stop/codec/fps/bitrate/Sharp-Text, `CGVirtualDisplay` (`phone` 20:9 / `16:9`), `displayplacer` presets, `NSWindow` Privacy Curtain, `caffeinate` wake/keep-awake, `NSPasteboard` clipboard, opt-in `CGEvent` input, config, and TCC/VideoToolbox diagnostics.
  - **Local REST API v1 + OpenAPI 3.1 + Live SSE Events:** `/api/v1/*`, `/openapi.json`, `/.well-known/agent.json`, and `/api/v1/events` real-time SSE stream, plus [llms.txt](llms.txt) and portable [skills/bookcast/SKILL.md](skills/bookcast/SKILL.md).
  - **Strict Safety Guardrails:** Loopback-only (`127.0.0.1`) by default, browser `Origin:` CSRF rejection (`403`), `Cache-Control: no-store`, constant-time Bearer token auth on every agent request (local and remote), `agent_mcp_enabled` kill switch (`503`), secret redaction, and **opt-in** `agent_allow_input` (default `false`) for synthetic input injection. The kill switch, the input opt-in, and the agent token can only be changed on the Mac itself, never through the API.

- **Hardware-Accelerated Apple Silicon Capture & Encode (`Sources/CaptureEngine.swift`):**
  - Native `ScreenCaptureKit` (`SCStream`) + `VideoToolbox` real-time **H.264 High Profile** and **HEVC / H.265 Main Profile** Annex-B streaming up to **120 fps** with zero B-frame reordering latency and automatic keyframe parameter-set prepending.
  - **Retina Sharp Text 2x Mode:** Full-range NV12 (`420YpCbCr8BiPlanarFullRange`) native 2x Retina pixel capture for razor-sharp dark-mode terminals and IDEs on high-DPI mobile OLED screens.
  - Optional `48 kHz` stereo PCM16 system audio capture over the same WebSocket connection. Audio capture is shared: while it is on (from any viewer's Audio button, `bookcast_stream audio_enabled` or `default_audio_enabled`) every connected viewer receives it and shows Audio On, and a viewer that reconnects with audio on turns it back on.
  - **Live reconfiguration:** bitrate, frame rate and the audio toggle are applied to the running stream; a resolution or codec change swaps only the encoder. The stream is rebuilt only when the display or Sharp Text mode changes.
  - **Adaptive bitrate:** the PWA reports how late frames arrive and how deep its decoder queue is four times a second; on congestion the Mac cuts the live encoder bitrate by 30% and climbs back after a few clean seconds. The bitrate you pick is the ceiling. Set `"adaptive_bitrate": false` to hold a fixed bitrate.
  - **Backpressure without corruption:** when a viewer cannot keep up, frames are skipped before encoding (never mid-GOP), and a viewer that did miss frames is resynchronised with a keyframe.

- **Headless / Clamshell Virtual Displays & System Controls (`Sources/VirtualDisplayManager.swift`, `Sources/InputAndSystem.swift`):**
  - Zero-dependency native `CGVirtualDisplay` creating 120Hz HiDPI virtual screens on demand: **20:9 Mobile OLED** (`1496×672 @2x = 2992×1344 @120Hz`) and **16:9 Desktop** (`1920×1080 @2x = 3840×2160 @120Hz`).
  - **Native Privacy Curtain:** Borderless black `NSWindow` overlays across physical monitors so local screens go completely dark while remote viewers still see the live desktop. The capture filter excludes BookCast as an application (and is refreshed when the curtain windows appear), with `sharingType = .none` as a second layer, because some macOS releases capture `.none` windows anyway. Displays attached later are covered too, and if the last viewer disconnects the curtain stays up and the Mac locks after 30 seconds without a reconnect. At the Mac, locking the screen (Control-Command-Q or the menu-bar **Lock Screen** item) lowers a curtain no viewer is using (see `SECURITY.md`).
  - Config-driven `displayplacer` presets (`phone`, `desk`, or custom layouts) that automatically adapt across docked, undocked, and clamshell topologies.
  - `caffeinate` display wake pulses & persistent keep-awake, plus bidirectional `NSPasteboard` clipboard sync.

- **Installable Zero-Build Mobile WebCodecs PWA (`Resources/`):**
  - Hardware-decoded Chrome `WebCodecs` `VideoDecoder` (H.264 + auto-probed HEVC) + Web Audio PCM16 playback.
  - Polished macOS-style **Trackpad** & **Direct Touch** modes: non-linear pointer acceleration, double- and triple-tap clicks, double-tap-and-move drag, 2-finger right-click, 2-finger inertial scroll, midpoint-anchored pinch-zoom & pan, 3-finger swipe Spaces / Mission Control, and a sticky macOS modifier bar (`⌘ ⌥ ⌃ ⇧`).
  - Direct Touch: hold a finger still for about half a second to press and drag (move windows, select text). A desktop browser's mouse positions the Mac's pointer directly in either mode: hovering moves it, and the left, middle and right buttons (with their drags) map to the Mac's.
  - Hardware (Bluetooth or desktop) keyboards send the physical key (`KeyboardEvent.code`), so shifted symbols and punctuation type through the Mac's own keyboard layout, as with a keyboard plugged into the Mac; characters with no key code fall back to Unicode text, and an unsupported key shows a notice instead of being dropped.

---

## AI Agent & MCP Integration

Whenever `BookCast.app` is running, your Mac's streaming pipeline, virtual displays, Privacy Curtain, wake controls, clipboard, and diagnostics are immediately controllable by any AI agent over **Streamable HTTP MCP**, **stdio MCP**, or **REST + SSE**.

### 1-Step MCP Connection

**Option A — Embedded Streamable HTTP MCP (Recommended · Zero Dependencies):**
Works with Antigravity, Cursor, Claude Code, Codex, Windsurf, and OpenAI Agents:
```json
{
  "mcpServers": {
    "bookcast": {
      "url": "http://127.0.0.1:18790/mcp",
      "headers": { "Authorization": "Bearer <contents of ~/.config/bookcast/agent-token>" }
    }
  }
}
```
For **VS Code** (`.vscode/mcp.json`), use `"servers": { "bookcast": { "type": "http", "url": "http://127.0.0.1:18790/mcp", "headers": { "Authorization": "Bearer <agent token>" } } }`.

Every MCP, REST, and SSE request must carry `Authorization: Bearer <agent token>`, including requests from the Mac itself. The agent token is `BOOKCAST_AGENT_TOKEN`, else `agent_remote_token` in the config, else the contents of `~/.config/bookcast/agent-token` (created on first launch, mode `0600`). It is separate from the PWA token in `~/.config/bookcast/token`, which agent routes never accept, so an agent client config that leaks does not give PWA control and a phone that is lost does not give agent access.

**Option B — Universal Stdio MCP (Claude Desktop / Opt-In Offline Fallback / Cross-Platform):**
```json
{
  "mcpServers": {
    "bookcast": {
      "command": "python3",
      "args": ["/path/to/bookcast/mcp/bookcast_mcp.py"]
    }
  }
}
```

The stdio server needs no extra setup on the Mac: it reads the agent token file and sends it for you. If BookCast.app is not running, tool calls return a `bookcast_unreachable` error; add `"--local-fallback"` to `args` to use the limited local engine instead (results are labelled, and never with `BOOKCAST_URL`). See [mcp/README.md](mcp/README.md) for remote use.

**Config Generators** (print a placeholder for the token; add `--show-token` to embed the real value):
```bash
/Applications/BookCast.app/Contents/MacOS/BookCast --mcp-config http [--show-token]
python3 mcp/bookcast_mcp.py --print-config [http|stdio|claude|cursor|antigravity|codex|vscode] [--show-token]
```

### MCP Tools, Resources & Prompts

| Tool | Read-Only | Controls |
|---|---|---|
| `bookcast_status` | Yes | Port, WS/SSE clients, capture state, codec/fps/bitrate/sharp-text, displays, virtual display, curtain, awake, TCC permissions, guardrails |
| `bookcast_stream` | No | `start`, `stop`, `restart`, `set_encoder`, `request_keyframe`, `status` (`h264`/`hevc`, `15`–`120` fps, bitrate Mbps, `sharp_text_2x`, `audio_enabled`); capture started with no viewer connected stops by itself after 60 s; `start`, `restart` and `set_encoder` wait up to 2.5 s and report the resulting state (`pending: true` while still starting, `capture_not_started` when capture failed to start) |
| `bookcast_virtual_display` | No | `enable` (`phone`/`pixel` 20:9 or `16:9` 120Hz HiDPI), `disable`, `toggle`, `status` via `CGVirtualDisplay` |
| `bookcast_display_preset` | No *(Destructive)* | `apply` a saved preset by name, `list`, or `save` physical display presets (`phone`, `desk`, or custom validated `displayplacer` display specs; no inline arguments on `apply`; a failed `apply` returns the requested `preset`, the unchanged `active_preset` and an `error` code (`preset_not_configured`, `displayplacer_failed`, ...)) |
| `bookcast_privacy_curtain` | No *(Destructive)* | `enable`, `disable`, `toggle`, `status` for native `NSWindow` (`sharingType = .none`) Privacy Curtain |
| `bookcast_awake` | No | `wake` (`caffeinate -u -t 5`), `keep_awake_on`, `keep_awake_off` (`caffeinate -d -i`, which ends by itself when BookCast exits), `status` |
| `bookcast_clipboard` | No *(Destructive)* | `set` host macOS `NSPasteboard` clipboard text, or `get` it — **reading is disabled unless the owner sets `agent_allow_clipboard_read: true` on the Mac (default `false`, not changeable through the API)** |
| `bookcast_input` | No *(Opt-In)* | Inject `move`, `click`, `scroll`, `key`, `combo`, `text` via `CGEvent` — **disabled unless the owner sets `agent_allow_input: true` on the Mac (default `false`, not changeable through the API)**; each call also passes `confirm: true` as an acknowledgement |
| `bookcast_config` | No *(Destructive)* | `get` (tokens redacted) or `set` host name and default codec/fps/bitrate (`agent_allow_input`, `agent_allow_clipboard_read`, `agent_mcp_enabled`, `agent_remote_token`, `displayplacer_path`, and `displayplacer_allow_user_writable` are read-only through the API) |
| `bookcast_diagnostics` | Yes | Verify Screen Recording, Accessibility, VideoToolbox H.264/HEVC, `CGVirtualDisplay`, `displayplacer`, and `tailscale serve` |

- **4 Live Resources (`resources/read`):** `bookcast://status`, `bookcast://displays`, `bookcast://encoder`, `bookcast://config` *(tokens redacted)*.
- **3 Built-In Prompts (`prompts/get`):** `prepare-mobile-session`, `privacy-clamshell-mode`, `diagnose-stream-quality`.

### What Your AI Agent Can Do (Example Prompts)

- **Diagnose stream & macOS TCC health (Read):** *"Check why BookCast looks blurry or dropped frames — verify Screen Recording and Accessibility permissions, VideoToolbox HEVC support, active encoder settings, and `tailscale serve` status."* → calls `bookcast_status` and `bookcast_diagnostics`.
- **Spin up a mobile OLED coding session (Write):** *"Wake the Mac, create a 20:9 120Hz HiDPI virtual display, turn on HEVC 120 fps Sharp Text 2x at 24 Mbps, and keep the system awake."* → calls `bookcast_awake(action="keep_awake_on")`, `bookcast_virtual_display(action="enable", profile="phone")`, and `bookcast_stream(action="set_encoder", ...)`.
- **Engage Privacy Curtain for clamshell or public work (Write):** *"Black out my physical desk monitors while keeping the remote WebCodecs stream live, and switch back to my desk `displayplacer` layout when I'm done."* → calls `bookcast_privacy_curtain(action="enable")` and later `bookcast_display_preset(action="apply", preset="desk")`.
- **Sync host clipboard on demand (Read + Write):** *"Copy this build summary onto my Mac's clipboard so I can paste it on the remote desktop."* → calls `bookcast_clipboard(action="set", ...)`.
- **Guardrailed synthetic input (Guardrail):** *"Click or type into a window on the Mac."* → `bookcast_input` stays disabled unless you opt in yourself by setting `agent_allow_input: true` in `~/.config/bookcast/config.json` on the Mac. An agent cannot flip that setting through MCP or REST; `confirm: true` on each call is only an acknowledgement.

### Local REST API v1, OpenAPI 3.1 & Real-Time SSE

All tools are also exposed as standard JSON HTTP endpoints on `http://127.0.0.1:18790`:
- **Discovery & Read (`GET`):** `/.well-known/agent.json`, `/openapi.json` (OpenAPI 3.1.0), `/api/v1/status`, `/api/v1/displays`, `/api/v1/encoder`, `/api/v1/config`, `/api/v1/diagnostics`, `/api/v1/events` (`text/event-stream` SSE).
- **Control (`POST`):** `/api/v1/tool/<name>`, `/api/v1/stream`, `/api/v1/virtual-display`, `/api/v1/display-preset`, `/api/v1/privacy-curtain`, `/api/v1/awake`, `/api/v1/clipboard`, `/api/v1/input`, `/api/v1/config`.

Every request needs the Bearer token (only `GET /health` is public):

```bash
AUTH="Authorization: Bearer $(cat ~/.config/bookcast/agent-token)"

# Inspect unified state
curl -s -H "$AUTH" http://127.0.0.1:18790/api/v1/status

# Enable 20:9 HiDPI Virtual Display + HEVC 120fps Sharp Text 2x
curl -s -X POST http://127.0.0.1:18790/api/v1/virtual-display \
  -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"action":"enable","profile":"phone"}'

curl -s -X POST http://127.0.0.1:18790/api/v1/stream \
  -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"action":"set_encoder","codec":"hevc","fps":120,"sharp_text_2x":true,"bitrate_mbps":24}'

# Subscribe to real-time state updates (SSE)
curl -N -H "$AUTH" http://127.0.0.1:18790/api/v1/events
```

See [mcp/README.md](mcp/README.md) for full schemas, Bearer auth details, and self-test instructions (`python3 mcp/bookcast_mcp.py --self-test`).

---

<!-- sovereign-studio:arch:start -->
## Architecture & Signal Flow

- **Host (`BookCast.app`, one process):** ScreenCaptureKit captures one display (physical or `CGVirtualDisplay`), VideoToolbox encodes H.264 or HEVC, and optional system audio is sent as 16-bit PCM. Frames are copied into WebSocket messages; there is no zero-copy path.
- **Listener:** a single `Network.framework` HTTP/1.1 + WebSocket + SSE server on `127.0.0.1:<port>` serves the PWA, `/ws`, the embedded MCP endpoint and REST/SSE. It does not listen on the LAN; remote devices reach it through `tailscale serve` (or another HTTPS reverse proxy).
- **Viewer (PWA):** decodes with WebCodecs and sends pointer, keyboard and clipboard commands back over the same WebSocket; BookCast injects them with `CGEvent`.
- **Agents:** MCP (Streamable HTTP on `/mcp`, or stdio through `mcp/bookcast_mcp.py`), REST `/api/v1/*` and SSE `/api/v1/events`, all behind the agent token.
- **Display layout:** `displayplacer` presets change the physical layout only when asked; an unsaved `desk` preset puts back the layout from before the first preset, and nothing is restored automatically on disconnect or quit.
<!-- sovereign-studio:arch:end -->

**Capture lifecycle.** Capture starts when the first viewer connects and stops when the last one leaves; capture an agent or the REST API started with no viewer connected stops by itself after 60 seconds. Starts, stops and setting changes run one at a time, so a quick connect-and-disconnect cannot leave the screen recording. If ScreenCaptureKit ends the stream (a display was unplugged or the Mac slept), BookCast restarts it with backoff while capture is wanted, and it also restarts when the captured display is removed, changes size, or a pinned virtual display appears. Choosing **Stop Sharing** in the macOS menu bar is honoured: capture stays off and viewers get a message until a viewer changes a stream setting or reconnects.

---

## Repository Layout

```text
bookcast/
├── Sources/
│   ├── BookCastConfig.swift         # Config loader/saver, dynamic host label, token resolution, redaction
│   ├── BookCastAgentServer.swift    # Embedded Streamable HTTP MCP, REST v1, OpenAPI 3.1, Manifest & SSE
│   ├── CaptureEngine.swift          # ScreenCaptureKit + VideoToolbox H.264/HEVC encoder + PCM16 audio
│   ├── VirtualDisplayManager.swift  # Native CoreGraphics CGVirtualDisplay (20:9 mobile & 16:9 @120Hz)
│   ├── InputAndSystem.swift         # CGEvent input, NSPasteboard, Privacy Curtain, caffeinate, displayplacer
│   ├── PrivacyCurtainPolicy.swift   # What the curtain does when the last viewer disconnects
│   ├── AuditLog.swift               # Session audit log (unified log, category session-audit)
│   ├── StatusMenu.swift             # Menu-bar item: viewer list, disconnect, refuse viewers, quit
│   ├── WebSocketServer.swift        # Pure Network.framework HTTP/1.1 + RFC 6455 WebSocket + SSE listener
│   └── main.swift                   # Entry point, resource lookup & CLI flags (--mcp-config, --version)
├── Tests/
│   ├── BookCastTests/               # XCTest unit tests for the Swift server (`swift test`)
│   └── js/                          # node --test unit tests for the PWA's stream-core.js
├── Package.swift                    # Dependency-free SwiftPM package (build, test, IDE indexing)
├── Resources/
│   ├── index.html                   # Installable dark mobile WebCodecs PWA UI
│   ├── app.css                      # PWA styles (kept out of index.html for the CSP)
│   ├── app.js                       # WebCodecs H.264/HEVC decoder, Web Audio, multi-touch trackpad engine
│   ├── stream-core.js               # Pure packet parsing and pointer/zoom maths (unit-tested)
│   ├── manifest.webmanifest         # PWA manifest
│   └── icon.svg                     # Vector app icon
├── mcp/
│   ├── bookcast_mcp.py              # Universal zero-dependency Python 3.9+ stdlib stdio & --http MCP server
│   └── README.md                    # MCP client configs, tool tables, REST/SSE API & safety guardrails
├── skills/
│   └── bookcast/SKILL.md            # Portable cross-agent skill definition
├── scripts/
│   └── build.sh                     # Single-command swiftc build & /Applications/BookCast.app packager
├── macos/
│   ├── Info.plist                   # App bundle Info.plist template (dev.bookcast.app)
│   └── launchagents/
│       └── dev.bookcast.app.plist   # Optional user LaunchAgent template
├── config/
│   └── config.example.json          # ~/.config/bookcast/config.json schema
├── .github/workflows/ci.yml         # macOS Swift build + unit tests, PWA JS check + unit tests, Python MCP self-test, hygiene
├── llms.txt                         # Machine-readable AI discovery index
├── AGENTS.md                        # Developer / coding-agent quick context
├── SECURITY.md                      # Threat model & security architecture
├── CONTRIBUTING.md                  # Contribution guidelines
└── LICENSE                          # MIT License
```

---

## Quick Start

### 1. Prerequisites

- **Host:** macOS 14+ on Apple Silicon with Xcode Command Line Tools (`swiftc`).
- **Client:** Any modern mobile or desktop browser with **WebCodecs** (e.g., Chrome on Android / macOS / Windows / Linux).
- **Optional:**
  - `brew install displayplacer` (for switching physical monitor layouts via `phone` / `desk` presets)
  - [Tailscale](https://tailscale.com/) (`tailscale serve`) for encrypted private remote access over mobile data or Wi-Fi
  - Python 3.9+ (only if using `mcp/bookcast_mcp.py` stdio fallback; zero pip packages required)

### 2. Build & Install `/Applications/BookCast.app`

```bash
git clone https://github.com/mischa-thisness/bookcast.git
cd bookcast
chmod +x scripts/build.sh
./scripts/build.sh
open /Applications/BookCast.app   # skip this if you will install the LaunchAgent in step 4
```

Run BookCast either with `open` or through the LaunchAgent in step 4, not both. Only one process can listen on the port: a second copy logs `cannot listen on 127.0.0.1:18790`, retries for about 40 seconds and then exits with an error.

`build.sh` builds an arm64 binary (`BOOKCAST_ARCH` overrides it), assembles the bundle in a staging folder, signs it with the hardened runtime (`codesign --options runtime`), checks the signature and bundled PWA files, and only then replaces `/Applications/BookCast.app` in one rename. If the LaunchAgent from step 4 is loaded, the script unloads it before the swap and loads it again afterwards, so launchd never restarts the old binary mid-install; other running copies are stopped. The installed app serves the PWA only from its own `Resources/`. Builds are not notarized.

The default signature is ad hoc, and macOS identifies an ad-hoc app by the hash of that exact build. After each rebuild, Screen Recording asks again, and Accessibility may still show BookCast as enabled while doing nothing: remove BookCast from the Accessibility list with **−** and add it again. To keep the grants across rebuilds, sign with a stable identity: set `BOOKCAST_SIGN_IDENTITY` to the name of a Developer ID certificate, or of a self-signed one created in Keychain Access (**Certificate Assistant → Create a Certificate…**, type **Code Signing**).

On first launch, BookCast generates two 256-bit tokens (mode `0600`) if they do not already exist: the PWA login in `~/.config/bookcast/token` (or `BOOKCAST_TOKEN`) and the agent API token in `~/.config/bookcast/agent-token` (or `BOOKCAST_AGENT_TOKEN` / `agent_remote_token`). Tokens must be at least 32 characters without spaces; BookCast refuses to start with a shorter PWA token, changes a token file that other users can read to mode `0600`, and refuses one owned by another user. `~/.config/antigravity-mesh/token` is no longer read.

To replace a token (for example after losing a phone), run `/Applications/BookCast.app/Contents/MacOS/BookCast --rotate-token` for the PWA token, then restart BookCast (`launchctl kickstart -k gui/$(id -u)/dev.bookcast.app`) and enter the new token on each device; or `--rotate-token agent` for the agent token, which takes effect at once. Add `--show-token` to print the new value.

Grant macOS permissions in **System Settings → Privacy & Security**. On first launch BookCast asks for both, which also adds it to these lists (if it is missing, add `/Applications/BookCast.app` with **+**):
1. **Screen & System Audio Recording** → enable **BookCast**
2. **Accessibility** → enable **BookCast** *(required for cursor & keyboard control)*

macOS applies a new Screen Recording grant only when BookCast starts again: choose **Restart BookCast** in its menu-bar menu (it also lists any permission still missing), then reconnect.

### 3. Expose Privately Over Tailscale Serve (Recommended)

```bash
tailscale serve --bg --https=8444 http://127.0.0.1:18790
```

Open `https://<your-mac>.<your-tailnet>.ts.net:8444` in Chrome on your phone, enter the token from `~/.config/bookcast/token`, and tap **Add to Home Screen** for a fullscreen native-feeling PWA. A pairing link may carry the token in the fragment (`https://<your-mac>.<your-tailnet>.ts.net:8444/#token=<token>`), which never reaches the server; a `?token=` query is not accepted.

### 4. Optional Auto-Start at Login (LaunchAgent)

If BookCast is already running (for example from `open` in step 2), quit it first with **Quit BookCast** in the menu bar, so the copy launchd starts is the only one.

```bash
mkdir -p ~/Library/Logs/BookCast && chmod 700 ~/Library/Logs/BookCast
sed "s|__HOME__|$HOME|g" macos/launchagents/dev.bookcast.app.plist > ~/Library/LaunchAgents/dev.bookcast.app.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.bookcast.app.plist
```

Logs go to `~/Library/Logs/BookCast/` (readable only by you), not to the shared `/tmp`. If you installed an earlier template that logs to `/tmp/bookcast.*.log`, run `launchctl bootout gui/$(id -u)/dev.bookcast.app`, delete those two files, and repeat the steps above.

launchd restarts BookCast after a crash but not after **Quit BookCast** in the menu bar. An older copy of the template (`KeepAlive` set to `true`) restarts it even after Quit; copy the template again to change that.

---

## Configuration (`~/.config/bookcast/config.json`)

Copy [config/config.example.json](config/config.example.json) to `~/.config/bookcast/config.json` (or override the path via `BOOKCAST_CONFIG`):

```json
{
  "host_name": "studio-mac",
  "bundle_id": "dev.bookcast.app",
  "port": 18790,
  "default_codec": "h264",
  "default_width": 1600,
  "default_height": 900,
  "default_fps": 60,
  "default_bitrate_mbps": 10.0,
  "default_sharp_text": false,
  "default_audio_enabled": false,
  "adaptive_bitrate": true,
  "default_virtual_display_profile": "phone",
  "displayplacer_path": "",
  "displayplacer_allow_user_writable": false,
  "display_presets": {
    "phone": {
      "description": "Mobile-friendly HiDPI 1080p @ 120Hz",
      "args": []
    },
    "desk": {
      "description": "Native desktop monitor layout",
      "args": []
    }
  },
  "remote_view_only": false,
  "capture_excluded_bundle_ids": [],
  "agent_mcp_enabled": true,
  "agent_allow_input": false,
  "agent_remote_token": "",
  "agent_allowed_hosts": ["*.ts.net"]
}
```

The `default_*` encoder values are read when BookCast starts: a change (in the file or through `bookcast_config`) applies after the next launch, while `bookcast_stream(action="set_encoder")` changes the running stream. `default_virtual_display_profile` is used by `bookcast_virtual_display` calls that name no profile. `bundle_id` matters only for a development binary run outside an app bundle (log subsystem and LaunchAgent label in messages); the installed app always uses its own bundle identifier.

`capture_excluded_bundle_ids` lists bundle IDs of apps (for example `["com.apple.mail"]`) whose windows and audio are left out of the stream; it applies the next time capture starts and can only be changed in the config file. Only apps already running when capture starts are excluded: an app opened later appears in the stream until capture restarts (for example after the viewer reconnects), so open excluded apps first.

If `config.json` exists but cannot be parsed (for example a trailing comma left by a hand edit), BookCast and `bookcast_mcp.py` log an error, list it under `actionable_issues` and `config_error` in diagnostics, and run on the defaults with `agent_mcp_enabled`, `agent_allow_input` and `agent_allow_clipboard_read` forced off. They also refuse to save settings or presets over the file (`config_not_saved`), so your presets and `agent_remote_token` are kept until you fix it. The guardrail keys count only as JSON `true` or `false`: any other value for `agent_mcp_enabled` keeps the agent API off.

### Setting Up Custom `displayplacer` Presets

Run `displayplacer list` on your Mac to inspect your persistent screen IDs and current layout command, then paste the display spec arguments into `display_presets.phone.args` and `display_presets.desk.args` (or save them via `bookcast_display_preset(action="save", ...)`). BookCast automatically filters presets to whichever monitors are currently connected across docked, undocked, and clamshell states. With no saved arguments, `phone` switches the main display to 1920x1080 at 60 Hz, and `desk` puts back the layout that was in place before BookCast first applied a preset (remembered in memory until BookCast quits; quitting does not restore it). The `phone` fallback runs only when BookCast can read and remember the current layout.

Preset arguments are validated before they are saved and again before they run: each entry must be a single display spec that starts with `id:` and contains only the `displayplacer` tokens `id`, `res`, `hz`, `color_depth`, `enabled`, `scaling`, `origin`, `degree`, `mode`, and `quiet`. Anything else is rejected (`invalid_preset_args`), and `apply` runs saved presets only.

`displayplacer` itself is launched only from a fixed list of install locations: `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, or `/usr/bin`. The `displayplacer_path` key (and the `DISPLAYPLACER_BIN` environment variable) can select one of these locations but cannot point anywhere else, and the key cannot be changed through MCP or REST.

BookCast also refuses to run a `displayplacer` whose file or any parent directory is user-writable, because a program it launches inherits its Screen Recording and Accessibility permissions. A Homebrew install (`/opt/homebrew/bin`, or `/usr/local/bin` on Intel) is user-writable, so after upgrading, presets fail with a hint until you opt in on the Mac by adding `"displayplacer_allow_user_writable": true` to `~/.config/bookcast/config.json` (this key is read-only through MCP/REST). MacPorts (`/opt/local/bin`) and `/usr/bin` installs are root-owned and work without the opt-in. The Tailscale probe in diagnostics runs only `/Applications/Tailscale.app` after checking that its code signature belongs to Tailscale Inc.; Homebrew and `~/.local/bin` copies of the `tailscale` CLI are not run.

### Environment Variables

| Variable | Default | Purpose |
|---|---|---|
| `BOOKCAST_PORT` | `18790` | Loopback HTTP/WS/MCP listener port |
| `BOOKCAST_TOKEN` | `~/.config/bookcast/token` | PWA/WebSocket auth token (at least 32 characters). Never accepted on MCP & `/api/v1/*` |
| `BOOKCAST_HOST_NAME` | `host_name` or macOS localized name | Display name shown in PWA header, title, and status JSON |
| `BOOKCAST_CONFIG` | `~/.config/bookcast/config.json` | Custom config file path |
| `BOOKCAST_RESOURCES` | Bundle `Resources/` | PWA static asset directory for a development binary (`.build/BookCast`). Ignored when BookCast runs from an app bundle, which serves only its own signed `Resources/` |
| `BOOKCAST_ADAPTIVE_BITRATE` | `adaptive_bitrate` in config (`true`) | Set to `false` to keep the encoder at the configured bitrate instead of following viewer congestion feedback |
| `BOOKCAST_AGENT_TOKEN` | `agent_remote_token` in config, then `~/.config/bookcast/agent-token` | Bearer token for MCP & `/api/v1/*` callers (at least 32 characters) |
| `BOOKCAST_AGENT_ALLOWED_HOSTS` | `agent_allowed_hosts` in config (`*.ts.net`) | Comma-separated `Host` names (besides loopback) that MCP & `/api/v1/*` answer to; `*.suffix` matches sub-domains. Add the name you use if you reach the Mac by anything other than a `*.ts.net` name |
| `BOOKCAST_AGENT_MCP_ENABLED` | `true` | Override master kill switch for `/mcp`, `/api/v1/*`, `/openapi.json`, and `/.well-known/agent.json` |
| `BOOKCAST_VIEW_ONLY` | `remote_view_only` in config (`false`) | Set to `true` to make PWA sessions view-only: the stream works, but mouse, keyboard, text, clipboard, display preset, virtual display, Privacy Curtain and keep-awake commands are refused. Read when a viewer connects; applies to every token holder |
| `BOOKCAST_AGENT_ALLOW_INPUT` | `false` | Override opt-in gate for `bookcast_input` (set on the Mac; not changeable through the API) |
| `BOOKCAST_AGENT_ALLOW_CLIPBOARD_READ` | `false` | Override opt-in gate for `bookcast_clipboard(action="get")` (set on the Mac; not changeable through the API) |
| `BOOKCAST_BUNDLE_ID` | `bundle_id` in config | Bundle ID used by a development binary outside an app bundle (log subsystem, LaunchAgent label in messages) |
| `DISPLAYPLACER_BIN` | `displayplacer_path` in config | Selects one of the allowed `displayplacer` locations (`/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, `/usr/bin`) |

`mcp/bookcast_mcp.py` also reads `BOOKCAST_URL` (remote BookCast to proxy to; `https://` unless loopback), `BOOKCAST_ALLOW_INSECURE_URL=1` (allow a plain `http://` remote URL), `BOOKCAST_SKIP_IDENTITY_CHECK=1` (skip the server identity proof for old builds), and `BOOKCAST_LOCAL_FALLBACK=1` / `BOOKCAST_OFFLINE=1` (use the local engine; see [mcp/README.md](mcp/README.md)).

`scripts/build.sh` reads `BOOKCAST_SKIP_INSTALL=1` (build `.build/BookCast` only), `BOOKCAST_USE_SWIFTPM=1` (build through `Package.swift`), `BOOKCAST_ARCH` (default `arm64`), `BOOKCAST_SIGN_IDENTITY` (default `-`, ad hoc), `BOOKCAST_APP_BUNDLE` (default `/Applications/BookCast.app`), `BOOKCAST_BUNDLE_ID` (default `dev.bookcast.app`) and `BOOKCAST_LAUNCHD_LABEL` (LaunchAgent reloaded after install, default `dev.bookcast.app`).

---

## Security Model

- **Zero Cloud, Loopback-First:** `BookCastServer` binds strictly to `127.0.0.1:18790`. Remote access is intended solely over encrypted private tunnels such as `tailscale serve`.
- **Constant-Time Auth, No Token Cookie:** WebSocket logins and `/api/auth` compare tokens in constant time. `/api/auth` only checks the token: it sets no cookie (cookies are scoped by host name, not port, so every other service on the Mac's name would receive it) and deletes the `bookcast_token` cookie earlier builds set, and no route reads a cookie. Tokens are never accepted in a URL query string: the PWA takes a pairing token only from the URL fragment and sends it to `/ws` as its first message (`{"type":"auth","token":...}`), and scripts use `Authorization: Bearer`. `/ws` and `/api/auth` reject browser requests from any other origin (`Origin` must match `Host`). After 20 wrong tokens within a minute, PWA logins (and, separately, agent requests) get `429` until the minute has passed.
- **Browser CSRF & DNS-Rebinding Defense:** All `/mcp`, `/openapi.json`, `/.well-known/agent.json`, `/api/v1/*`, and `/api/v1/events` routes reject any browser `Origin:` header or web-page fetch metadata (`Sec-Fetch-Site` other than `none`) with `403 Forbidden`, answer only to a `Host` of `127.0.0.1`, `localhost`, `[::1]` or a name matching `agent_allowed_hosts` (default `*.ts.net`), and emit `Cache-Control: no-store`.
- **Bearer Token on Every Agent Request:** `/mcp`, `/openapi.json`, `/.well-known/agent.json`, `/api/v1/*`, and `/api/v1/events` require a constant-time-checked `Authorization: Bearer <agent token>` from every caller, whether it connects directly over loopback or through `tailscale serve` or another reverse proxy. The PWA token is not accepted there. Loopback is shared by all local users and processes, so it is not treated as trusted. Only `GET /health` is public, and it returns just `{"ok": true}`.
- **Visible Sessions and an Audit Trail on the Mac:** A menu-bar item shows whether viewers are connected and from which address, and offers **Disconnect All Clients**, **Refuse New Viewers** and **Quit BookCast**. Viewer logins, refused logins, disconnects, state-changing PWA commands, agent tool calls and these owner actions are written to the macOS unified log (subsystem `dev.bookcast.app`, categories `session-audit` and `agent-audit`); typed, pasted or copied text is never logged. Review with `log show --predicate 'subsystem == "dev.bookcast.app"' --info --last 1d`.
- **Opt-In Input & Kill Switch, Owner-Controlled:** `bookcast_input` is disabled by default (`agent_allow_input: false`); `agent_mcp_enabled: false` disables all agent endpoints (`503`) from the next request, and open `/api/v1/events` streams are closed within 15 seconds; `BOOKCAST_AGENT_MCP_ENABLED` overrides the config value. Both settings, and `agent_remote_token`, are read-only through MCP and REST (`read_only_config_key`, HTTP `403`): change them by editing `~/.config/bookcast/config.json` on the Mac or with the `BOOKCAST_AGENT_*` environment variables. The `confirm: true` argument on `bookcast_input` is supplied by the caller, so treat it as an acknowledgement, not as a human approval.

See [SECURITY.md](SECURITY.md) for the complete security architecture.

---

## AI Authorship & Provenance

This project — including its native platform implementations, embedded & stdio MCP/REST/OpenAPI/SSE server, CLI tooling, test suites, CI workflows, and documentation — was generated and built by **Gemini 4 Neon (Extra High / XHigh reasoning effort)** in **Google Antigravity**, under the direction, testing, and architectural review of Mischa.

---

## Documentation

- [mcp/README.md](mcp/README.md) — MCP Streamable HTTP & stdio setup, 10 tools, 4 resources, 3 prompts, REST/SSE API, and safety guardrails.
- [llms.txt](llms.txt) — Concise machine-readable index for LLMs and coding agents.
- [AGENTS.md](AGENTS.md) — Repository map and invariants for coding agents.
- [skills/bookcast/SKILL.md](skills/bookcast/SKILL.md) — Drop-in portable AI agent skill.
- [config/config.example.json](config/config.example.json) — Complete `~/.config/bookcast/config.json` schema.
- [SECURITY.md](SECURITY.md) — Threat model and vulnerability disclosure policy.
- [CONTRIBUTING.md](CONTRIBUTING.md) — Local build, verification checks, and coding guidelines.
- [LICENSE](LICENSE) — MIT License.
