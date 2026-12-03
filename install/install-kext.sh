#!/bin/bash
# Install VoodooHDA.kext into /Library/Extensions. OpenCore cannot inject it on macOS 11+
# (IOAudioFamily is not in the boot kernel collection).
#
#   sudo bash install-kext.sh                        # release zip: the kext next to this script
#   sudo bash install/install-kext.sh                # repo: build/VoodooHDA.kext
#   sudo bash install/install-kext.sh PATH.kext      # any copy
#   sudo bash install/install-kext.sh --dry-run [PATH.kext]   # check everything, change nothing
#   sudo bash install/install-kext.sh --finish       # after approving it in Privacy & Security (exit 2)
#   sudo bash install/install-kext.sh --recover      # undo an interrupted or pending install
#
# Steps
#   1. lock      /Library/Extensions/.VoodooHDA.install.lock (mkdir + pid + process start time);
#                every later decision is made with the lock held
#   2. check     bundle id, executable, Mach-O x86_64, plist, signature, no symlinks (source and staged copy)
#   3. backup    /Library/Application Support/VoodooHDA-SOF/backups/... (root only, the copy used for
#                rollback and recovery) + a copy for you in ~/VoodooHDA-backup/; both compared file by file
#   4. stage     /Library/Extensions/.VoodooHDA.kext.staging.<pid>: 755/644, quarantine flag removed
#   5. swap      old -> .VoodooHDA.kext.previous, staging -> VoodooHDA.kext (two renames: each one is
#                atomic, the pair is not). The journal in the lock directory must be written before
#                the first rename, otherwise nothing is changed
#   6. kmutil    rebuild the auxiliary kext collection; on failure (or Ctrl-C after step 5) the old kext
#                is put back, checked against the backup, and only then the collection is rebuilt.
#                Without a KDK matching the macOS build, kmutil refuses with "Missing Developer Kit"
#                (exit 71) on many systems; macOS (kernelmanagerd) then rebuilds the auxiliary collection
#                itself once the kext is allowed. That counts as "waiting for approval" (exit 2), and
#                --finish checks that the collection was rebuilt after the install
#
# --recover decides from the journal and from what is on disk, and never deletes a kext it cannot
# account for: when the state is unclear it stops with exit 3 and leaves every file where it is.
#
# Exit codes
#   0  done (installed + collection rebuilt: reboot to load it; or recovered)
#   1  failed, nothing changed (or rolled back and verified)
#   2  installed, macOS asks for approval (or kmutil has no KDK and macOS rebuilds the collection
#      after approval): Privacy & Security > Allow, reboot if asked, then run --finish
#      (or --recover to go back). The previous kext is kept until then
#   3  state not verified / unclear: nothing was deleted; the lock stays; see the message
set -euo pipefail
umask 022

NAME=VoodooHDA
BUNDLE_ID=org.voodoo.driver.VoodooHDA
JVER=1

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
	--finish)	MODE=finish ;;
	-*)		fail "unknown option $1 (see --help)" ;;
	*)		[ -z "$ARG" ] || fail "only one kext path can be given"; ARG="$1" ;;
	esac
	shift
done

# Tests run unprivileged against a fake tree; as root the overrides are ignored.
PREFIX=""
TESTMODE=0
if [ -n "${VOODOOHDA_TEST_ROOT:-}" ] && [ "$(id -u)" != 0 ]; then
	PREFIX="$VOODOOHDA_TEST_ROOT"
	TESTMODE=1
fi
[ "$TESTMODE" = 1 ] || [ "$(id -u)" = 0 ] || fail "run with sudo: sudo bash $0"
FAIL_JOURNAL_AT=""
[ "$TESTMODE" = 0 ] || FAIL_JOURNAL_AT="${VOODOOHDA_TEST_FAIL_JOURNAL:-}"

LE="$PREFIX/Library/Extensions"
DST="$LE/$NAME.kext"
PREV="$LE/.$NAME.kext.previous"
LOCK="$LE/.$NAME.install.lock"
STAGE="$LE/.$NAME.kext.staging.$$"
JOURNAL="$LOCK/journal"
BKROOT="$PREFIX/Library/Application Support/$NAME-SOF/backups"
AUXKC="$PREFIX/Library/KernelCollections/AuxiliaryKernelExtensions.kc"
MARK="$LOCK/installed-at"	# touched when the install starts waiting; --finish compares the collection to it

lock_owned=0
phase=start		# start staged swap1 swap2 kmutil pending done | rolledback | broken
had_previous=""		# "", 0 or 1 ("" = unknown)
backup=""		# primary (root) backup directory, contains $NAME.kext
SRC=""
oldver=""

same_tree() { diff -rq "$1" "$2" >/dev/null 2>&1; }
plval() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }

# ---------------------------------------------------------------- journal
# key=value lines, version first; values are paths without newlines (checked) or short words
journal() {
	[ "$lock_owned" = 1 ] || return 1
	[ "$phase" != "$FAIL_JOURNAL_AT" ] || return 1
	printf 'version=%s\nphase=%s\nhad_previous=%s\nbackup=%s\nsrc=%s\noldver=%s\n' \
		"$JVER" "$phase" "$had_previous" "$backup" "$SRC" "$oldver" > "$JOURNAL.tmp" || return 1
	mv "$JOURNAL.tmp" "$JOURNAL" || return 1
	sync 2>/dev/null || true
}
# before the first rename the journal must be on disk: fail closed
setphase_required() {
	local old="$phase"
	phase="$1"
	journal || { phase="$old"; fail "cannot write $JOURNAL - nothing was changed"; }
}
# after the swap started the disk state alone is enough for --recover; keep going, but say so
setphase() { phase="$1"; journal || warn "could not update $JOURNAL (recovery works from the disk state)"; }
J_OK=0
J_PHASE=""		# the phase recorded by an earlier run (never mixed with this run's $phase)
read_journal() {
	J_OK=0
	[ -f "$JOURNAL" ] || return 0
	local v p h b
	v=$(sed -n 's/^version=//p' "$JOURNAL")
	p=$(sed -n 's/^phase=//p' "$JOURNAL")
	h=$(sed -n 's/^had_previous=//p' "$JOURNAL")
	b=$(sed -n 's/^backup=//p' "$JOURNAL")
	[ "$v" = "$JVER" ] || return 0
	case "$p" in start|staged|swap1|swap2|kmutil|pending|done|broken) ;; *) return 0 ;; esac
	case "$h" in 0|1) ;; *) return 0 ;; esac
	J_PHASE="$p"; had_previous="$h"; backup="$b"
	oldver=$(sed -n 's/^oldver=//p' "$JOURNAL")
	J_OK=1
}

# ---------------------------------------------------------------- lock
not_link() { [ ! -L "$1" ] || fail "$1 is a symbolic link; refusing"; }
pstart() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//' || true; }
alive() {	# alive <dir with pid + start>: the same process (pid and start time) still runs
	local pid st
	pid=$(cat "$1/pid" 2>/dev/null || true)
	st=$(cat "$1/start" 2>/dev/null || true)
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ "$(pstart "$pid")" = "$st" ]
}
mark() { echo $$ > "$1/pid"; pstart $$ > "$1/start"; }
acquire_lock() {
	not_link "$LE"
	[ -d "$LE" ] || fail "$LE does not exist"
	if mkdir "$LOCK" 2>/dev/null; then
		lock_owned=1; mark "$LOCK"; return
	fi
	if alive "$LOCK"; then fail "another install is running (pid $(cat "$LOCK/pid"))"; fi
	read_journal
	if [ "$J_OK" = 1 ] && [ "$J_PHASE" = pending ]; then
		echo "error: the last install waits for approval. Allow it in Privacy & Security, then run:" >&2
		echo "       sudo bash $0 --finish     (or --recover to go back to the previous kext)" >&2
	else
		echo "error: an earlier install did not finish (lock $LOCK). Run: sudo bash $0 --recover" >&2
	fi
	exit 3
}
# --recover / --finish take over a stale lock; a second recovery cannot (atomic mkdir)
take_over_lock() {
	not_link "$LE"
	if [ ! -d "$LOCK" ]; then acquire_lock; return; fi
	if alive "$LOCK"; then fail "an install is still running (pid $(cat "$LOCK/pid"))"; fi
	if ! mkdir "$LOCK/recovering" 2>/dev/null; then
		if alive "$LOCK/recovering"; then fail "another recovery is running"; fi
		rm -rf "$LOCK/recovering"
		mkdir "$LOCK/recovering" || fail "cannot take over $LOCK"
	fi
	mark "$LOCK/recovering"
	mark "$LOCK"
	rm -rf "$LOCK/recovering"
	lock_owned=1
}
release_lock() {
	[ "$lock_owned" = 1 ] || return 0
	rm -f "$LOCK/pid" "$LOCK/start" "$JOURNAL" "$JOURNAL.tmp" "$MARK"
	rmdir "$LOCK" 2>/dev/null || warn "could not remove $LOCK"
	lock_owned=0
}

# ---------------------------------------------------------------- bundle checks
check_bundle() {	# check_bundle <dir> <what>; fails with a message
	local b="$1" w="$2" pl="$1/Contents/Info.plist" exe="$1/Contents/MacOS/$NAME"
	[ -d "$b" ] && [ ! -L "$b" ] || fail "$w: not a directory"
	[ -f "$pl" ] && plutil -lint "$pl" >/dev/null 2>&1 || fail "$w: missing or invalid Info.plist"
	[ "$(plval "$b" CFBundleIdentifier)" = "$BUNDLE_ID" ] || fail "$w is not $NAME.kext (bundle id '$(plval "$b" CFBundleIdentifier)')"
	[ "$(plval "$b" CFBundleExecutable)" = "$NAME" ] || fail "$w: CFBundleExecutable is not $NAME"
	[ "$(plval "$b" CFBundlePackageType)" = KEXT ] || fail "$w: CFBundlePackageType is not KEXT"
	printf '%s' "$(plval "$b" CFBundleVersion)" | grep -Eq '^[0-9][0-9A-Za-z.]{0,31}$' || fail "$w: unexpected CFBundleVersion"
	[ -f "$exe" ] || fail "$w has no executable"
	file -b "$exe" | grep -q 'Mach-O 64-bit kext bundle x86_64' || fail "$w: executable is not an x86_64 kext binary"
	[ -z "$(find "$b" -type l)" ] || fail "$w contains symbolic links; refusing"
	codesign -v "$b" 2>/dev/null || fail "$w: code signature is missing or broken"
}

# ---------------------------------------------------------------- kmutil
KMLOG=""
kmutil_update() {	# exit status of kmutil itself; full output in $KMLOG
	KMLOG="$(mktemp "${TMPDIR:-/tmp}/voodoohda-kmutil.XXXXXX")" || { warn "mktemp failed"; return 1; }
	local rc=0
	kmutil install --update-all > "$KMLOG" 2>&1 || rc=$?
	tail -n 15 "$KMLOG" || true
	return $rc
}
APPROVAL='requires? (user )?approval|needs? (user )?approval|not (been )?approved|approval (is )?(required|needed|pending)|allow .* in (system settings|security)'
# kmutil stopped only because no KDK matches the macOS build, and nothing else went wrong
# ("expect errors" is kmutil's own warning when it cannot create the KDK-based managers)
KDK='Missing Developer Kit|matching KDK|KDK installed|expect errors|kmutil encountered error \(71\)'
kdk_only() {
	grep -q 'Missing Developer Kit' "$1" || return 1
	local others
	others=$(grep -Ei 'error|fail' "$1" | grep -Eiv "$KDK" || true)
	[ -z "$others" ]
}
# the auxiliary collection was rebuilt (by macOS) after the install started waiting
auxkc_rebuilt() { [ -f "$MARK" ] && [ -f "$AUXKC" ] && [ "$AUXKC" -nt "$MARK" ]; }

# an approval request, and nothing else that looks like an error
needs_approval() {
	grep -Eiq "$APPROVAL" "$1" || return 1
	local others
	others=$(grep -Ei 'error|fail' "$1" | grep -Eiv "$APPROVAL" || true)
	[ -z "$others" ]
}

# ---------------------------------------------------------------- rollback
rollback() {	# put the previous state back; collection only after the files are verified
	trap '' INT TERM
	local ok=1
	echo >&2
	echo "== rolling back" >&2
	if [ -d "$PREV" ]; then
		if [ -e "$DST" ]; then
			rm -rf "$DST" 2>/dev/null || true
			[ ! -e "$DST" ] || { echo "   could not remove the new kext: $DST" >&2; ok=0; }
		fi
		if [ "$ok" = 1 ]; then mv "$PREV" "$DST" || { echo "   could not move $PREV back" >&2; ok=0; }; fi
	elif [ "$had_previous" = 0 ]; then
		rm -rf "$DST" 2>/dev/null || true
		[ ! -e "$DST" ] || { echo "   could not remove $DST" >&2; ok=0; }
	fi
	if [ "$ok" = 1 ]; then
		if [ "$had_previous" = 1 ]; then
			if [ -n "$backup" ] && same_tree "$DST" "$backup/$NAME.kext"; then
				echo "   previous kext is back and matches the backup" >&2
			else
				echo "   the kext in place does not match the backup (${backup:-none})" >&2; ok=0
			fi
		else
			echo "   there was no kext before; VoodooHDA removed again" >&2
		fi
	fi
	rm -rf "$STAGE" 2>/dev/null || true
	if [ "$ok" = 1 ]; then
		if kmutil_update >&2; then
			echo "   kext collection rebuilt with the previous state" >&2; rm -f "$KMLOG"
		elif kdk_only "$KMLOG"; then
			echo "   kmutil cannot rebuild collections here (no KDK); the files are back as they were." >&2
			echo "   If macOS asks to allow the kext again: Privacy & Security > Allow, then reboot." >&2
			rm -f "$KMLOG"
		else
			echo "   kmutil failed while rolling back (log: $KMLOG)" >&2; ok=0
		fi
	fi
	if [ "$ok" = 1 ]; then phase=rolledback; return 0; fi
	phase=broken
	journal || true
	echo "   NOT verified - nothing else was deleted. Backup: ${backup:-none}." >&2
	echo "   The lock stays; fix the cause, then run: sudo bash $0 --recover" >&2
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
	broken|pending|recovering) ;;		# keep the lock (and .previous) for --recover / --finish
	*)		release_lock ;;
	esac
	exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- recover / finish
if [ "$MODE" = recover ] || [ "$MODE" = finish ]; then
	[ -z "$ARG" ] || fail "--$MODE takes no kext path"
	if [ ! -d "$LOCK" ] && [ ! -e "$PREV" ]; then
		say "nothing to recover"; exit 0
	fi
	take_over_lock
	phase=recovering		# until a branch below decides; an unexpected exit keeps the lock
	read_journal
	for s in "$LE"/."$NAME".kext.staging.*; do [ -e "$s" ] && rm -rf "$s"; done
	not_link "$DST"; not_link "$PREV"

	if [ "$MODE" = finish ]; then
		[ "$J_OK" = 1 ] && [ "$J_PHASE" = pending ] || { echo "error: no install is waiting for approval; use --recover" >&2; exit 3; }
		phase=pending
		say "== rebuilding the kext collection after approval..."
		if kmutil_update; then
			rm -f "$KMLOG"; rm -rf "$PREV"; phase='done'; release_lock
			say "OK: installed. Reboot to load it."; exit 0
		fi
		if kdk_only "$KMLOG"; then
			rm -f "$KMLOG"
			if auxkc_rebuilt; then
				rm -rf "$PREV"; phase='done'; release_lock
				say "OK: macOS rebuilt the kext collection after the install. Reboot if you have not yet."
				exit 0
			fi
			echo "The kext collection has not been rebuilt yet (kmutil has no KDK here, macOS does it)." >&2
			echo "Allow the kext in System Settings > Privacy & Security, reboot if asked, then run --finish again." >&2
			exit 2		# phase stays pending: lock and .previous are kept
		fi
		if needs_approval "$KMLOG"; then
			echo "macOS still asks for approval (log: $KMLOG). Allow it, then run --finish again." >&2
			exit 2		# phase stays pending: lock and .previous are kept
		fi
		echo "error: kmutil failed (log: $KMLOG)" >&2
		if rollback; then release_lock; exit 1; fi
		exit 3
	fi

	say "== recovering (journal: $([ "$J_OK" = 1 ] && echo "phase $J_PHASE, previous kext: $had_previous" || echo "missing or unreadable"))"
	if [ -d "$PREV" ]; then
		# the swap started: the previous kext is in .previous. Verify against the root backup, or,
		# without a journal, against a snapshot of .previous itself taken before anything moves.
		had_previous=1
		snap=""
		if [ "$J_OK" != 1 ] || [ -z "$backup" ] || [ ! -d "$backup/$NAME.kext" ]; then
			snap=$(mktemp -d "${TMPDIR:-/tmp}/voodoohda-recover.XXXXXX")
			ditto "$PREV" "$snap/$NAME.kext"
			backup="$snap"
		fi
		if rollback; then
			[ -z "$snap" ] || rm -rf "$snap"
			release_lock; say "OK: previous kext restored and verified. Reboot when convenient."; exit 0
		fi
		exit 3
	fi
	if [ "$J_OK" = 1 ] && [ "$had_previous" = 0 ] && [ -d "$DST" ]; then
		case "$J_PHASE" in
		swap2|kmutil|pending|broken)		# first install, the new kext is in place: remove it
			if rollback; then release_lock; say "OK: the new kext was removed again (there was none before)."; exit 0; fi
			exit 3 ;;
		esac
	fi
	if [ -d "$DST" ]; then
		# no .previous: either the swap never started, or it finished and only the cleanup was
		# missing. Nothing to roll back - keep what is installed and say so.
		v=$(plval "$DST" CFBundleVersion)
		say "   keeping the installed kext ($v); nothing was rolled back"
		if kmutil_update || kdk_only "$KMLOG"; then rm -f "$KMLOG"; phase='done'; release_lock; say "OK. Reboot when convenient."; exit 0; fi
		echo "error: kmutil failed (log: $KMLOG); nothing was deleted" >&2; phase=broken; exit 3
	fi
	if [ "$J_OK" = 1 ] && [ "$had_previous" = 1 ] && [ -n "$backup" ] && [ -d "$backup/$NAME.kext" ]; then
		say "   no kext in place: reinstalling the previous one from $backup"
		ditto "$backup/$NAME.kext" "$DST" && same_tree "$backup/$NAME.kext" "$DST" || { echo "error: restore from backup failed" >&2; phase=broken; exit 3; }
		if kmutil_update || kdk_only "$KMLOG"; then rm -f "$KMLOG"; phase='done'; release_lock; say "OK: previous kext restored. Reboot when convenient."; exit 0; fi
		echo "error: kmutil failed (log: $KMLOG)" >&2; phase=broken; exit 3
	fi
	if [ "$J_OK" = 1 ] && [ "$had_previous" = 0 ]; then
		phase='done'; release_lock; say "OK: nothing installed, as before."; exit 0
	fi
	echo "error: unclear state (no kext, no .previous, no usable journal). Nothing was changed; the lock stays." >&2
	echo "       Backups: $BKROOT and ~/$NAME-backup" >&2
	phase=broken; exit 3
fi

# ---------------------------------------------------------------- source
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -n "$ARG" ]; then SRC="$ARG"
elif [ -d "$HERE/$NAME.kext" ]; then SRC="$HERE/$NAME.kext"	# unzipped release: side by side
else SRC="$HERE/../build/$NAME.kext"; fi
[ -d "$SRC" ] || fail "$SRC not found - run ./build-kext.sh first, or pass the kext path"
[ ! -L "${SRC%/}" ] || fail "$SRC is a symbolic link; pass the real bundle"
SRC="$(cd "$SRC" && pwd -P)"
case "$SRC" in *"
"*) fail "the source path contains a newline" ;; esac
case "$SRC/" in "$LE"/*|"$BKROOT"/*) fail "the source must not be inside $LE or the backup area" ;; esac
check_bundle "$SRC" "$SRC"
ver=$(plval "$SRC" CFBundleVersion)
if [ "$TESTMODE" = 0 ]; then
	osv=$(sw_vers -productVersion)
	[ "${osv%%.*}" -ge 11 ] 2>/dev/null || fail "macOS $osv: this installer is for macOS 11 and later"
fi

# the user's copy of the backup: home from the directory service, never from the environment
USR="${SUDO_USER:-root}"
id -u "$USR" >/dev/null 2>&1 || fail "unknown user '$USR'"
if [ "$TESTMODE" = 1 ]; then UHOME="$PREFIX/home"
else UHOME=$(dscl . -read "/Users/$USR" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p'); fi
[ -n "$UHOME" ] && [ -d "$UHOME" ] && [ ! -L "$UHOME" ] || fail "cannot find the home directory of $USR"
UBK="$UHOME/$NAME-backup"

if [ "$MODE" = dry ]; then
	say "dry run - nothing is changed"
	say "  source   $SRC ($ver, signature OK, x86_64)"
	if [ -d "$DST" ]; then say "  target   $DST (now $(plval "$DST" CFBundleVersion))"; else say "  target   $DST (not installed yet)"; fi
	say "  backups  $BKROOT/ and $UBK/"
	[ ! -d "$LOCK" ] || say "  NOTE: $LOCK exists - an earlier run did not finish; use --recover (or --finish)"
	[ ! -e "$PREV" ] || say "  NOTE: $PREV exists - use --recover"
	exit 0
fi

# ---------------------------------------------------------------- lock, then look at the target
acquire_lock
not_link "$DST"; not_link "$PREV"; not_link "$STAGE"
[ ! -e "$PREV" ] || { echo "error: $PREV exists; run: sudo bash $0 --recover" >&2; release_lock; exit 3; }
if [ -e "$DST" ]; then
	[ -d "$DST" ] || fail "$DST exists but is not a directory"
	had_previous=1
	oldver=$(plval "$DST" CFBundleVersion); [ -n "$oldver" ] || oldver=unknown
else
	had_previous=0
fi
setphase_required start

# ---------------------------------------------------------------- 1. backups
if [ "$had_previous" = 1 ]; then
	safe=$(printf '%s' "$oldver" | tr -c 'A-Za-z0-9._-' '_')
	stamp="$(date +%Y%m%d-%H%M%S)"
	not_link "$PREFIX/Library/Application Support"
	mkdir -p "$BKROOT" && chmod 700 "$BKROOT" || fail "cannot create $BKROOT - nothing was changed"
	not_link "$BKROOT"
	backup=$(mktemp -d "$BKROOT/$NAME-$safe-$stamp.XXXX") || fail "cannot create a backup directory - nothing was changed"
	say "== backing up the installed $NAME $oldver -> $backup/$NAME.kext"
	if ! ditto "$DST" "$backup/$NAME.kext" || ! same_tree "$DST" "$backup/$NAME.kext"; then
		rm -rf "$backup"; backup=""
		fail "backup failed or does not match the installed kext - nothing was changed"
	fi
	say "   verified: $(find "$backup" -type f | wc -l | tr -d ' ') files identical"
	setphase_required start
	# your copy (convenience); the root copy above is the one recovery relies on
	not_link "$UBK"
	if { [ -d "$UBK" ] || mkdir -m 700 "$UBK"; } && ucopy=$(mktemp -d "$UBK/$NAME-$safe-$stamp.XXXX") &&
	   ditto "$backup/$NAME.kext" "$ucopy/$NAME.kext" && same_tree "$backup/$NAME.kext" "$ucopy/$NAME.kext"; then
		if [ "$USR" != root ]; then chown -R "$USR" "$ucopy" 2>/dev/null || true; chown "$USR" "$UBK" 2>/dev/null || true; fi
		say "   your copy: $ucopy/$NAME.kext"
	else
		warn "could not write the copy in $UBK (the root backup is complete)"
	fi
fi

# ---------------------------------------------------------------- 2. stage + verify
say "== installing $NAME $ver"
setphase_required staged
ditto "$SRC" "$STAGE"
same_tree "$SRC" "$STAGE" || fail "staged copy does not match $SRC - nothing was changed"
xattr -dr com.apple.quarantine "$STAGE" 2>/dev/null || true	# only the download flag, nothing else
chown -R root:wheel "$STAGE" 2>/dev/null || [ "$TESTMODE" = 1 ] || fail "chown failed - nothing was changed"
find "$STAGE" -type d -exec chmod 755 {} +
find "$STAGE" -type f -exec chmod 644 {} +
chmod 755 "$STAGE/Contents/MacOS/$NAME"
check_bundle "$STAGE" "staged copy"

# ---------------------------------------------------------------- 3. swap (journal on disk first)
setphase_required swap1
if [ "$had_previous" = 1 ]; then mv "$DST" "$PREV"; fi
setphase swap2
mv "$STAGE" "$DST"
touch "$LE"

# ---------------------------------------------------------------- 4. kext collection
setphase kmutil
say "== rebuilding the auxiliary kext collection (1-2 minutes)..."
if kmutil_update; then
	rm -f "$KMLOG"
	setphase 'done'			# committed: the new kext stays
	rm -rf "$PREV"
	say
	say "If macOS says 'System software was blocked': System Settings > Privacy & Security > Allow."
	say "Then REBOOT. Check afterwards: kextstat | grep $NAME   (should be $ver)"
	exit 0
fi

if kdk_only "$KMLOG"; then
	# kmutil cannot rebuild collections without a KDK; kernelmanagerd rebuilds the auxiliary one
	# after the user allows the kext. Keep .previous and the lock until --finish (or --recover).
	rm -f "$KMLOG"
	setphase pending
	touch "$MARK" 2>/dev/null || warn "could not write $MARK"
	say
	say "kmutil cannot rebuild kext collections on this Mac (no KDK for this macOS build); macOS"
	say "rebuilds the collection itself once the kext is allowed. Now:"
	say "  1. System Settings > Privacy & Security > Allow (if it asks), then REBOOT"
	say "  2. sudo bash $0 --finish     (checks that it was rebuilt and cleans up)"
	say "To go back to the previous kext instead: sudo bash $0 --recover"
	exit 2
fi
echo >&2
echo "error: kmutil failed. Full output: $KMLOG" >&2
if needs_approval "$KMLOG"; then
	# macOS wants the user's OK first. Keep .previous and the lock until --finish (or --recover).
	setphase pending
	echo "macOS asks for approval: System Settings > Privacy & Security > Allow, then run:" >&2
	echo "    sudo bash $0 --finish" >&2
	echo "To go back to the previous kext instead: sudo bash $0 --recover" >&2
	exit 2
fi
if rollback; then exit 1; fi
exit 3
