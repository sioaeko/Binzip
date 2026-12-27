#!/bin/bash
# Builds dist/binzip_<version>_<arch>.deb: the GTK 4 app, the binzip CLI, desktop integration
# and the Swift runtime libraries the binaries need. The runtime goes to /usr/lib/binzip and
# only Binzip's own binaries look there (their RUNPATH is $ORIGIN/../lib/binzip), so it never
# shadows libraries such as libdispatch for other programs.
# Usage (Debian/Ubuntu with a Swift 6 toolchain and libgtk-4-dev, pkg-config, dpkg-dev):
#   bash scripts/build-linux-deb.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
ARCH="$(dpkg --print-architecture)"
STAGE="$ROOT/dist/deb"
rm -rf "$STAGE"
BINZIP_BUNDLED_RUNTIME=1 bash "$ROOT/scripts/install-linux.sh" --stage "$STAGE"
install -Dm644 "$ROOT/LICENSE" "$STAGE/usr/share/doc/binzip/copyright"
install -Dm644 "$ROOT/THIRD_PARTY_NOTICES.md" "$STAGE/usr/share/doc/binzip/THIRD_PARTY_NOTICES.md"

echo "==> Swift runtime"
# The toolchain's runtime folder: <prefix>/lib/swift/linux next to <prefix>/bin/swift.
SWIFT_LIBS="$(dirname "$(dirname "$(readlink -f "$(command -v swift)")")")/lib/swift/linux"
mkdir -p "$STAGE/usr/lib/binzip"
LD_LIBRARY_PATH="$SWIFT_LIBS" ldd "$STAGE/usr/bin/binzip-gtk" "$STAGE/usr/bin/binzip" \
  | awk '$3 ~ /swift/ {print $3}' | sort -u | while read -r lib; do cp -L "$lib" "$STAGE/usr/lib/binzip/"; done
if ldd "$STAGE/usr/bin/binzip-gtk" "$STAGE/usr/bin/binzip" | grep -q "not found"; then
  ldd "$STAGE/usr/bin/binzip-gtk" "$STAGE/usr/bin/binzip" | grep "not found" >&2
  echo "Some libraries are missing from usr/lib/binzip" >&2
  exit 1
fi

echo "==> Package"
mkdir -p "$STAGE/DEBIAN"
SIZE="$(du -sk "$STAGE/usr" | cut -f1)"
cat > "$STAGE/DEBIAN/control" <<EOF
Package: binzip
Version: $VERSION
Section: utils
Priority: optional
Architecture: $ARCH
Installed-Size: $SIZE
Depends: libgtk-4-1, libc6
Maintainer: Binzip contributors <noreply@binzip.invalid>
Homepage: https://github.com/sioaeko/Binzip
Description: Archive manager for ZIP, 7Z, RAR, ALZ, EGG and TAR
 Opens, extracts and creates archives. Native GTK 4 app plus the binzip CLI.
EOF
cat > "$STAGE/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
update-mime-database /usr/share/mime >/dev/null 2>&1 || true
update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
EOF
cp "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/postrm"
chmod 755 "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/postrm"
OUT="$ROOT/dist/binzip_${VERSION}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "$STAGE" "$OUT" >/dev/null
echo "Built $OUT"
