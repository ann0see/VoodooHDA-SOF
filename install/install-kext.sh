#!/bin/bash
# Install VoodooHDA.kext into /Library/Extensions. OpenCore cannot inject it on macOS 11+
# (IOAudioFamily is not in the boot kernel collection).
#
#   sudo bash install-kext.sh                        # release zip: the kext next to this script
#   sudo bash install/install-kext.sh                # repo: build/VoodooHDA.kext
#   sudo bash install/install-kext.sh PATH.kext      # any copy
#   sudo bash install/install-kext.sh --dry-run [PATH.kext]   # check everything, change nothing
#   sudo bash install/install-kext.sh --recover      # finish/undo an interrupted install
#
# Steps
#   1. lock       /Library/Extensions/.VoodooHDA.install.lock (mkdir); a second run stops at once
#   2. check      bundle id, executable, Mach-O x86_64, plist, code signature, no symlinks
#   3. backup     ~/VoodooHDA-backup/<version>-<date>.XXXX/VoodooHDA.kext (ditto), compared file by file
#   4. stage      /Library/Extensions/.VoodooHDA.kext.staging.<pid> (same volume, not a *.kext name,
#                 so kmutil ignores it): permissions 755/644, quarantine removed, signature re-checked
#   5. swap       two renames: old -> .VoodooHDA.kext.previous, staging -> VoodooHDA.kext.
#                 Each rename is atomic, the pair is not; the journal in the lock directory and the
#                 files on disk let a later --recover put the old kext back after a crash or power loss
#   6. kmutil     rebuild the auxiliary kext collection; on failure (or Ctrl-C after step 5) the old
#                 kext is put back, checked against the backup and the collection rebuilt again
#
# Exit codes
#   0  installed, kext collection rebuilt: reboot to load it
#   1  failed, nothing changed (or rolled back and verified)
#   2  installed, but macOS wants approval: Privacy & Security > Allow, then
#      'sudo kmutil install --update-all' and reboot
#   3  failed and the old state could not be verified: run --recover (the lock stays in place)
set -euo pipefail
umask 022

NAME=VoodooHDA
BUNDLE_ID=org.voodoo.driver.VoodooHDA

say()  { echo "$*"; }
warn() { echo "warning: $*" >&2; }
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

MODE=install
ARG=""
while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help)	usage; exit 0 ;;
	--dry-run)	MODE=dry ;;
	--recover)	MODE=recover ;;
	-*)		fail "unknown option $1 (see --help)" ;;
	*)		[ -z "$ARG" ] || fail "only one kext path can be given"; ARG="$1" ;;
	esac
	shift
done

# Tests run unprivileged against a fake tree; as root the override is ignored.
PREFIX=""
TESTMODE=0
if [ -n "${VOODOOHDA_TEST_ROOT:-}" ] && [ "$(id -u)" != 0 ]; then
	PREFIX="$VOODOOHDA_TEST_ROOT"
	TESTMODE=1
fi
[ "$TESTMODE" = 1 ] || [ "$(id -u)" = 0 ] || fail "run with sudo: sudo bash $0"

LE="$PREFIX/Library/Extensions"
DST="$LE/$NAME.kext"
PREV="$LE/.$NAME.kext.previous"
LOCK="$LE/.$NAME.install.lock"
STAGE="$LE/.$NAME.kext.staging.$$"
JOURNAL="$LOCK/journal"

lock_owned=0
phase=start		# start staged swap1 swap2 kmutil done | rolledback | broken
had_previous=0
backup=""
SRC=""

same_tree() { diff -rq "$1" "$2" >/dev/null 2>&1; }
journal() { [ "$lock_owned" = 1 ] && printf 'phase=%s\nhad_previous=%s\nbackup=%s\nsrc=%s\n' \
	"$phase" "$had_previous" "$backup" "$SRC" > "$JOURNAL.tmp" && mv "$JOURNAL.tmp" "$JOURNAL"; }
setphase() { phase="$1"; journal || warn "could not write $JOURNAL"; }

# ---------------------------------------------------------------- lock
not_link_dir() {	# path must be a real directory (or absent), never a symlink
	[ ! -L "$1" ] || fail "$1 is a symbolic link; refusing"
}
acquire_lock() {
	not_link_dir "$LE"
	[ -d "$LE" ] || fail "$LE does not exist"
	if mkdir "$LOCK" 2>/dev/null; then
		lock_owned=1
		echo $$ > "$LOCK/pid"
		return
	fi
	local pid
	pid=$(cat "$LOCK/pid" 2>/dev/null || true)
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		fail "another install is running (pid $pid)"
	fi
	echo "error: an earlier install did not finish (lock $LOCK, pid ${pid:-?})." >&2
	echo "       Run: sudo bash $0 --recover" >&2
	exit 3
}
release_lock() {
	[ "$lock_owned" = 1 ] || return 0
	rm -f "$LOCK/pid" "$JOURNAL" "$JOURNAL.tmp"
	rmdir "$LOCK" 2>/dev/null || warn "could not remove $LOCK"
	lock_owned=0
}

# ---------------------------------------------------------------- kmutil
KMLOG=""
kmutil_update() {	# exit status of kmutil itself; full output in $KMLOG
	KMLOG="$(mktemp -t voodoohda-kmutil.XXXXXX)"
	local rc=0
	kmutil install --update-all > "$KMLOG" 2>&1 || rc=$?
	tail -n 15 "$KMLOG" || true
	return $rc
}
# Only messages that clearly mean "the user has to allow it first"; anything else is a failure.
needs_approval() {
	grep -Eiq 'requires? (user )?approval|needs? (user )?approval|not (been )?approved|approval (is )?(required|needed|pending)|allow .* in (system settings|security)' "$1"
}

# ---------------------------------------------------------------- rollback
rollback() {	# put the previous state back and verify it; 0 = verified
	trap '' INT TERM	# a second Ctrl-C must not cut it short
	local ok=1
	echo >&2
	echo "== rolling back" >&2
	if [ -d "$PREV" ]; then
		if [ -e "$DST" ]; then
			rm -rf "$DST" || true
			[ ! -e "$DST" ] || { echo "   could not remove the new kext: $DST" >&2; ok=0; }
		fi
		if [ ! -e "$DST" ]; then
			mv "$PREV" "$DST" || { echo "   could not move $PREV back" >&2; ok=0; }
		fi
	elif [ "$had_previous" = 0 ]; then
		rm -rf "$DST" || true
		[ ! -e "$DST" ] || { echo "   could not remove $DST" >&2; ok=0; }
	fi
	if [ "$had_previous" = 1 ]; then
		if [ -n "$backup" ] && same_tree "$DST" "$backup/$NAME.kext"; then
			echo "   previous kext is back and matches the backup" >&2
		else
			echo "   the kext in place does not match the backup ($backup)" >&2
			ok=0
		fi
	else
		[ ! -e "$DST" ] && echo "   there was no kext before; VoodooHDA removed again" >&2
	fi
	rm -rf "$STAGE" 2>/dev/null || true
	if kmutil_update >&2; then
		echo "   kext collection rebuilt with the previous state" >&2
		rm -f "$KMLOG"
	else
		echo "   kmutil failed while rolling back (log: $KMLOG)" >&2
		ok=0
	fi
	if [ "$ok" = 1 ]; then
		phase=rolledback
		return 0
	fi
	phase=broken
	journal || true
	echo "   NOT verified. Backup: ${backup:-none}. The lock stays; run: sudo bash $0 --recover" >&2
	return 1
}

on_exit() {
	local rc=$?
	trap - EXIT
	case "$phase" in
	staged)		rm -rf "$STAGE" 2>/dev/null || true ;;
	swap1|swap2|kmutil)
			echo "error: interrupted during the install" >&2
			if rollback; then rc=1; else rc=3; fi ;;
	esac
	case "$phase" in
	broken)	[ "$rc" = 3 ] || rc=3 ;;			# keep the lock for --recover
	*)	release_lock ;;
	esac
	exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- recover
if [ "$MODE" = recover ]; then
	[ -z "$ARG" ] || fail "--recover takes no kext path"
	not_link_dir "$LE"
	if [ -d "$LOCK" ]; then
		pid=$(cat "$LOCK/pid" 2>/dev/null || true)
		if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then fail "an install is still running (pid $pid)"; fi
		if [ -f "$JOURNAL" ]; then
			had_previous=$(sed -n 's/^had_previous=//p' "$JOURNAL")
			backup=$(sed -n 's/^backup=//p' "$JOURNAL")
		fi
		lock_owned=1
		echo $$ > "$LOCK/pid"
	elif [ -d "$PREV" ]; then
		acquire_lock
		had_previous=1
	else
		for s in "$LE"/."$NAME".kext.staging.*; do [ -e "$s" ] && rm -rf "$s" && say "removed leftover $s"; done
		say "nothing to recover"
		exit 0
	fi
	[ -n "$had_previous" ] || had_previous=1
	say "== recovering (previous kext existed: $([ "$had_previous" = 1 ] && echo yes || echo no), backup: ${backup:-unknown})"
	for s in "$LE"/."$NAME".kext.staging.*; do [ -e "$s" ] && rm -rf "$s"; done
	if [ "$had_previous" = 1 ] && [ ! -d "$PREV" ] && [ -d "$DST" ]; then
		# the swap never happened, or it finished and only the cleanup was missing: keep what is there
		say "   $DST is in place and there is no .previous: nothing to undo"
		if kmutil_update; then rm -f "$KMLOG"; phase=done; release_lock; say "OK. Reboot when convenient."; exit 0; fi
		phase=broken; journal || true; echo "error: kmutil failed (log: $KMLOG)" >&2; exit 3
	fi
	if [ "$had_previous" = 1 ] && [ -z "$backup" ] && [ -d "$PREV" ]; then
		backup="$PREV.check"	# no journal: compare against .previous itself before it moves
		rm -rf "$backup"; mkdir -p "$backup"; ditto "$PREV" "$backup/$NAME.kext"
	fi
	if rollback; then
		[ "$backup" = "$PREV.check" ] && rm -rf "$backup"
		release_lock
		say "OK: previous state restored. Reboot when convenient."
		exit 0
	fi
	exit 3
fi

# ---------------------------------------------------------------- source
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -n "$ARG" ]; then
	SRC="$ARG"
elif [ -d "$HERE/$NAME.kext" ]; then
	SRC="$HERE/$NAME.kext"		# unzipped release: script and kext side by side
else
	SRC="$HERE/../build/$NAME.kext"
fi
[ -d "$SRC" ] || fail "$SRC not found - run ./build-kext.sh first, or pass the kext path"
[ ! -L "${SRC%/}" ] || fail "$SRC is a symbolic link; pass the real bundle"
SRC="$(cd "$SRC" && pwd -P)"
case "$SRC/" in "$LE"/*) fail "the source must not be inside $LE" ;; esac

PL="$SRC/Contents/Info.plist"
EXE="$SRC/Contents/MacOS/$NAME"
[ -f "$PL" ] && plutil -lint "$PL" >/dev/null 2>&1 || fail "$SRC: missing or invalid Info.plist"
plv() { /usr/libexec/PlistBuddy -c "Print :$1" "$PL" 2>/dev/null || true; }
[ "$(plv CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "$SRC is not $NAME.kext (bundle id '$(plv CFBundleIdentifier)')"
[ "$(plv CFBundleExecutable)" = "$NAME" ] || fail "$SRC: CFBundleExecutable is not $NAME"
[ "$(plv CFBundlePackageType)" = KEXT ] || fail "$SRC: CFBundlePackageType is not KEXT"
ver=$(plv CFBundleVersion)
printf '%s' "$ver" | grep -Eq '^[0-9][0-9A-Za-z.]{0,31}$' || fail "$SRC: unexpected CFBundleVersion '$ver'"
[ -f "$EXE" ] || fail "$SRC has no executable"
file -b "$EXE" | grep -q 'Mach-O 64-bit kext bundle x86_64' || fail "$EXE is not an x86_64 kext binary ($(file -b "$EXE"))"
[ -z "$(find "$SRC" -type l)" ] || fail "$SRC contains symbolic links; refusing"
codesign -v "$SRC" 2>/dev/null || fail "$SRC: code signature is missing or broken (rebuild it)"
if [ "$TESTMODE" = 0 ]; then
	osv=$(sw_vers -productVersion)
	[ "${osv%%.*}" -ge 11 ] 2>/dev/null || fail "macOS $osv: this installer is for macOS 11 and later"
fi

# backup location: the invoking user's home from the directory service, never from the environment
USR="${SUDO_USER:-root}"
id -u "$USR" >/dev/null 2>&1 || fail "unknown user '$USR'"
if [ "$TESTMODE" = 1 ]; then
	UHOME="$PREFIX/home"
else
	UHOME=$(dscl . -read "/Users/$USR" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p')
fi
[ -n "$UHOME" ] && [ -d "$UHOME" ] && [ ! -L "$UHOME" ] || fail "cannot find the home directory of $USR"
BK="$UHOME/$NAME-backup"
[ ! -L "$BK" ] || fail "$BK is a symbolic link; refusing"

if [ -d "$DST" ]; then had_previous=1; fi
oldver=unknown
[ "$had_previous" = 0 ] || oldver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$DST/Contents/Info.plist" 2>/dev/null || echo unknown)

if [ "$MODE" = dry ]; then
	say "dry run - nothing is changed"
	say "  source   $SRC ($ver, signature OK, x86_64)"
	say "  target   $DST ($([ "$had_previous" = 1 ] && echo "now $oldver" || echo "not installed yet"))"
	say "  backup   $BK/"
	[ ! -d "$LOCK" ] || say "  NOTE: $LOCK exists - an earlier run did not finish; use --recover"
	[ ! -d "$PREV" ] || say "  NOTE: $PREV exists - use --recover"
	exit 0
fi

acquire_lock
[ ! -e "$PREV" ] || { echo "error: $PREV exists; run: sudo bash $0 --recover" >&2; release_lock; exit 3; }
not_link_dir "$DST"
setphase start

# ---------------------------------------------------------------- 1. backup
if [ "$had_previous" = 1 ]; then
	newbk=0
	[ -d "$BK" ] || { mkdir -m 700 "$BK" && newbk=1; } || fail "cannot create $BK - nothing was changed"
	safe=$(printf '%s' "$oldver" | tr -c 'A-Za-z0-9._-' '_')
	backup=$(mktemp -d "$BK/$NAME-$safe-$(date +%Y%m%d-%H%M%S).XXXX") || fail "cannot create a backup directory - nothing was changed"
	say "== backing up the installed $NAME $oldver -> $backup/$NAME.kext"
	if ! ditto "$DST" "$backup/$NAME.kext" || ! same_tree "$DST" "$backup/$NAME.kext"; then
		rm -rf "$backup"
		fail "backup failed or does not match the installed kext - nothing was changed"
	fi
	say "   verified: $(find "$backup" -type f | wc -l | tr -d ' ') files identical"
	if [ "$USR" != root ]; then
		chown -R "$USR" "$backup" || warn "could not give the backup to $USR (it is complete)"
		[ "$newbk" = 0 ] || chown "$USR" "$BK" || true
	fi
	setphase start
fi

# ---------------------------------------------------------------- 2. stage + verify
say "== installing $NAME $ver"
setphase staged
ditto "$SRC" "$STAGE"
same_tree "$SRC" "$STAGE" || fail "staged copy does not match $SRC - nothing was changed"
xattr -dr com.apple.quarantine "$STAGE" 2>/dev/null || true	# only the download flag, nothing else
chown -R root:wheel "$STAGE" 2>/dev/null || [ "$TESTMODE" = 1 ] || fail "chown failed - nothing was changed"
find "$STAGE" -type d -exec chmod 755 {} +
find "$STAGE" -type f -exec chmod 644 {} +
chmod 755 "$STAGE/Contents/MacOS/$NAME"
codesign -v "$STAGE" 2>/dev/null || fail "staged kext fails the signature check - nothing was changed"

# ---------------------------------------------------------------- 3. swap
setphase swap1
if [ "$had_previous" = 1 ]; then mv "$DST" "$PREV"; fi
setphase swap2
mv "$STAGE" "$DST"
touch "$LE"

# ---------------------------------------------------------------- 4. kext collection
setphase kmutil
say "== rebuilding the auxiliary kext collection (1-2 minutes)..."
if kmutil_update; then
	rm -f "$KMLOG"
	rm -rf "$PREV"
	setphase done
	say
	say "If macOS says 'System software was blocked': System Settings > Privacy & Security > Allow."
	say "Then REBOOT. Check afterwards: kextstat | grep $NAME   (should be $ver)"
	exit 0
fi

echo >&2
echo "error: kmutil failed. Full output: $KMLOG" >&2
if needs_approval "$KMLOG"; then
	# not a broken kext: macOS wants the user's OK first; rolling back would only make it ask again.
	# The verified backup in $BK stays as the way back.
	rm -rf "$PREV"
	setphase done
	echo "macOS asks for approval: System Settings > Privacy & Security > Allow," >&2
	echo "then run 'sudo kmutil install --update-all' again and reboot." >&2
	[ -z "$backup" ] || echo "Way back: the verified backup in $backup" >&2
	exit 2
fi
if rollback; then exit 1; fi
exit 3
