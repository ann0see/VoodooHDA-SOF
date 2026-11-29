#!/bin/bash
# Regenerate AppIcon.icns from docs/logo.svg (needs only the Command Line Tools).
# Rendered and checked in a temp dir; AppIcon.icns is replaced only by a complete, readable icns.
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "error: $*" >&2; exit 1; }
SVG=../../docs/logo.svg
for t in swiftc iconutil sips; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done
[ -f "$SVG" ] && [ -f render-svg.swift ] || die "logo.svg or render-svg.swift missing"

T=$(mktemp -d); NEWICNS=""
trap 'rm -rf "$T"; [ -z "$NEWICNS" ] || rm -f "$NEWICNS"' EXIT
swiftc -O -o "$T/render" render-svg.swift
mkdir "$T/AppIcon.iconset"
for s in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$((s * scale)); suf=""; [ "$scale" = 1 ] || suf="@2x"
    png="$T/AppIcon.iconset/icon_${s}x${s}${suf}.png"
    "$T/render" "$SVG" "$png" "$px"
    w=$(sips -g pixelWidth "$png" 2>/dev/null | awk '/pixelWidth/{print $2}')
    h=$(sips -g pixelHeight "$png" 2>/dev/null | awk '/pixelHeight/{print $2}')
    [ "$w" = "$px" ] && [ "$h" = "$px" ] || die "$png is ${w}x${h}, expected ${px}x${px}"
    sips -g hasAlpha "$png" 2>/dev/null | grep -q 'hasAlpha: yes' || die "$png has no alpha channel"
  done
done
iconutil -c icns -o "$T/AppIcon.icns" "$T/AppIcon.iconset"
iconutil -c iconset -o "$T/check.iconset" "$T/AppIcon.icns"		# round trip: is the icns readable?
[ "$(find "$T/check.iconset" -name '*.png' | wc -l | tr -d ' ')" = 10 ] || die "icns does not contain the 10 images"
for png in "$T/check.iconset"/*.png; do		# every image in the icns has the size its name says
  n=$(basename "$png" .png); s=${n#icon_}; s=${s%%x*}; case "$n" in *@2x) s=$((s * 2)) ;; esac
  w=$(sips -g pixelWidth "$png" 2>/dev/null | awk '/pixelWidth/{print $2}')
  [ "$w" = "$s" ] || die "$n in the icns is ${w}px wide, expected $s"
done
NEWICNS=$(mktemp ./.AppIcon.icns.XXXXXX)	# same directory: the rename below is atomic
cp "$T/AppIcon.icns" "$NEWICNS"
mv "$NEWICNS" AppIcon.icns
NEWICNS=""
echo "OK: $(pwd)/AppIcon.icns"
