#!/bin/sh
# Package the native build and resolve its shared-library dependencies on the
# build distribution. Run from an Ubuntu or Debian checkout with dpkg-dev.
set -eu
case "${1:-}" in
    "")
        name=altus-sync
        description='Native Altus desktop folder synchronization'
        ;;
    --cli)
        name=altus-sync-cli
        description='Headless Altus folder synchronization'
        ;;
    *)
        printf 'Usage: %s [--cli]\n' "$0" >&2
        exit 2
        ;;
esac
if [ "$#" -gt 1 ]; then
    printf 'Usage: %s [--cli]\n' "$0" >&2
    exit 2
fi
cd "$(dirname "$0")/.."
project=$(pwd)
if [ "$name" = altus-sync-cli ]; then
    cargo build --release --locked --no-default-features --bin "$name"
else
    cargo build --release --locked --bin "$name"
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
arch=$(dpkg --print-architecture)
package="$work/package"
install -Dm755 "${CARGO_TARGET_DIR:-target}/release/$name" "$package/usr/bin/$name"
if [ "$name" = altus-sync ]; then
    install -Dm644 packaging/org.altus.Sync.desktop "$package/usr/share/applications/org.altus.Sync.desktop"
    # GNOME and KDE resolve the desktop entry's ID through the hicolor fallback.
    artwork=../macos/Altus/Assets.xcassets/AppIcon.appiconset
    for size in 16 32 64 128 256 512; do
        install -Dm644 "$artwork/icon-$size.png" \
            "$package/usr/share/icons/hicolor/${size}x${size}/apps/org.altus.Sync.png"
    done
fi
install -Dm644 ../../LICENSE "$package/usr/share/doc/$name/copyright"
mkdir -p "$work/debian" "$package/DEBIAN" dist
touch "$work/debian/control"
depends=$(cd "$work" && dpkg-shlibdeps -O -e"$package/usr/bin/$name")
cat > "$package/DEBIAN/control" <<CONTROL
Package: $name
Version: $version
Section: net
Priority: optional
Architecture: $arch
Maintainer: Altus contributors
Depends: ${depends#shlibs:Depends=}, ca-certificates
CONTROL
if [ "$name" = altus-sync ]; then
    printf '%s\n' 'Recommends: gnome-keyring | kwalletmanager' >> "$package/DEBIAN/control"
fi
cat >> "$package/DEBIAN/control" <<CONTROL
Description: $description
 Keeps a local folder synchronized with a shared Altus library over HTTPS.
CONTROL
dpkg-deb --root-owner-group --build "$package" "$project/dist/${name}_${version}_${arch}.deb"
