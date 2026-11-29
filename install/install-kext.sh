#!/bin/bash
# Install VoodooHDA.kext into /Library/Extensions (OpenCore cannot inject it on macOS 11+:
# IOAudioFamily is not in the boot kernel collection).
#   sudo bash install/install-kext.sh                      # build/VoodooHDA.kext
#   sudo bash install/install-kext.sh /path/VoodooHDA.kext  # e.g. from a release zip
# The kext that is there now is copied to ~/VoodooHDA-backup/VoodooHDA-<version>-<date>.kext
# first; if that backup fails, nothing is changed.
# To go back: copy that backup to /Library/Extensions/VoodooHDA.kext and run
#   sudo kmutil install --update-all   (then reboot)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${1:-$ROOT/build/VoodooHDA.kext}"
SRC="${SRC%/}"
DST="/Library/Extensions/VoodooHDA.kext"
USR="${SUDO_USER:-root}"
BK="$(eval echo "~$USR")/VoodooHDA-backup"
backup=""

fail() { echo "error: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || fail "run with sudo: sudo bash $0"
[ -d "$SRC" ] || fail "$SRC not found - run ./build-kext.sh first, or pass the kext path"
SRC="$(cd "$SRC" && pwd)"	# absolute: 'defaults read' takes a relative path for a domain name
id=$(defaults read "$SRC/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
[ "$id" = org.voodoo.driver.VoodooHDA ] || fail "$SRC is not VoodooHDA.kext (bundle id '${id}')"
[ -f "$SRC/Contents/MacOS/VoodooHDA" ] || fail "$SRC has no executable"
ver=$(defaults read "$SRC/Contents/Info" CFBundleVersion)

# 1. backup: any failure here stops the script before the installed kext is touched
if [ -d "$DST" ]; then
  old=$(defaults read "$DST/Contents/Info" CFBundleVersion 2>/dev/null || echo unknown)
  backup="$BK/VoodooHDA-$old-$(date +%Y%m%d-%H%M%S).kext"
  echo "== backing up the installed VoodooHDA $old -> $backup"
  mkdir -p "$BK" || fail "cannot create $BK - nothing was changed"
  cp -R "$DST" "$backup" || fail "backup failed - nothing was changed"
  [ -f "$backup/Contents/MacOS/VoodooHDA" ] || [ ! -f "$DST/Contents/MacOS/VoodooHDA" ] ||
    fail "backup is incomplete ($backup) - nothing was changed"
  chown -R "$USR" "$BK" || echo "warning: could not give $BK to $USR (backup itself is fine)"
fi

# 2. install: from here on a failure leaves /Library/Extensions half done, so say how to go back
restore_hint() {
  echo >&2
  echo "error: installation did not finish." >&2
  if [ -n "$backup" ]; then
    echo "To go back: sudo rm -rf '$DST' && sudo cp -R '$backup' '$DST' && sudo kmutil install --update-all" >&2
  fi
}
trap restore_hint ERR

echo "== installing VoodooHDA $ver"
rm -rf "$DST"
cp -R "$SRC" "$DST"
xattr -cr "$DST" 2>/dev/null || true	# no extended attributes is fine
chown -R root:wheel "$DST"
chmod -R 755 "$DST"
touch /Library/Extensions

# 3. auxiliary kext collection: pipefail makes kmutil's exit status the pipeline's
echo "== rebuilding the auxiliary kext collection (1-2 minutes)..."
log="$(mktemp -t voodoohda-kmutil)"
trap - ERR
if ! kmutil install --update-all 2>&1 | tee "$log" | tail -n 15; then
  echo >&2
  echo "error: kmutil failed. Full output: $log" >&2
  echo "If it says the extension needs approval: System Settings > Privacy & Security > Allow," >&2
  echo "then run 'sudo kmutil install --update-all' again and reboot." >&2
  restore_hint
  exit 1
fi
rm -f "$log"

echo
echo "If macOS says 'System software was blocked': System Settings > Privacy & Security > Allow."
echo "Then REBOOT. Check afterwards: kextstat | grep VoodooHDA   (should be $ver)"
