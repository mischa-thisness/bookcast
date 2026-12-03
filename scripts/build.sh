#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${BOOKCAST_APP_BUNDLE:-/Applications/BookCast.app}"
BUNDLE_ID="${BOOKCAST_BUNDLE_ID:-dev.bookcast.app}"
SIGN_IDENTITY="${BOOKCAST_SIGN_IDENTITY:--}"
ARCH="${BOOKCAST_ARCH:-$(uname -m)}"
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

echo "==> 2. Packaging & signing ${APP_BUNDLE}..."
pkill -x BookCast 2>/dev/null || true
sleep 0.3

if [[ "$APP_BUNDLE" != *.app ]]; then
  echo "ERROR: BOOKCAST_APP_BUNDLE must name a .app bundle (got: ${APP_BUNDLE})" >&2
  exit 1
fi
# Start from empty Resources so files deleted from the repo do not linger (and get sealed) in the bundle
rm -rf "${APP_BUNDLE}/Contents/Resources"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "$OUT_BIN" "${APP_BUNDLE}/Contents/MacOS/BookCast"
chmod +x "${APP_BUNDLE}/Contents/MacOS/BookCast"
cp -R "${ROOT_DIR}/Resources/." "${APP_BUNDLE}/Contents/Resources/"

sed "s|<string>dev.bookcast.app</string>|<string>${BUNDLE_ID}</string>|g" \
  "${ROOT_DIR}/macos/Info.plist" > "${APP_BUNDLE}/Contents/Info.plist"

# Hardened runtime (--options runtime): macOS then ignores DYLD_* variables and refuses
# unsigned code in the process, so same-user software cannot inject a library into BookCast
# and borrow its Screen Recording and Accessibility grants. The bundle holds a single
# executable and no nested code, so --deep is not needed. No entitlements are required:
# ScreenCaptureKit, CGEvent and the TCC prompts work under the hardened runtime as is.
# Set BOOKCAST_SIGN_IDENTITY to a Developer ID to sign with a stable identity (TCC grants then
# survive rebuilds); the default "-" is an ad-hoc signature.
codesign --force --options runtime --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"

echo "==> 3. Verifying ${APP_BUNDLE}..."
codesign --verify --strict --verbose=2 "$APP_BUNDLE"
SIGN_INFO="$(codesign --display --verbose=2 "$APP_BUNDLE" 2>&1)"
if ! grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(([a-z-]+,)*runtime(,[a-z-]+)*\)' <<<"$SIGN_INFO"; then
  echo "ERROR: ${APP_BUNDLE} is not signed with the hardened runtime" >&2
  echo "$SIGN_INFO" >&2
  exit 1
fi
if ! grep -Fxq "Identifier=${BUNDLE_ID}" <<<"$SIGN_INFO"; then
  echo "ERROR: ${APP_BUNDLE} is not signed with identifier ${BUNDLE_ID}" >&2
  exit 1
fi
for f in index.html app.js app.css stream-core.js manifest.webmanifest; do
  if [[ ! -f "${APP_BUNDLE}/Contents/Resources/${f}" ]]; then
    echo "ERROR: ${APP_BUNDLE} is missing Resources/${f}" >&2
    exit 1
  fi
done
ls -lh "${APP_BUNDLE}/Contents/MacOS/BookCast"
echo "==> Done! Launch via: open ${APP_BUNDLE} (or install macos/launchagents/dev.bookcast.app.plist)"
