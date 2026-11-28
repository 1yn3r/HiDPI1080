#!/bin/sh
set -eu
cd "$(dirname "$0")"
app="${APP_OUTPUT:-$HOME/Applications/HiDPI 1080.app}"
identity="${SIGN_IDENTITY:--}"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/hidpi-build.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/HiDPI 1080.app"
resources="$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/MacOS" "$resources" "$scratch/ddc" "$scratch/AppIcon.iconset"
cp Info.plist "$bundle/Contents/Info.plist"
cp README.md "$resources/README.md"

export MACOSX_DEPLOYMENT_TARGET=14.0
xcrun clang -arch arm64 -O2 -fobjc-arc -Wall -Wextra -Werror \
    -framework AppKit -framework QuartzCore -framework CoreGraphics -framework Carbon \
    -framework IOKit -framework UniformTypeIdentifiers -framework Security \
    main.m DisplayLab.m DDCPanel.m EnergyPolicy.m ProfileTransfer.m SignedUpdate.m \
    -o "$bundle/Contents/MacOS/HiDPI1080"
xcrun swift make-icon.swift "$scratch/AppIcon.iconset"
iconutil -c icns "$scratch/AppIcon.iconset" -o "$resources/AppIcon.icns"

cache="$HOME/Library/Caches/local.lyner.hidpi1080"
pin=9d75fb6c407ac60dc77a9e32c43d60fd0e6d1612
digest=b2c89e18b01ede37d582d2bb7c838737c97bc076c09753252fd6a7508d8fd02b
archive="$cache/m1ddc-$pin.tar.gz"
if [ ! -f "$archive" ]; then
    mkdir -p "$cache"
    curl -fsSL --max-time 45 "https://codeload.github.com/waydabber/m1ddc/tar.gz/$pin" -o "$scratch/m1ddc.tar.gz"
    printf '%s  %s\n' "$digest" "$scratch/m1ddc.tar.gz" | shasum -a 256 -c -
    mv "$scratch/m1ddc.tar.gz" "$archive"
fi
printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c -
tar -xzf "$archive" -C "$scratch/ddc" --strip-components 1
make -s -C "$scratch/ddc" CC="xcrun clang -arch arm64"
cp "$scratch/ddc/LICENSE" "$resources/m1ddc-LICENSE.txt"
cp "$scratch/ddc/m1ddc" "$bundle/Contents/MacOS/m1ddc"

sign() {
    if [ "$identity" = "-" ]; then
        codesign --force --sign - "$1"
    else
        codesign --force --options runtime --timestamp --sign "$identity" "$1"
    fi
}
sign "$bundle/Contents/MacOS/m1ddc"
sign "$bundle"
codesign --verify --deep --strict "$bundle"
mkdir -p "$(dirname "$app")"
if [ -e "$app" ]; then
    existing=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")
    [ "$existing" = "local.lyner.hidpi1080" ] || exit 1
    mv "$app" "$scratch/previous.app"
    if ! mv "$bundle" "$app"; then
        mv "$scratch/previous.app" "$app"
        exit 1
    fi
else
    mv "$bundle" "$app"
fi
