# Security Policy

## Security Architecture

BookCast is engineered for **zero-cloud, loopback-first, private-tailnet operation**:

- **Loopback-Only Listener by Default:** `BookCastServer` binds strictly to `127.0.0.1:18790` (configurable via `BOOKCAST_PORT`). Remote access from mobile devices is intended exclusively over a private encrypted tunnel such as `tailscale serve --https=8444 http://127.0.0.1:18790`.
- **Constant-Time Token Authentication:** WebSocket (`/ws`), PWA login (`/api/auth` issuing `HttpOnly; SameSite=Strict; Secure` cookie), and authenticated REST routes compare tokens in constant time against `BOOKCAST_TOKEN` or `~/.config/bookcast/token` (`chmod 0600`).
- **Browser CSRF & DNS-Rebinding Protection:** Every AI agent endpoint (`/mcp`, `/openapi.json`, `/.well-known/agent.json`, `/api/v1/*`, `/api/v1/events`) rejects any request carrying a browser `Origin:` header with `403 Forbidden` (`browser_origin_forbidden`) and sets `Cache-Control: no-store`.
- **Bearer Token Required on Every Agent Request:** `/mcp`, `/openapi.json`, `/.well-known/agent.json`, `/api/v1/*`, and `/api/v1/events` require constant-time `Authorization: Bearer <token>` from every caller, including processes on the Mac itself. Loopback is reachable by every local user account and process, so the peer address is never treated as a credential. The accepted token is `agent_remote_token` / `BOOKCAST_AGENT_TOKEN` when configured, otherwise the server token (`BOOKCAST_TOKEN` or `~/.config/bookcast/token`, `chmod 0600`). The only unauthenticated route is `GET /health`, which returns service name and version but no host name.
- **Opt-In Synthetic Input Guardrail:** `bookcast_input` (synthetic `CGEvent` mouse/keyboard injection) is **disabled by default** (`"agent_allow_input": false`) and additionally requires `"confirm": true` on every invocation plus macOS Accessibility TCC trust.
- **Master Kill Switch:** Set `"agent_mcp_enabled": false` in `~/.config/bookcast/config.json` (or `BOOKCAST_AGENT_MCP_ENABLED=false`) to immediately return `503 Service Unavailable` on `/mcp` and `/api/v1/*`.
- **No Caller-Chosen Executables or Arguments:** The only helper the agent API can launch with caller-influenced input is `displayplacer`, resolved from a fixed list of install locations (`/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, `/usr/bin`). `displayplacer_path` and `DISPLAYPLACER_BIN` can only select one of those locations, and `displayplacer_path` is read-only through MCP/REST. Display preset arguments must match the `displayplacer` display-spec grammar when saved and again when applied; `apply` runs saved presets only.
- **Automatic Secret Redaction:** `bookcast://config`, `GET /api/v1/config`, and `bookcast_config(action="get")` automatically redact any key containing `token`, `secret`, `password`, or `api_key`.

## Supported Versions

Security fixes are applied to the latest `main` branch and latest tagged release.

## Reporting a Vulnerability

Please report security issues privately using GitHub Security Advisories on `mischa-thisness/bookcast` rather than opening a public issue. Include reproduction steps, macOS version, and impact assessment. You will receive an acknowledgement promptly.
