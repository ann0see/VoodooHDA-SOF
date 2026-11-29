#!/bin/bash
# Install VoodooHDA.kext into /Library/Extensions (OpenCore cannot inject it on macOS 11+:
# IOAudioFamily is not in the boot kernel collection).
#   sudo bash install/install-kext.sh                      # build/VoodooHDA.kext
#   sudo bash install/install-kext.sh /path/VoodooHDA.kext  # any copy
#   sudo bash install-kext.sh                              # release zip: the kext next to the script
#
# 1. backup   the installed kext is copied to ~/VoodooHDA-backup/VoodooHDA-<version>-<date>.kext
#             and compared with the original (every file); any failure stops before anything changes
# 2. stage    the new kext is copied next to the old one (/Library/Extensions/.VoodooHDA.kext.staging,
#             same volume, not a *.kext name so kmutil ignores it), fixed up and verified
# 3. swap     two renames on the same volume: old -> .VoodooHDA.kext.previous, staging -> VoodooHDA.kext
# 4. kmutil   rebuilds the auxiliary kext collection; on failure the old kext is put back and the
#             collection rebuilt again (automatic rollback), unless kmutil only asks for approval
#
# Manual way back: copy the backup to /Library/Extensions/VoodooHDA.kext, then
#   sudo kmutil install --update-all   (and reboot)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
if [ -n "${1:-}" ]; then
	SRC="$1"
elif [ -d "$HERE/VoodooHDA.kext" ]; then
	SRC="$HERE/VoodooHDA.kext"	# unzipped release: script and kext side by side
else
	SRC="$ROOT/build/VoodooHDA.kext"
fi
SRC="${SRC%/}"
LE="/Library/Extensions"
DST="$LE/VoodooHDA.kext"
STAGE="$LE/.VoodooHDA.kext.staging"
PREV="$LE/.VoodooHDA.kext.previous"
USR="${SUDO_USER:-root}"
BK="$(eval echo "~$USR")/VoodooHDA-backup"
backup=""
state=start		# start -> staged -> swapped -> done | rolledback

fail() { echo "error: $*" >&2; exit 1; }

# same files, same contents (permissions are set by us on the installed copy)
same_tree() { diff -rq "$1" "$2" >/dev/null 2>&1; }

kmutil_update() {	# $1 = log file; exit status of kmutil itself (pipefail)
	kmutil install --update-all 2>&1 | tee "$1" | tail -n 15
}

rollback() {
	trap '' INT TERM		# a second Ctrl-C must not cut the rollback short
	echo >&2
	echo "== rolling back" >&2
	rm -rf "$DST" || true
	if [ -d "$PREV" ]; then
		mv "$PREV" "$DST" && echo "   previous kext restored: $DST" >&2
	else
		echo "   there was no kext before; VoodooHDA removed" >&2
	fi
	local log; log="$(mktemp -t voodoohda-kmutil-rollback)"
	if kmutil_update "$log" >&2; then
		echo "   kext collection rebuilt with the previous state; nothing changed after reboot" >&2
		rm -f "$log"
	else
		echo "   error: kmutil failed again ($log). Backup: ${backup:-none}" >&2
	fi
	state=rolledback
}

on_exit() {
	local rc=$?
	case "$state" in
	staged)		rm -rf "$STAGE" ;;
	swapped)	echo "error: interrupted after the swap" >&2; rollback ;;
	esac
	exit $rc
}
trap on_exit EXIT
trap 'exit 130' INT TERM

[ "$(id -u)" = 0 ] || fail "run with sudo: sudo bash $0"
[ -d "$SRC" ] || fail "$SRC not found - run ./build-kext.sh first, or pass the kext path"
SRC="$(cd "$SRC" && pwd)"	# absolute: 'defaults read' takes a relative path for a domain name
id=$(defaults read "$SRC/Contents/Info" CFBundleIdentifier 2>/dev/null || true)
[ "$id" = org.voodoo.driver.VoodooHDA ] || fail "$SRC is not VoodooHDA.kext (bundle id '${id}')"
[ -f "$SRC/Contents/MacOS/VoodooHDA" ] || fail "$SRC has no executable"
ver=$(defaults read "$SRC/Contents/Info" CFBundleVersion)
[ ! -e "$STAGE" ] || rm -rf "$STAGE"
[ ! -e "$PREV" ] || fail "$PREV exists (left by an interrupted run?) - check it, then remove it"

# 1. backup + integrity check
if [ -d "$DST" ]; then
	old=$(defaults read "$DST/Contents/Info" CFBundleVersion 2>/dev/null || echo unknown)
	backup="$BK/VoodooHDA-$old-$(date +%Y%m%d-%H%M%S).kext"
	echo "== backing up the installed VoodooHDA $old -> $backup"
	mkdir -p "$BK" || fail "cannot create $BK - nothing was changed"
	if ! cp -R "$DST" "$backup" || ! same_tree "$DST" "$backup"; then
		rm -rf "$backup"
		fail "backup failed or does not match the installed kext - nothing was changed"
	fi
	echo "   verified: $(find "$backup" -type f | wc -l | tr -d ' ') files identical"
	chown -R "$USR" "$BK" || echo "warning: could not give $BK to $USR (the backup itself is fine)"
fi

# 2. stage on the same volume, verify
echo "== installing VoodooHDA $ver"
state=staged
cp -R "$SRC" "$STAGE"
same_tree "$SRC" "$STAGE" || fail "staged copy does not match $SRC - nothing was changed"
xattr -cr "$STAGE" 2>/dev/null || true	# no extended attributes is fine
chown -R root:wheel "$STAGE"
chmod -R 755 "$STAGE"

# 3. swap (renames on one volume)
[ -d "$DST" ] && mv "$DST" "$PREV"
state=swapped
mv "$STAGE" "$DST"
touch "$LE"

# 4. kext collection; roll back on failure
echo "== rebuilding the auxiliary kext collection (1-2 minutes)..."
log="$(mktemp -t voodoohda-kmutil)"
if kmutil_update "$log"; then
	state=done
	rm -rf "$PREV" "$log"
	echo
	echo "If macOS says 'System software was blocked': System Settings > Privacy & Security > Allow."
	echo "Then REBOOT. Check afterwards: kextstat | grep VoodooHDA   (should be $ver)"
	exit 0
fi

echo >&2
echo "error: kmutil failed. Full output: $log" >&2
if grep -qi "approv" "$log"; then
	# not a broken kext: macOS wants the user's OK first; rolling back would only make it ask again
	state=done
	rm -rf "$PREV"
	echo "It asks for approval: System Settings > Privacy & Security > Allow," >&2
	echo "then run 'sudo kmutil install --update-all' again and reboot." >&2
	[ -z "$backup" ] || echo "Backup of the previous kext: $backup" >&2
	exit 2
fi
rollback
exit 1
