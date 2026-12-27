#!/bin/bash
# Builds Binzip.app (and the binzip CLI inside it) into dist/.
# Usage: scripts/build-mac-app.sh [--universal] [--dmg]
#   --dmg also writes dist/Binzip-<version>-macos.dmg with an Applications shortcut.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APPDIR="$ROOT/Apps/macOS"
DIST="$ROOT/dist"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if ! grep -q "\"$VERSION\"" "$ROOT/Sources/BinzipEngine/Support/Version.swift"; then
  echo "VERSION ($VERSION) does not match BinzipVersion.string in Sources/BinzipEngine/Support/Version.swift" >&2
  exit 1
fi
ARCHES=("$(uname -m)")
for a in "$@"; do
  case "$a" in
    --universal) ARCHES=(arm64 x86_64) ;;
  esac
done

# Build each slice separately. SwiftPM's multi-architecture Xcode backend
# can assign the same output paths to the app and its package dependencies.
MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APPDIR/Resources/Info.plist")"
APP_SLICES=()
CLI_SLICES=()
for arch in "${ARCHES[@]}"; do
  echo "==> Building Binzip $VERSION ($arch)"
  args=(-c release --triple "$arch-apple-macosx$MINIMUM")
  swift build --package-path "$APPDIR" "${args[@]}" --product BinzipDesktop
  BIN="$(swift build --package-path "$APPDIR" "${args[@]}" --show-bin-path)"
  swift build --package-path "$ROOT" "${args[@]}" --product binzip
  CLIBIN="$(swift build --package-path "$ROOT" "${args[@]}" --show-bin-path)"
  APP_SLICES+=("$BIN/BinzipDesktop")
  CLI_SLICES+=("$CLIBIN/binzip")
done

APP="$DIST/Binzip.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
# Keep Binzip and binzip in separate directories on case-insensitive disks.
if [[ ${#ARCHES[@]} == 2 ]]; then
  xcrun lipo -create "${APP_SLICES[@]}" -output "$APP/Contents/MacOS/Binzip"
  xcrun lipo -create "${CLI_SLICES[@]}" -output "$APP/Contents/Helpers/binzip"
else
  cp "${APP_SLICES[0]}" "$APP/Contents/MacOS/Binzip"
  cp "${CLI_SLICES[0]}" "$APP/Contents/Helpers/binzip"
fi
chmod +x "$APP/Contents/MacOS/Binzip" "$APP/Contents/Helpers/binzip"
cp "$APPDIR/Resources/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
for lproj in "$APPDIR"/Resources/*.lproj; do cp -R "$lproj" "$APP/Contents/Resources/"; done

echo "==> Icons"
# Rendered from the shared SVG sources with python3 assets/icons/render.py.
cp "$ROOT/assets/icons/icns/Binzip.icns" "$ROOT/assets/icons/icns/Archive.icns" "$APP/Contents/Resources/"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/"

echo "==> Signing (ad hoc)"
codesign --force --deep --sign - "$APP" >/dev/null

if [[ " $* " == *" --dmg "* ]]; then
  echo "==> DMG"
  DMG="$DIST/Binzip-$VERSION-macos.dmg"
  STAGE="$(mktemp -d)"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  rm -f "$DMG"
  hdiutil create -volname "Binzip $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
  echo "Built $DMG"
fi
echo "Built $APP"
