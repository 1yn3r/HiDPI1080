#!/bin/sh
set -eu
cd "$(dirname "$0")"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/hidpi-release.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/HiDPI 1080.app"
APP_OUTPUT="$bundle" sh build.sh
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$bundle/Contents/Info.plist")
archive="$scratch/HiDPI1080-$version-arm64.zip"
ditto -c -k --keepParent "$bundle" "$archive"
if [ -n "${NOTARY_PROFILE:-}" ]; then
    if [ "${SIGN_IDENTITY:--}" = "-" ]; then
        echo "Notarization requires a Developer ID Application signing identity." >&2
        exit 1
    fi
    xcrun notarytool submit "$archive" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$bundle"
    xcrun stapler validate "$bundle"
    rm "$archive"
    ditto -c -k --keepParent "$bundle" "$archive"
fi
mkdir -p dist
mv "$archive" "dist/$(basename "$archive")"
printf 'Gói phát hành: %s/dist/%s\n' "$PWD" "$(basename "$archive")"
