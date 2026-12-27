#!/bin/bash
# Run from a source package on macOS, or after the normal CI build with --verify-only.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo "This verification requires macOS." >&2
  exit 1
fi
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --verify-only ) ]]; then
  echo "Usage: bash scripts/build-and-verify-mac.sh [--verify-only]" >&2
  exit 2
fi
if [[ -z "${BINZIP_7Z:-}" ]]; then
  BINZIP_7Z="$(command -v 7zz || command -v 7z || true)"
fi
if [[ ! -x "$BINZIP_7Z" ]]; then
  echo "Install 7-Zip for independent verification (brew install sevenzip), or set BINZIP_7Z." >&2
  exit 1
fi
export BINZIP_7Z
python3 scripts/check-engine-independence.py
if [[ $# -eq 0 ]]; then
  swift test -c release
  bash scripts/build-mac-app.sh --universal --dmg
fi
swift test --package-path Apps/macOS -c release
version="$(tr -d '[:space:]' < VERSION)"
app=dist/Binzip.app
cli="$app/Contents/Helpers/binzip"
dmg="dist/Binzip-$version-macos.dmg"
minimum="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")"
for bin in "$app/Contents/MacOS/Binzip" "$cli"; do
  # The LLVM lipo shipped with newer Xcode versions accepts one -verify_arch at a time.
  for arch in arm64 x86_64; do
    lipo "$bin" -verify_arch "$arch"
    target="$(xcrun vtool -arch "$arch" -show-build "$bin" | awk '$1 == "minos" { print $2 }')"
    if [[ "$target" != "$minimum" ]]; then
      echo "$bin ($arch) minimum $target disagrees with Info.plist $minimum" >&2
      exit 1
    fi
    echo "$bin ($arch) minimum macOS $target"
  done
  lipo -archs "$bin"
  libraries="$(otool -arch all -L "$bin")"
  if grep -E '(/opt/homebrew/|/usr/local/|/lib(z|archive|lzma|bz2|zstd)\.|/Compression\.framework/)' <<< "$libraries"; then
    echo "Unexpected runtime dependency in $bin" >&2
    exit 1
  fi
done
plutil -lint "$app/Contents/Info.plist"
test -s "$app/Contents/Resources/Archive.icns"
test -s "$app/Contents/Resources/Binzip.icns"
codesign --verify --deep --strict --verbose=2 "$app"
hdiutil verify "$dmg"
(
  mount="$(mktemp -d)"
  trap 'rmdir "$mount"' EXIT
  hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$dmg"
  trap 'hdiutil detach "$mount" && rmdir "$mount"' EXIT
  codesign --verify --deep --strict "$mount/Binzip.app"
  test "$(readlink "$mount/Applications")" = /Applications
  for bin in Contents/MacOS/Binzip Contents/Helpers/binzip; do
    cmp "$app/$bin" "$mount/Binzip.app/$bin"
  done
)
python3 scripts/verify-macos-interop.py --binary "$cli" --require-macos \
  --output dist/macos-interop.json
python3 scripts/verify-archive-boundaries.py --binary "$cli" --output dist/macos-boundaries.json
python3 scripts/verify-zip-extraction.py --binary "$cli" --output dist/macos-zip-extraction.json
shasum -a 256 "$dmg" > "$dmg.sha256"
echo "Verified $dmg"
