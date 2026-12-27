#!/bin/bash
# Builds and installs Binzip for Linux (GTK 4 app + binzip CLI) with desktop integration.
#
#   scripts/install-linux.sh                 install for the current user (~/.local)
#   sudo scripts/install-linux.sh --system   install for everyone (/usr/local)
#   scripts/install-linux.sh --stage DIR     install into DIR/usr (used to build .deb packages)
#
# Requirements: Swift 6 and GTK 4 development files; see Apps/Linux/BUILDING.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="$HOME/.local"
STAGE=""
case "${1:-}" in
  --system) PREFIX=/usr/local ;;
  --stage)
    if [ "$#" -ne 2 ] || [ -z "$2" ]; then
      echo "Usage: $0 [--system | --stage DIR]" >&2; exit 1
    fi
    STAGE="$2"; PREFIX="$STAGE/usr" ;;
  "") ;;
  *) echo "Usage: $0 [--system | --stage DIR]" >&2; exit 1 ;;
esac
# DESTDIR staging must never leak into desktop launchers installed by a package.
EXEC_PREFIX="$PREFIX"
if [ -n "$STAGE" ]; then EXEC_PREFIX=/usr; fi
GUI_EXECUTABLE="$EXEC_PREFIX/bin/binzip-gtk"
source "$ROOT/scripts/linux-desktop-integration.sh"
binzip_desktop_exec_path "$GUI_EXECUTABLE" >/dev/null
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if ! grep -q "\"$VERSION\"" "$ROOT/Sources/BinzipEngine/Support/Version.swift"; then
  echo "VERSION ($VERSION) does not match BinzipVersion.string in Sources/BinzipEngine/Support/Version.swift" >&2
  exit 1
fi

CLI_ARGS=(--package-path "$ROOT" -c release)
GUI_ARGS=(--package-path "$ROOT/Apps/Linux" -c release)
if [ "${BINZIP_BUNDLED_RUNTIME:-}" = 1 ]; then
  # Set by scripts/build-linux-deb.sh: the binaries look for the Swift runtime only in
  # ../lib/binzip next to them, not in a toolchain or through the system-wide library cache.
  RUNTIME=(-Xswiftc -no-toolchain-stdlib-rpath -Xlinker -rpath -Xlinker '$ORIGIN/../lib/binzip')
  CLI_ARGS+=(--scratch-path "$ROOT/.build/bundled" "${RUNTIME[@]}")
  GUI_ARGS+=(--scratch-path "$ROOT/Apps/Linux/.build/bundled" "${RUNTIME[@]}")
fi

echo "==> Building $VERSION"
swift build "${CLI_ARGS[@]}" --product binzip
swift build "${GUI_ARGS[@]}"
CLI="$(swift build "${CLI_ARGS[@]}" --show-bin-path)/binzip"
GUI="$(swift build "${GUI_ARGS[@]}" --show-bin-path)/binzip-gtk"

echo "==> Installing to $PREFIX"
install -Dm755 "$CLI" "$PREFIX/bin/binzip"
install -Dm755 "$GUI" "$PREFIX/bin/binzip-gtk"
DATA="$ROOT/Apps/Linux/data"
ICONS="$ROOT/assets/icons"
binzip_install_desktop "$DATA/io.github.binzip.Binzip.desktop" "$PREFIX/share/applications/io.github.binzip.Binzip.desktop" "$GUI_EXECUTABLE"
install -Dm644 "$DATA/binzip-mime.xml" "$PREFIX/share/mime/packages/binzip.xml"
binzip_install_desktop "$DATA/binzip.servicemenu.desktop" "$PREFIX/share/kio/servicemenus/binzip.desktop" "$GUI_EXECUTABLE"
binzip_install_desktop "$DATA/binzip-compress.servicemenu.desktop" "$PREFIX/share/kio/servicemenus/binzip-compress.desktop" "$GUI_EXECUTABLE"
# App icon (hicolor theme) and the colored toolbar icons, all rendered from assets/icons/svg.
for dir in "$ICONS"/linux/hicolor/*/apps; do
  size="$(basename "$(dirname "$dir")")"
  install -Dm644 "$dir/io.github.binzip.Binzip.png" "$PREFIX/share/icons/hicolor/$size/apps/io.github.binzip.Binzip.png"
done
for f in "$ICONS"/png/*-24.png "$ICONS"/png/*-48.png "$ICONS"/png/*-96.png; do
  install -Dm644 "$f" "$PREFIX/share/binzip/icons/$(basename "$f")"
done

# Nautilus (GNOME Files) right-click scripts for the current user
if [ -z "$STAGE" ] && [ "$PREFIX" = "$HOME/.local" ]; then
  NS="$HOME/.local/share/nautilus/scripts"
  mkdir -p "$NS"
  script() { binzip_install_nautilus_script "$NS/$1" "$GUI_EXECUTABLE" "$2"; }
  script "Binzip - 여기에 풀기" --extract-smart
  script "Binzip - 다른 폴더에 풀기" --extract-to
  script "Binzip - ZIP으로 압축" --compress-zip
  script "Binzip - 7Z로 압축" --compress-7z
  script "Binzip - 새로 압축" --compress
fi

if [ -z "$STAGE" ]; then
  update-mime-database "$PREFIX/share/mime" >/dev/null 2>&1 || true
  update-desktop-database "$PREFIX/share/applications" >/dev/null 2>&1 || true
  gtk-update-icon-cache -f -t "$PREFIX/share/icons/hicolor" >/dev/null 2>&1 || true
fi
echo "Installed. Run '$GUI_EXECUTABLE' or open an archive from your file manager."
