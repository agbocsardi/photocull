#!/usr/bin/env bash
# Build PhotoCull.app — a real macOS app bundle assembled from the SwiftPM product.
# Usage: scripts/build-app.sh [debug|release]
# Optional env: UNIVERSAL=1 builds arm64+x86_64 (needs Xcode); VERSION=1.2.3 stamps Info.plist.
set -euo pipefail

CONF="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# image-core's staticlib must exist before SwiftPM links it, and a universal
# app needs a universal library. A cargo no-op when it is already current.
echo "==> scripts/build-image-core.sh"
UNIVERSAL="${UNIVERSAL:-0}" "$ROOT/scripts/build-image-core.sh"

# Universal builds compile each arch separately and lipo them together.
# Passing two --arch flags makes SwiftPM silently switch to its other build
# backend, which stamps the binary with the macOS 14 SDK: macOS then draws the
# app in the old pre-Liquid Glass style.
ARCHS=("")
if [ "${UNIVERSAL:-0}" = 1 ]; then ARCHS=(arm64 x86_64); fi
BINS=()
for ARCH in "${ARCHS[@]}"; do
  FLAGS=(--build-system native -c "$CONF")
  if [ -n "$ARCH" ]; then FLAGS+=(--arch "$ARCH"); fi
  echo "==> swift build ${FLAGS[*]} --product PhotoCull"
  swift build "${FLAGS[@]}" --product PhotoCull
  BINS+=("$(swift build "${FLAGS[@]}" --show-bin-path)/PhotoCull")
done

APP="$ROOT/dist/PhotoCull.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "${BINS[@]}" -output "$APP/Contents/MacOS/PhotoCull"
cp "$ROOT/resources/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/PhotoCull"
if [ -n "${VERSION:-}" ]; then
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-$VERSION}" "$APP/Contents/Info.plist"
fi

# App icon (build it first with scripts/build-icon.sh)
if [ -f "$ROOT/resources/PhotoCull.icns" ]; then
  cp "$ROOT/resources/PhotoCull.icns" "$APP/Contents/Resources/PhotoCull.icns"
else
  echo "note: resources/PhotoCull.icns missing — run scripts/build-icon.sh"
fi
if [ -f "$ROOT/resources/PhotoCullMenuBar.png" ]; then
  cp "$ROOT/resources/PhotoCullMenuBar.png" "$APP/Contents/Resources/PhotoCullMenuBar.png"
else
  echo "note: resources/PhotoCullMenuBar.png missing — run scripts/build-icon.sh"
fi

# Phone web app (pwa/): served by the embedded API, no rebuild of the binary needed.
if [ -d "$ROOT/pwa" ]; then
  rm -rf "$APP/Contents/Resources/pwa"
  cp -R "$ROOT/pwa" "$APP/Contents/Resources/pwa"
else
  echo "note: pwa/ missing — the app will serve the phone API only, without the web app"
fi

# Ad-hoc signature so macOS treats it as a normal app.
codesign --force --sign - "$APP" >/dev/null 2>&1 || echo "note: ad-hoc codesign skipped"

echo "==> built $APP"
