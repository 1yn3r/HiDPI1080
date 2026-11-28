# HiDPI 1080 2.0

A menu bar app for Apple silicon Macs running macOS 14 or later. Tested on macOS 27.2.1.
Select your external monitor under **Display Profiles**, choose a resolution and refresh rate, then enable HiDPI.
Available 2× modes, refresh rates, and DDC/CI controls depend on your Mac, monitor, and connection.

The app interface is currently in Vietnamese. Menu names below are translated for reference.

## Features

- **Shortcuts:** Press **⌃⌥⌘H** to compare 1× and 2×. Press **⌃⌥⌘R** to return to 1× and disable automatic restoration.
- **Sharpness Lab:** Check all four screen edges, single-pixel patterns, and small text. Press **M** to toggle the motion test or **Esc** to close the lab. The output value reports the mode macOS selected; use the monitor’s on-screen display (OSD) to verify the physical signal.
- **Monitor Controls (DDC/CI):** The app reads brightness, contrast, volume, and input before allowing changes. Controls that do not respond are disabled. If reads fail, check whether DDC/CI is enabled in the monitor’s OSD and try a direct connection.
- **HiDPI Source Refresh Rate → Automatic:** Uses 60 Hz on battery, when the battery is low, when macOS reports high temperatures, or when Low Power Mode is enabled. Uses 100 Hz on AC power when none of those limits applies.
- **Setup and Profiles:** Import and export JSON profiles. Imported profiles are templates; select **Try Profile** to preview one on the current monitor. Unconfirmed display modes revert automatically.

## Installation

Download the DMG from [Releases](https://github.com/1yn3r/HiDPI1080/releases/latest), open it, and drag **HiDPI 1080.app** into **Applications**.

## Build and Release

- `sh build.sh` builds and installs the app in `~/Applications`.
- `sh release.sh` creates a DMG and a ZIP in `dist/`.

The scripts require the Xcode Command Line Tools and an internet connection the first time they download `m1ddc`. The `m1ddc` helper is MIT-licensed; its copyright notice is included in `Contents/Resources`.

Builds are signed ad hoc by default for local testing. For distribution, use a valid Developer ID Application certificate and a configured `notarytool` profile:

```sh
SIGN_IDENTITY='Developer ID Application: …' NOTARY_PROFILE='…' sh release.sh
```

The app uses private virtual display APIs. Recheck compatibility after major macOS updates.

## Signed Update Verification

In a Developer ID–signed build, **Verify Signed Update** checks that a replacement `.app` has a valid signature, the same bundle identifier and signing team, and a newer build version. After verification, quit the app and replace it manually. This check is unavailable in ad hoc–signed builds.
