#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${BOOKCAST_APP_BUNDLE:-/Applications/BookCast.app}"
BUNDLE_ID="${BOOKCAST_BUNDLE_ID:-dev.bookcast.app}"
SIGN_IDENTITY="${BOOKCAST_SIGN_IDENTITY:--}"
# arm64 by default: `uname -m` reports x86_64 in a Rosetta shell, which would build an Intel binary.
ARCH="${BOOKCAST_ARCH:-arm64}"
LAUNCHD_LABEL="${BOOKCAST_LAUNCHD_LABEL:-dev.bookcast.app}"
BUILD_DIR="${ROOT_DIR}/.build"
OUT_BIN="${BUILD_DIR}/BookCast"

mkdir -p "$BUILD_DIR"

if [[ "${BOOKCAST_USE_SWIFTPM:-0}" == "1" ]]; then
  # Opt-in: build through Package.swift (the same package `swift test` uses).
  echo "==> 1. Building native ${ARCH} BookCast binary with SwiftPM (${BUNDLE_ID})..."
  swift build -c release --arch "$ARCH" --package-path "$ROOT_DIR"
  SPM_BIN_DIR="$(swift build -c release --arch "$ARCH" --package-path "$ROOT_DIR" --show-bin-path)"
  cp "${SPM_BIN_DIR}/BookCast" "$OUT_BIN"
else
  # Default: one swiftc call over every file in Sources/ (the same set Package.swift builds),
  # so a new source file needs no change here.
  SDK_PATH="$(xcrun --show-sdk-path)"
  SOURCES=("${ROOT_DIR}"/Sources/*.swift)
  echo "==> 1. Compiling native ${ARCH} BookCast binary (${BUNDLE_ID}, ${#SOURCES[@]} source files)..."
  swiftc -O -whole-module-optimization \
    -target "${ARCH}-apple-macosx14.0" \
    -sdk "$SDK_PATH" \
    -framework AppKit \
    -framework ApplicationServices \
    -framework CoreGraphics \
    -framework CoreMedia \
    -framework CryptoKit \
    -framework Foundation \
    -framework Network \
    -framework ScreenCaptureKit \
    -framework Security \
    -framework VideoToolbox \
    "${SOURCES[@]}" \
    -o "$OUT_BIN"
fi

if [[ "${BOOKCAST_SKIP_INSTALL:-0}" == "1" ]]; then
  echo "==> Built binary at ${OUT_BIN} (BOOKCAST_SKIP_INSTALL=1)"
  ls -lh "$OUT_BIN"
  exit 0
fi

if [[ "$APP_BUNDLE" != *.app ]]; then
  echo "ERROR: BOOKCAST_APP_BUNDLE must name a .app bundle (got: ${APP_BUNDLE})" >&2
  exit 1
fi

# The bundle is assembled, signed and verified in a staging folder next to the destination, then
# swapped in with a rename. Nothing writes into the installed bundle while BookCast may be running
# from it, and a failed build leaves the old app in place.
APP_PARENT="$(dirname "$APP_BUNDLE")"
mkdir -p "$APP_PARENT"
STAGE_DIR="$(mktemp -d "${APP_PARENT}/.BookCast-stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="${STAGE_DIR}/$(basename "$APP_BUNDLE")"

echo "==> 2. Packaging & signing ${STAGE_APP}..."
mkdir -p "${STAGE_APP}/Contents/MacOS" "${STAGE_APP}/Contents/Resources"
cp "$OUT_BIN" "${STAGE_APP}/Contents/MacOS/BookCast"
chmod +x "${STAGE_APP}/Contents/MacOS/BookCast"
cp -R "${ROOT_DIR}/Resources/." "${STAGE_APP}/Contents/Resources/"
# The stdio MCP proxy, so `BookCast --mcp-config stdio` can print a path that exists after install.
# Not served over HTTP: only the PWA files have routes.
mkdir -p "${STAGE_APP}/Contents/Resources/mcp"
cp "${ROOT_DIR}/mcp/bookcast_mcp.py" "${STAGE_APP}/Contents/Resources/mcp/bookcast_mcp.py"

sed "s|<string>dev.bookcast.app</string>|<string>${BUNDLE_ID}</string>|g" \
  "${ROOT_DIR}/macos/Info.plist" > "${STAGE_APP}/Contents/Info.plist"

# Hardened runtime (--options runtime): macOS then ignores DYLD_* variables and refuses
# unsigned code in the process, so same-user software cannot inject a library into BookCast
# and borrow its Screen Recording and Accessibility grants. The bundle holds a single
# executable and no nested code, so --deep is not needed. No entitlements are required:
# ScreenCaptureKit, CGEvent and the TCC prompts work under the hardened runtime as is.
# Set BOOKCAST_SIGN_IDENTITY to a Developer ID or self-signed code-signing certificate to sign
# with a stable identity (TCC grants then survive rebuilds); the default "-" is an ad-hoc
# signature, whose identity changes with every build.
codesign --force --options runtime --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$STAGE_APP"

echo "==> 3. Verifying ${STAGE_APP}..."
codesign --verify --strict --verbose=2 "$STAGE_APP"
SIGN_INFO="$(codesign --display --verbose=2 "$STAGE_APP" 2>&1)"
if ! grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(([a-z-]+,)*runtime(,[a-z-]+)*\)' <<<"$SIGN_INFO"; then
  echo "ERROR: ${STAGE_APP} is not signed with the hardened runtime" >&2
  echo "$SIGN_INFO" >&2
  exit 1
fi
if ! grep -Fxq "Identifier=${BUNDLE_ID}" <<<"$SIGN_INFO"; then
  echo "ERROR: ${STAGE_APP} is not signed with identifier ${BUNDLE_ID}" >&2
  exit 1
fi
for f in index.html app.js app.css stream-core.js manifest.webmanifest mcp/bookcast_mcp.py; do
  if [[ ! -f "${STAGE_APP}/Contents/Resources/${f}" ]]; then
    echo "ERROR: ${STAGE_APP} is missing Resources/${f}" >&2
    exit 1
  fi
done

echo "==> 4. Installing ${APP_BUNDLE}..."
# Stop the LaunchAgent first: with KeepAlive, launchd would start the old binary again as soon as
# pkill stopped it. It is loaded again after the swap. An agent loaded from somewhere other than
# the usual plist path cannot be reloaded here, so it is restarted with kickstart instead.
LAUNCHD_TARGET="gui/$(id -u)/${LAUNCHD_LABEL}"
AGENT_PLIST="${HOME}/Library/LaunchAgents/${LAUNCHD_LABEL}.plist"
AGENT_ACTION=""
if launchctl print "$LAUNCHD_TARGET" >/dev/null 2>&1; then
  if [[ -f "$AGENT_PLIST" ]]; then
    launchctl bootout "$LAUNCHD_TARGET" 2>/dev/null || true
    AGENT_ACTION="bootstrap"
  else
    AGENT_ACTION="kickstart"
  fi
fi
# Copies started with `open` (and a dev binary) are not managed by launchd.
pkill -x BookCast 2>/dev/null || true
for _ in $(seq 1 50); do
  pgrep -x BookCast >/dev/null 2>&1 || break
  sleep 0.1
done
if pgrep -x BookCast >/dev/null 2>&1; then
  echo "WARNING: a BookCast process is still running; it keeps the old code until it restarts" >&2
fi

rm -rf "$APP_BUNDLE"
mv "$STAGE_APP" "$APP_BUNDLE"
codesign --verify --strict "$APP_BUNDLE"

case "$AGENT_ACTION" in
  bootstrap)
    echo "==> Reloading LaunchAgent ${LAUNCHD_LABEL}..."
    # launchd may still be tearing down the booted-out job; retry briefly before giving up.
    for attempt in 1 2 3 4 5; do
      launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST" && break
      if [[ "$attempt" == 5 ]]; then
        echo "ERROR: could not reload the LaunchAgent; run: launchctl bootstrap gui/\$(id -u) ${AGENT_PLIST}" >&2
        exit 1
      fi
      sleep 1
    done
    ;;
  kickstart)
    echo "==> Restarting LaunchAgent ${LAUNCHD_LABEL}..."
    launchctl kickstart -k "$LAUNCHD_TARGET"
    ;;
esac
ls -lh "${APP_BUNDLE}/Contents/MacOS/BookCast"
if [[ -n "$AGENT_ACTION" ]]; then
  echo "==> Done! The LaunchAgent is running the new build."
else
  echo "==> Done! Launch via: open ${APP_BUNDLE} (or install macos/launchagents/dev.bookcast.app.plist)"
fi
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "NOTE: ad-hoc signature. macOS treats each build as a new app: re-enable Screen Recording and"
  echo "      Accessibility (remove BookCast from the Accessibility list and add it again). Set"
  echo "      BOOKCAST_SIGN_IDENTITY to a code-signing certificate to keep the grants across builds."
fi
