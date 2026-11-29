#!/bin/bash
# Build SofMicBar.app with the Command Line Tools (no Xcode). Output: build/SofMicBar.app
# The app is assembled in a temporary bundle and checked (plist, x86_64, signature); only then it
# replaces build/SofMicBar.app, so a failed build keeps the last good app.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "error: $*" >&2; exit 1; }

MIN_OS=13.0		# keep in sync with LSMinimumSystemVersion in Info.plist
for t in swiftc codesign plutil file iconutil; do command -v "$t" >/dev/null 2>&1 || die "$t not found (xcode-select --install)"; done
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
pv() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2>/dev/null || true; }
[ "$(pv CFBundleIdentifier)" = local.voodoohda.sofmicbar ] && [ "$(pv CFBundleExecutable)" = SofMicBar ] &&
  [ "$(pv CFBundlePackageType)" = APPL ] || die "Info.plist: bundle id / executable / package type"
iconutil -c iconset -o "$W/icon-check.iconset" "$APP/Contents/Resources/AppIcon.icns" || die "AppIcon.icns is not readable"
codesign -s - --force "$APP"
codesign -v "$APP" || die "signature does not verify"

# publish: the previous app waits outside the work dir until the new one is in place and verified
OLD="build/.SofMicBar.app.old.$$"
rm -rf "$OLD"
if [ ! -e build/SofMicBar.app ]; then
  for o in build/.SofMicBar.app.old.*; do [ -d "$o" ] && mv "$o" build/SofMicBar.app && break; done	# interrupted earlier publish
fi
[ ! -e build/SofMicBar.app ] || mv build/SofMicBar.app "$OLD"
if mv "$APP" build/SofMicBar.app && codesign -v build/SofMicBar.app; then
  rm -rf "$OLD"
else
  rm -rf build/SofMicBar.app; [ ! -e "$OLD" ] || mv "$OLD" build/SofMicBar.app
  die "publishing failed; the previous app is back"
fi
echo "OK: $(pwd)/build/SofMicBar.app"
