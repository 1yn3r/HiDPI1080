#!/bin/sh
set -eu
cd "$(dirname "$0")"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/hidpi-release.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
bundle="$scratch/HiDPI 1080.app"
APP_OUTPUT="$bundle" sh build.sh
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$bundle/Contents/Info.plist")
name="HiDPI1080-$version-arm64"
archive="$scratch/$name.zip"
image="$scratch/$name.dmg"
identity="${SIGN_IDENTITY:--}"
ditto -c -k --keepParent "$bundle" "$archive"
if [ -n "${NOTARY_PROFILE:-}" ]; then
    if [ "$identity" = "-" ]; then
        echo "Notarization requires a Developer ID Application signing identity." >&2
        exit 1
    fi
    xcrun notarytool submit "$archive" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$bundle"
    xcrun stapler validate "$bundle"
    rm "$archive"
    ditto -c -k --keepParent "$bundle" "$archive"
fi

payload="$scratch/dmg"
mkdir "$payload"
ditto "$bundle" "$payload/HiDPI 1080.app"
ln -s /Applications "$payload/Applications"
hdiutil create -srcfolder "$payload" -volname "HiDPI 1080" -fs HFS+ -format UDZO "$image"
if [ "$identity" != "-" ]; then
    codesign --force --sign "$identity" --timestamp "$image"
fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
fi
hdiutil verify "$image"
mkdir -p dist
mv "$archive" "dist/$name.zip"
mv "$image" "dist/$name.dmg"
printf 'Gói phát hành:\n  %s/dist/%s.dmg\n  %s/dist/%s.zip\n' "$PWD" "$name" "$PWD" "$name"
