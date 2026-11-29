#!/bin/bash
# Build SofMicBar.app with the Command Line Tools (no Xcode). Output: build/SofMicBar.app
# The app is assembled in a temporary bundle and checked (plist, x86_64, signature); only then it
# replaces build/SofMicBar.app, so a failed build keeps the last good app.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "error: $*" >&2; exit 1; }

MIN_OS=13.0		# keep in sync with LSMinimumSystemVersion in Info.plist
for t in swiftc codesign plutil file; do command -v "$t" >/dev/null 2>&1 || die "$t not found (xcode-select --install)"; done
for f in main.swift Info.plist AppIcon.icns; do [ -f "$f" ] || die "$f missing"; done
plutil -lint Info.plist >/dev/null || die "Info.plist does not lint"
plmin=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" Info.plist 2>/dev/null || true)
[ "$plmin" = "$MIN_OS" ] || die "Info.plist LSMinimumSystemVersion ($plmin) != build target $MIN_OS"

mkdir -p build
W="build/.work.$$"
trap 'rm -rf "$W"' EXIT
APP="$W/SofMicBar.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target "x86_64-apple-macos$MIN_OS" -framework AppKit -framework IOKit -o "$APP/Contents/MacOS/SofMicBar" main.swift
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
file -b "$APP/Contents/MacOS/SofMicBar" | grep -q 'Mach-O 64-bit executable x86_64' || die "not an x86_64 executable"
codesign -s - --force "$APP"
codesign -v "$APP" || die "signature does not verify"

rm -rf "$W/old.app"
[ ! -e build/SofMicBar.app ] || mv build/SofMicBar.app "$W/old.app"
mv "$APP" build/SofMicBar.app
echo "OK: $(pwd)/build/SofMicBar.app"
