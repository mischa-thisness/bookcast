# MCP & AI Agent Integration (`bookcast` v1.2.0)

`bookcast` ships as a **first-class, AI-agent-native macOS remote desktop server** with zero cloud dependencies. Whenever `BookCast.app` is running on macOS (or when running `mcp/bookcast_mcp.py --http`), it exposes:

- **Embedded Streamable HTTP MCP:** `POST http://127.0.0.1:18790/mcp` (zero runtime dependencies, built directly into Swift `BookCastServer`)
- **Universal Stdio & Standalone HTTP MCP:** `python3 mcp/bookcast_mcp.py` (macOS / Windows / Linux, zero pip packages; proxies live `:18790/mcp`, with an opt-in local config/diagnostics fallback when the app is not running)
- **Local REST API v1 + OpenAPI 3.1:** `GET http://127.0.0.1:18790/openapi.json` & `/api/v1/*`
- **Live Server-Sent Events (SSE):** `GET http://127.0.0.1:18790/api/v1/events`
- **Agent Discovery Manifest:** `GET http://127.0.0.1:18790/.well-known/agent.json`

Protocol versions supported: `2024-11-05`, `2025-03-26`, `2025-06-18`, `2025-11-25`, `2026-01-26`.

Transport details (both servers): send one JSON-RPC object per `POST /mcp`; a batch array gets HTTP `400` with JSON-RPC error `-32600`. BookCast sends no server-initiated messages, so `GET /mcp` answers `405` with `Allow: POST, DELETE` instead of opening an SSE stream; endpoint metadata is in `/.well-known/agent.json` and live status events are on `/api/v1/events`. `DELETE /mcp` returns `204`. A trailing slash (`/mcp/`, `/api/v1/status/`) reaches the same route.

---

## 1-Step Client Setup

### Option A — Embedded Streamable HTTP MCP (Recommended · Zero Dependencies)

Works directly with **Antigravity, Cursor, Claude Code, Codex, Windsurf, and OpenAI Agents SDK**:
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

> **Authentication is always required.** Every `/mcp`, `/api/v1/*`, `/openapi.json`, and `/.well-known/agent.json` request must send `Authorization: Bearer <agent token>`, including requests made on the Mac itself. Requests without it get `401` (`bearer_token_required`). The agent token is `BOOKCAST_AGENT_TOKEN` or `agent_remote_token` if you set one, otherwise the contents of `~/.config/bookcast/agent-token` (generated on first launch, mode `0600`). The PWA token (`~/.config/bookcast/token`, `BOOKCAST_TOKEN`) is not accepted here; configs that pasted it before this change get `401 invalid_bearer_token` and must be regenerated with `--mcp-config <client> --show-token`. Tokens must be at least 32 characters (`503 agent_token_too_weak` otherwise), and after 20 wrong tokens in a minute requests get `429 too_many_failed_attempts` for the rest of that minute. Replace the agent token with `BookCast --rotate-token agent` (or `python3 mcp/bookcast_mcp.py --rotate-token agent`); it takes effect at once.

**VS Code (`.vscode/mcp.json`):**
```json
{
  "servers": {
    "bookcast": {
      "type": "http",
      "url": "http://127.0.0.1:18790/mcp",
      "headers": { "Authorization": "Bearer <contents of ~/.config/bookcast/agent-token>" }
    }
  }
}
```

### Option B — Universal Stdio MCP (Claude Desktop / Headless / Opt-In Offline Fallback)

Cross-platform Python 3.9+ stdlib (zero pip installs):
```json
{
  "mcpServers": {
    "bookcast": {
      "command": "python3",
      "args": ["/absolute/path/to/bookcast/mcp/bookcast_mcp.py"]
    }
  }
}
```

When it talks to the local app, the stdio server reads `~/.config/bookcast/agent-token` (or `agent_remote_token`) itself and attaches the Bearer header, so this snippet needs no token. The on-disk token is never sent to a host named by `BOOKCAST_URL`; set `BOOKCAST_AGENT_TOKEN` for that.

**When BookCast is not reachable.** The stdio server still answers `initialize`, `ping` and the tool/resource/prompt lists, so clients can connect before the app starts, but every other request gets a JSON-RPC error (`-32002`, `bookcast_unreachable`). HTTP errors from the app (`401`, `403`, `503`, ...) come back as JSON-RPC errors too (`-32001`, or `-32003` for `agent_mcp_disabled`), with `data.http_status`. A server that cannot prove it holds the token gets `-32004` (`bookcast_identity_unverified`) and is never sent the token. If no complete reply arrives in time (8 s), or the connection fails in any other way than being refused or unroutable (a reset, a TLS error), the call gets `-32005` (`bookcast_no_reply`) and is never re-run locally, because the app may still carry it out; check `bookcast_status` before retrying. Requests to a loopback BookCast bypass `HTTP(S)_PROXY` and the system proxy. The server logs to stderr whenever the backend answering requests changes. To run tools on *this* machine instead while the local app is down (connection refused, not merely slow), opt in with `--local-fallback` (add it to `args`) or `BOOKCAST_LOCAL_FALLBACK=1`; `BOOKCAST_OFFLINE=1` skips the app entirely. Locally served results carry `_meta: {"dev.bookcast/served_by": "local_fallback"}` and a text notice. The fallback is never used with `BOOKCAST_URL`: the server refuses to start if both are set. While `agent_mcp_enabled` is `false`, the stdio server refuses every request, `initialize` and `ping` included, with `-32003`, matching the app's `503` on every agent route.

**Same results from both servers.** BookCast.app and `bookcast_mcp.py` (`--http` or its local engine) return the same `serverInfo` (`bookcast`), error codes and result keys. Status, encoder and display results carry `mode` (`native` from the app, `standalone_fallback` from the local engine); values the local engine cannot know, such as the app's `permissions`, are `null`, and its `displays` list is empty. Boolean arguments accept JSON `true`/`false`, the numbers `0`/`1` and the words `true`/`false`/`yes`/`no`/`on`/`off`. `/api/v1/events` stays open on both and sends a status event when the state changes, otherwise `: keepalive` every 15 s; `ts_utc` is `YYYY-MM-DDTHH:MM:SSZ`.

**Config generators** (the token is printed as a placeholder unless you add `--show-token`):
```bash
# Native binary (macOS)
/Applications/BookCast.app/Contents/MacOS/BookCast --mcp-config http
/Applications/BookCast.app/Contents/MacOS/BookCast --mcp-config http --show-token

# Cross-platform Python server
python3 mcp/bookcast_mcp.py --print-config http
python3 mcp/bookcast_mcp.py --print-config claude
python3 mcp/bookcast_mcp.py --print-config vscode
```

**Remote Tailscale / LAN Agent Connection:**
1. Optionally set `"agent_remote_token"` to a strong random secret in `~/.config/bookcast/config.json` (or export `BOOKCAST_AGENT_TOKEN`) instead of the generated `~/.config/bookcast/agent-token`. Once set, it is the only Bearer token the agent routes accept. If you reach the Mac by a name other than `*.ts.net` (a LAN name or your own reverse proxy), add that name to `"agent_allowed_hosts"` (or `BOOKCAST_AGENT_ALLOWED_HOSTS`), or agent requests get `403 host_not_allowed`.
2. Point your stdio proxy at the remote host:
   ```bash
   BOOKCAST_URL="https://studio-mac.tailnet.ts.net:8444" \
   BOOKCAST_AGENT_TOKEN="your-remote-token" \
   python3 mcp/bookcast_mcp.py
   ```
   `BOOKCAST_URL` must use `https://` (as `tailscale serve` provides) unless it points at `127.0.0.1`, `localhost` or `[::1]`; a plain `http://` remote URL is refused at startup because the token would travel unencrypted (set `BOOKCAST_ALLOW_INSECURE_URL=1` only for a network you trust). Redirects are not followed. If the remote Mac cannot be reached, calls fail with `bookcast_unreachable` and never run on the local machine.

   **Server identity check.** Before the stdio proxy sends its token (to the local app or to `BOOKCAST_URL`), it asks `GET /api/identity?nonce=<random hex>` and checks the returned HMAC-SHA256 proof, which only a server holding the same token can compute; the token never crosses the connection for this. If the proof is missing or wrong, the call fails with JSON-RPC error `-32004` (`bookcast_identity_unverified`) and the token is not sent. That happens with a wrong token, and also when another program is listening on BookCast's port while the app is down. BookCast builds older than this check have no `/api/identity`; set `BOOKCAST_SKIP_IDENTITY_CHECK=1` to talk to them.

---

## MCP Capabilities

### 10 Tools (with MCP Annotations & `structuredContent`)

| Tool | Read-Only | Destructive | What It Controls |
|---|---|---|---|
| `bookcast_status` | Yes | No | Unified live snapshot: port, WS/SSE clients, capture state, encoder, displays, virtual display, Privacy Curtain, keep-awake, TCC permissions, safety flags |
| `bookcast_stream` | No | No | `start`, `stop`, `restart`, `set_encoder`, `request_keyframe`, `status` — codec (`h264`/`hevc`), fps (`15`–`120`), bitrate Mbps, resolution, `sharp_text_2x`, `audio_enabled`, `display_id` or `display_index`; capture started with no viewer connected stops by itself after 60 s; `start`, `restart` and `set_encoder` wait up to 2.5 s and report the resulting state (`pending: true` while still starting, `capture_not_started` when capture failed to start) |
| `bookcast_virtual_display` | No | No | `enable` (`phone`/`pixel` 20:9 HiDPI `2992x1344@120Hz` or `16:9` `3840x2160@120Hz`), `disable`, `toggle`, `status` via `CGVirtualDisplay` |
| `bookcast_display_preset` | No | **Yes** | `apply` a saved preset by name (changes display resolution and arrangement), `list`, or `save` physical display layout presets (`phone`, `desk`, or custom validated `displayplacer` display specs; `apply` takes no inline `args`; a failed `apply` returns the requested `preset`, the unchanged `active_preset` and an `error` code (`preset_not_configured`, `displayplacer_failed`, ...)) |
| `bookcast_privacy_curtain` | No | **Yes** | `enable`, `disable`, `toggle`, `status` on native borderless black `NSWindow` (`sharingType = .none`) Privacy Curtain |
| `bookcast_awake` | No | No | `wake` (`caffeinate -u -t 5`), `keep_awake_on`, `keep_awake_off` (`caffeinate -d -i`, which ends by itself when BookCast exits), `status` |
| `bookcast_clipboard` | No | **Yes** | `set` (overwrites) macOS `NSPasteboard` clipboard text, or `get` it — **`get` is refused (`clipboard_read_disabled`, HTTP `403`) unless the owner sets `agent_allow_clipboard_read: true` on the Mac (default `false`; read-only through the API)**; returned text is capped at 16384 characters |
| `bookcast_input` | No | **Yes (Opt-In)** | Inject `move`, `click`, `mouse_down`, `mouse_up`, `scroll`, `key`, `combo`, `text` via `CGEvent` — **disabled unless the owner sets `agent_allow_input: true` on the Mac (default `false`; read-only through the API)**; `confirm: true` is a per-call acknowledgement |
| `bookcast_config` | No | **Yes** | `get` (tokens redacted) or `set` host display name (at most 64 characters) and default codec/fps/bitrate in `~/.config/bookcast/config.json`. Read-only keys (`agent_allow_input`, `agent_allow_clipboard_read`, `agent_mcp_enabled`, `agent_remote_token`, `displayplacer_path`, `displayplacer_allow_user_writable`) are rejected with `read_only_config_key` (HTTP `403`) |
| `bookcast_diagnostics` | Yes | No | Verify Screen Recording & Accessibility TCC trust, VideoToolbox H.264/HEVC hardware support, `CGVirtualDisplay`, `displayplacer`, and `tailscale serve` |

MCP clients that run tools marked non-destructive without asking will still ask before the four tools above that change the Mac's state or overwrite data.

**Untrusted text in results.** Some results carry text that comes from the Mac rather than from BookCast: clipboard contents, host and display names, and `displayplacer` / `tailscale` output. Such results list those top-level fields under `untrusted_fields` (for example `["text"]` for `bookcast_clipboard`), and MCP results add a second text item saying they are data, not instructions. The first content item is always the JSON result. Display names are capped at 128 characters and helper output at 2000.

**Audit log.** Every tool call (MCP and REST) writes one line with the tool name, `action`, and outcome, never argument values: `BookCast.app` logs to the unified log (`log stream --predicate 'subsystem == "dev.bookcast.app" AND category == "agent-audit"'`), and `bookcast_mcp.py` writes `[bookcast-audit] ...` lines to stderr.

### 4 Live Resources (`resources/read`)

- `bookcast://status` — Full unified state JSON
- `bookcast://displays` — Active macOS displays, virtual display state, and `displayplacer` presets
- `bookcast://encoder` — Active `ScreenCaptureKit` + `VideoToolbox` stream & encoder config
- `bookcast://config` — Current `~/.config/bookcast/config.json` *(all tokens strictly redacted)*

### 3 Built-In Prompts (`prompts/get`)

- `prepare-mobile-session` (`profile`: optional `"phone"` | `"16:9"`) — Wake Mac, enable 120Hz HiDPI virtual display, configure HEVC + Sharp Text 2x, keep awake
- `privacy-clamshell-mode` — Engage Privacy Curtain + Keep Awake + Virtual Display for away-from-desk / clamshell streaming
- `diagnose-stream-quality` — Audit TCC permissions, VideoToolbox hardware codec support, displays, `displayplacer`, and Tailscale Serve

---

## Local REST API v1 & Live SSE

All capabilities are also exposed over standard JSON HTTP on `http://127.0.0.1:18790`:

- **GET:** `/.well-known/agent.json`, `/openapi.json`, `/api/v1/status`, `/api/v1/displays`, `/api/v1/encoder`, `/api/v1/config`, `/api/v1/diagnostics`, `/api/v1/events` (`text/event-stream`)
- **POST:** `/api/v1/tool/<tool_name>`, `/api/v1/stream`, `/api/v1/virtual-display`, `/api/v1/display-preset`, `/api/v1/privacy-curtain`, `/api/v1/awake`, `/api/v1/clipboard`, `/api/v1/input`, `/api/v1/config`

```bash
AUTH="Authorization: Bearer $(cat ~/.config/bookcast/agent-token)"

# Unified status snapshot
curl -s -H "$AUTH" http://127.0.0.1:18790/api/v1/status

# Enable 20:9 120Hz HiDPI virtual display + Privacy Curtain
curl -s -X POST http://127.0.0.1:18790/api/v1/virtual-display \
  -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"action":"enable","profile":"phone"}'

curl -s -X POST http://127.0.0.1:18790/api/v1/privacy-curtain \
  -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"action":"enable"}'

# Stream real-time state updates via SSE
curl -N -H "$AUTH" http://127.0.0.1:18790/api/v1/events
```

---

## Safety & Security Guardrails

- **Loopback-Only Listener, Bearer Always:** Binds strictly to `127.0.0.1:18790`. Every agent request requires a constant-time-checked `Authorization: Bearer <agent token>`, whether it arrives directly over loopback or through a reverse proxy; missing or wrong tokens get `401` (`bearer_token_required` / `invalid_bearer_token`). Only `GET /health` is public and it returns just `{"ok": true}`. `python3 mcp/bookcast_mcp.py --http` enforces the same rule (same token order: `BOOKCAST_AGENT_TOKEN`, `agent_remote_token`, `~/.config/bookcast/agent-token`; never the PWA token), the same 32-character minimum and the same failed-attempt throttle, and creates `~/.config/bookcast/agent-token` on first start if no credential exists. It binds only loopback addresses: since it speaks plain HTTP, a `--host` such as `0.0.0.0` is refused unless you pass `--allow-remote-bind` *and* set a dedicated `BOOKCAST_AGENT_TOKEN` or `agent_remote_token` (prefer `tailscale serve` in front of `127.0.0.1`). Each connection has a 30-second socket timeout and at most 32 are served at once; malformed requests, arguments or config values get a JSON-RPC or tool error instead of stopping the server.
- **Browser CSRF / DNS-Rebinding Defense:** Any request carrying a browser `Origin:` header is immediately rejected with `403 Forbidden` (`browser_origin_forbidden`), as is any request a web page initiated (`Sec-Fetch-Site` other than `none`, `browser_fetch_forbidden`). The `Host` header must be `127.0.0.1`, `localhost`, `[::1]`, or match `agent_allowed_hosts` (default `["*.ts.net"]`, env `BOOKCAST_AGENT_ALLOWED_HOSTS`), otherwise `403` (`host_not_allowed`). All responses carry `Cache-Control: no-store`.
- **Master Kill Switch (`agent_mcp_enabled`):** Set `"agent_mcp_enabled": false` in `~/.config/bookcast/config.json` (or `BOOKCAST_AGENT_MCP_ENABLED=false`) to disable `/mcp`, `/api/v1/*`, `/openapi.json`, and `/.well-known/agent.json` (`503`) from the next request; open `/api/v1/events` streams are closed within 15 seconds. The switch cannot be changed through the API in either direction. It fails closed: a value that is not JSON `true`/`false`, or a `config.json` that cannot be parsed, keeps the agent API off, and settings are then not saved over the file (`config_not_saved`).
- **Opt-In Synthetic Input (`agent_allow_input`):** Disabled by default (`false`). Only the Mac's owner can enable it, by editing `~/.config/bookcast/config.json` (or `BOOKCAST_AGENT_ALLOW_INPUT=true`); `bookcast_config(action="set")` and `POST /api/v1/config` reject the key. `bookcast_input` also needs macOS Accessibility permission and `"confirm": true` on every call. `confirm` is sent by the caller itself, so it guards against accidental calls only and is not a security control.
- **Opt-In Clipboard Reads (`agent_allow_clipboard_read`):** `bookcast_clipboard(action="get")` is refused (`clipboard_read_disabled`, HTTP `403`) unless the owner sets `"agent_allow_clipboard_read": true` in `~/.config/bookcast/config.json` (or `BOOKCAST_AGENT_ALLOW_CLIPBOARD_READ=true`), because whatever was last copied (passwords, keys) would otherwise reach the agent's model provider. Writing the clipboard is not affected.
- **Read-Only Guardrail Settings:** `agent_allow_input`, `agent_allow_clipboard_read`, `agent_mcp_enabled`, and `agent_remote_token` cannot be written through MCP or REST (`read_only_config_key`), so an API caller cannot loosen the controls that restrain it.
- **Fixed Helper Binary & Validated Preset Arguments:** `displayplacer` is launched only from `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, or `/usr/bin`; `displayplacer_path` / `DISPLAYPLACER_BIN` can only select one of those and cannot be set through the API. `bookcast_display_preset` accepts only `displayplacer` display specs (`id:` first, then `res`/`hz`/`color_depth`/`enabled`/`scaling`/`origin`/`degree`/`mode`/`quiet` tokens) on `save`, re-validates stored presets before running them, and rejects inline `args` on `apply` (`inline_args_not_supported`). A `displayplacer` in a user-writable location (such as Homebrew) is not run unless the owner sets `"displayplacer_allow_user_writable": true` in the config file (`displayplacer_untrusted_location`), and the Tailscale CLI is run only from the signed `/Applications/Tailscale.app`, never from `PATH`, Homebrew or `~/.local/bin`.
- **Secret Redaction (Allow-List):** `bookcast://config`, `GET /api/v1/config`, and `bookcast_config` return values only for BookCast's own config keys; `agent_remote_token` and unknown keys are masked as `***REDACTED***`, nested `*token*`, `*secret*`, `*password*`, or `*api_key*` fields are redacted (arrays included), and `config_path` is shown as `~/...`.

## Self-Test

Verify the full MCP JSON-RPC 2.0 handshake, that all 10 tools, 4 resources and 3 prompts are listed (several tools are also called), secret redaction, CSRF 403 rejection, mandatory Bearer auth on loopback, read-only config keys, display preset argument validation, kill switch, and SSE stream in an isolated temporary config directory (zero mutation to your real config):

```bash
python3 mcp/bookcast_mcp.py --self-test
```

The self-test clears every `BOOKCAST_*` variable and the `http(s)_proxy`/`all_proxy`/`no_proxy` settings while it runs (and restores them afterwards), so an exported `BOOKCAST_URL`, token or guardrail override cannot change its result. It exercises the Python server only; BookCast.app's Swift server is covered by `swift test` on macOS.
