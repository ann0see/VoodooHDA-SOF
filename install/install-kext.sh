#!/bin/bash
# Install VoodooHDA.kext into /Library/Extensions (OpenCore cannot inject it on macOS 11+:
# IOAudioFamily is not in the boot kernel collection).
#   sudo bash install/install-kext.sh                      # build/VoodooHDA.kext
#   sudo bash install/install-kext.sh /path/VoodooHDA.kext  # e.g. from a release zip
# The kext that is there now is moved to ~/VoodooHDA-backup/VoodooHDA-<version>-<date>.kext.
# To go back: copy that backup to /Library/Extensions/VoodooHDA.kext and run
#   sudo kmutil install --update-all   (then reboot)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:-$ROOT/build/VoodooHDA.kext}"
SRC="${SRC%/}"
DST="/Library/Extensions/VoodooHDA.kext"
USR="${SUDO_USER:-root}"
BK="$(eval echo "~$USR")/VoodooHDA-backup"

[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0"; exit 1; }
[ -d "$SRC" ] || { echo "error: $SRC not found - run ./build-kext.sh first, or pass the kext path"; exit 1; }
SRC="$(cd "$SRC" && pwd)"	# absolute: 'defaults read' takes a relative path for a domain name
[ "$(defaults read "$SRC/Contents/Info" CFBundleIdentifier)" = org.voodoo.driver.VoodooHDA ] || { echo "error: unexpected bundle"; exit 1; }
ver=$(defaults read "$SRC/Contents/Info" CFBundleVersion)

if [ -d "$DST" ]; then
  old=$(defaults read "$DST/Contents/Info" CFBundleVersion 2>/dev/null || echo unknown)
  mkdir -p "$BK"
  dest="$BK/VoodooHDA-$old-$(date +%Y%m%d-%H%M%S).kext"
  echo "== backing up the installed VoodooHDA $old -> $dest"
  cp -R "$DST" "$dest" && chown -R "$USR" "$BK"
fi

echo "== installing VoodooHDA $ver"
rm -rf "$DST"
cp -R "$SRC" "$DST"
xattr -cr "$DST" 2>/dev/null
chown -R root:wheel "$DST"
chmod -R 755 "$DST"
touch /Library/Extensions
echo "== rebuilding the auxiliary kext collection (1-2 minutes)..."
kmutil install --update-all 2>&1 | tail -15
echo
echo "If macOS says 'System software was blocked': System Settings > Privacy & Security > Allow."
echo "Then REBOOT. Check afterwards: kextstat | grep VoodooHDA   (should be $ver)"
