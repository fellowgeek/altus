#!/bin/sh
# Package the native build and resolve its shared-library dependencies on the
# build distribution. Run from an Ubuntu or Debian checkout with dpkg-dev.
set -eu
cd "$(dirname "$0")/.."
project=$(pwd)
cargo build --release --locked
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
arch=$(dpkg --print-architecture)
package="$work/package"
install -Dm755 target/release/altus-sync "$package/usr/bin/altus-sync"
install -Dm644 packaging/org.altus.Sync.desktop "$package/usr/share/applications/org.altus.Sync.desktop"
# Install the original Mac artwork at its native resolutions. GNOME and KDE
# resolve the desktop entry's application ID through the hicolor fallback.
artwork=../macos/Altus/Assets.xcassets/AppIcon.appiconset
for size in 16 32 64 128 256 512; do
    install -Dm644 "$artwork/icon-$size.png" \
        "$package/usr/share/icons/hicolor/${size}x${size}/apps/org.altus.Sync.png"
done
install -Dm644 ../../LICENSE "$package/usr/share/doc/altus-sync/copyright"
mkdir -p "$work/debian" "$package/DEBIAN" dist
touch "$work/debian/control"
depends=$(cd "$work" && dpkg-shlibdeps -O -e"$package/usr/bin/altus-sync")
cat > "$package/DEBIAN/control" <<CONTROL
Package: altus-sync
Version: $version
Section: net
Priority: optional
Architecture: $arch
Maintainer: Altus contributors
Depends: ${depends#shlibs:Depends=}, ca-certificates
Recommends: gnome-keyring | kwalletmanager
Description: Native Altus desktop folder synchronization
 Keeps a local folder synchronized with a shared Altus library over HTTPS.
CONTROL
dpkg-deb --root-owner-group --build "$package" "$project/dist/altus-sync_${version}_${arch}.deb"
