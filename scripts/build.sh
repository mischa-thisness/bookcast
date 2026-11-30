#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${BOOKCAST_APP_BUNDLE:-/Applications/BookCast.app}"
BUNDLE_ID="${BOOKCAST_BUNDLE_ID:-dev.bookcast.app}"
SIGN_IDENTITY="${BOOKCAST_SIGN_IDENTITY:--}"
ARCH="${BOOKCAST_ARCH:-$(uname -m)}"
SDK_PATH="$(xcrun --show-sdk-path)"
BUILD_DIR="${ROOT_DIR}/.build"
OUT_BIN="${BUILD_DIR}/BookCast"

mkdir -p "$BUILD_DIR"

echo "==> 1. Compiling native ${ARCH} BookCast binary (${BUNDLE_ID})..."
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
  "${ROOT_DIR}/Sources/BookCastConfig.swift" \
  "${ROOT_DIR}/Sources/VirtualDisplayManager.swift" \
  "${ROOT_DIR}/Sources/CaptureEngine.swift" \
  "${ROOT_DIR}/Sources/InputAndSystem.swift" \
  "${ROOT_DIR}/Sources/BookCastAgentServer.swift" \
  "${ROOT_DIR}/Sources/WebSocketServer.swift" \
  "${ROOT_DIR}/Sources/main.swift" \
  -o "$OUT_BIN"

if [[ "${BOOKCAST_SKIP_INSTALL:-0}" == "1" ]]; then
  echo "==> Built binary at ${OUT_BIN} (BOOKCAST_SKIP_INSTALL=1)"
  ls -lh "$OUT_BIN"
  exit 0
fi

echo "==> 2. Packaging & signing ${APP_BUNDLE}..."
pkill -x BookCast 2>/dev/null || true
sleep 0.3

mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "$OUT_BIN" "${APP_BUNDLE}/Contents/MacOS/BookCast"
chmod +x "${APP_BUNDLE}/Contents/MacOS/BookCast"
cp -R "${ROOT_DIR}/Resources/." "${APP_BUNDLE}/Contents/Resources/"

sed "s|<string>dev.bookcast.app</string>|<string>${BUNDLE_ID}</string>|g" \
  "${ROOT_DIR}/macos/Info.plist" > "${APP_BUNDLE}/Contents/Info.plist"

codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
ls -lh "${APP_BUNDLE}/Contents/MacOS/BookCast"
echo "==> Done! Launch via: open ${APP_BUNDLE} (or install macos/launchagents/dev.bookcast.app.plist)"
