#!/bin/bash
# Build the two command line test tools (Command Line Tools only):
#   rec    <device name|list> <seconds> [out.raw]  - record 48 kHz/2 ch/S16 from an input device, print RMS/peak
#   sofctl mute get|0|1  |  sofctl nr get|0..100     - SOF mic mute (CoreAudio) and NR strength (IORegistry)
# Both are built into a temp dir and replace the old pair together, as x86_64 like the kext and the app.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "error: $*" >&2; exit 1; }
MIN_OS=13.0
for t in clang swiftc file; do command -v "$t" >/dev/null 2>&1 || die "$t not found (xcode-select --install)"; done
for f in rec.c sofctl.swift; do [ -f "$f" ] || die "$f missing"; done

W=$(mktemp -d .build.XXXXXX); trap 'rm -rf "$W"' EXIT
clang -O2 -Wall -arch x86_64 -mmacosx-version-min=$MIN_OS -o "$W/rec" rec.c \
  -framework AudioToolbox -framework CoreAudio -framework CoreFoundation
swiftc -O -target "x86_64-apple-macos$MIN_OS" -o "$W/sofctl" sofctl.swift
for b in rec sofctl; do
  file -b "$W/$b" | grep -q 'Mach-O 64-bit executable x86_64' || die "$b is not an x86_64 executable"
done
# publish the pair: the old pair waits in $W/old; if either move fails, both old files come back
mkdir "$W/old"
for b in rec sofctl; do [ ! -e "$b" ] || mv "$b" "$W/old/$b"; done
if mv "$W/rec" rec && mv "$W/sofctl" sofctl; then
  echo "OK: $(pwd)/rec $(pwd)/sofctl"
else
  for b in rec sofctl; do rm -f "$b"; [ ! -e "$W/old/$b" ] || mv "$W/old/$b" "$b"; done
  die "publishing failed; the previous rec/sofctl are back"
fi
