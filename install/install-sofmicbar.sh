#!/bin/bash
# Install the SofMicBar menu bar app (noise-reduction slider + mute) into /Applications.
#
#   sudo bash install-sofmicbar.sh                       # unzipped SofMicBar.zip: the app next to it
#   sudo bash install/install-sofmicbar.sh               # repo: tools/SofMicBar/build/SofMicBar.app
#   sudo bash install/install-sofmicbar.sh PATH.app      # any copy
#   options: --no-launch (do not start it afterwards), --dry-run, --help
#   sudo bash install-sofmicbar.sh --recover   # after a crash or power loss during an install
#
# The new app is checked (bundle id, executable, x86_64, plist, signature), staged next to the old
# one, swapped in with two renames and checked again; if anything fails the old app is put back.
# Only the invoking user's running copy is asked to quit. The app runs as that user, never as root.
# "Start at login" is switched on from the app's menu (a per-user LaunchAgent, no admin needed).
# Remove: switch "Start at login" off, Quit, delete /Applications/SofMicBar.app.
#
# Exit codes: 0 installed (and started, unless --no-launch or no one is logged in) / recovered,
#             1 failed, the previous app (if any) is in place again and verified,
#             3 the previous state could not be verified: nothing else was deleted, the lock stays;
#               fix the cause and run --recover.
set -euo pipefail
umask 022

APP=SofMicBar
APP_ID=local.voodoohda.sofmicbar

say()  { echo "$*"; }
warn() { echo "warning: $*" >&2; }
fail() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

LAUNCH=1
DRY=0
RECOVER=0
ARG=""
while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help)	usage; exit 0 ;;
	--no-launch)	LAUNCH=0 ;;
	--dry-run)	DRY=1 ;;
	--recover)	RECOVER=1 ;;
	-*)		fail "unknown option $1 (see --help)" ;;
	*)		[ -z "$ARG" ] || fail "only one app path can be given"; ARG="$1" ;;
	esac
	shift
done

PREFIX=""
TESTMODE=0
if [ -n "${VOODOOHDA_TEST_ROOT:-}" ] && [ "$(id -u)" != 0 ]; then
	PREFIX="$VOODOOHDA_TEST_ROOT"; TESTMODE=1; LAUNCH=0
fi
[ "$TESTMODE" = 1 ] || [ "$(id -u)" = 0 ] || fail "run with sudo: sudo bash $0"

if [ "$TESTMODE" = 1 ]; then USR="$(id -un)"; else USR="${SUDO_USER:-}"; fi
[ -n "$USR" ] && [ "$USR" != root ] || fail "run it with sudo from your normal user account"
UID_N=$(id -u "$USR") || fail "unknown user '$USR'"

APPS="$PREFIX/Applications"
DST="$APPS/$APP.app"
PREV="$APPS/.$APP.app.previous"
STAGE="$APPS/.$APP.app.staging.$$"
LOCK="$APPS/.$APP.install.lock"
STATE="$LOCK/state"
same_tree() { diff -rq "$1" "$2" >/dev/null 2>&1; }
app_ok() {	# app_ok <bundle>: our app, intact signature
	[ -d "$1" ] && [ ! -L "$1" ] &&
	[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null || true)" = "$APP_ID" ] &&
	codesign -v "$1" 2>/dev/null
}
pstart() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//' || true; }
alive() {	# the process recorded in <dir> (pid + start time) still runs
	local pid st
	pid=$(cat "$1/pid" 2>/dev/null || true); st=$(cat "$1/start" 2>/dev/null || true)
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ "$(pstart "$pid")" = "$st" ]
}
mark() { echo $$ > "$1/pid"; pstart $$ > "$1/start"; }
release_lock() { rm -f "$LOCK/pid" "$LOCK/start" "$STATE"; rmdir "$LOCK" 2>/dev/null || true; }

# ---------------------------------------------------------------- recover
if [ "$RECOVER" = 1 ]; then
	[ -z "$ARG" ] || fail "--recover takes no app path"
	[ -d "$LOCK" ] || [ -e "$PREV" ] || { say "nothing to recover"; exit 0; }
	if [ -d "$LOCK" ]; then
		if alive "$LOCK"; then fail "an install is still running (pid $(cat "$LOCK/pid"))"; fi
		mkdir "$LOCK/recovering" 2>/dev/null || { alive "$LOCK/recovering" && fail "another recovery is running"; rm -rf "$LOCK/recovering"; mkdir "$LOCK/recovering"; }
		mark "$LOCK/recovering"; mark "$LOCK"; rm -rf "$LOCK/recovering"
	else
		mkdir "$LOCK" || fail "cannot create $LOCK"; mark "$LOCK"
	fi
	for st in "$APPS"/."$APP".app.staging.*; do [ -e "$st" ] && rm -rf "$st"; done
	if [ -d "$PREV" ]; then
		rm -rf "$DST" 2>/dev/null || true
		if [ ! -e "$DST" ] && mv "$PREV" "$DST" && app_ok "$DST"; then
			release_lock; say "OK: the previous app is back and verified"; exit 0
		fi
		echo "error: could not restore the previous app (it is in $PREV or $DST); the lock stays" >&2; exit 3
	fi
	# no .previous: the swap never started or it finished; never delete an app we cannot account for
	if [ -d "$DST" ]; then say "keeping the installed app; nothing was rolled back"; fi
	release_lock; say "OK"; exit 0
fi

# ---------------------------------------------------------------- source + checks
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -n "$ARG" ]; then SRC="$ARG"
elif [ -d "$HERE/$APP.app" ]; then SRC="$HERE/$APP.app"
else SRC="$HERE/../tools/SofMicBar/build/$APP.app"; fi
[ -d "$SRC" ] || fail "$SRC not found - run tools/SofMicBar/build.sh first, or pass the app path"
[ ! -L "${SRC%/}" ] || fail "$SRC is a symbolic link; pass the real bundle"
SRC="$(cd "$SRC" && pwd -P)"
case "$SRC/" in "$APPS"/.*) fail "the source must not be a staging copy in $APPS" ;; esac
[ "$SRC" != "$(cd "$APPS" 2>/dev/null && pwd -P)/$APP.app" ] || fail "the source is the installed app itself"

PL="$SRC/Contents/Info.plist"
EXE="$SRC/Contents/MacOS/$APP"
[ -f "$PL" ] && plutil -lint "$PL" >/dev/null 2>&1 || fail "$SRC: missing or invalid Info.plist"
plv() { /usr/libexec/PlistBuddy -c "Print :$1" "$PL" 2>/dev/null || true; }
[ "$(plv CFBundleIdentifier)" = "$APP_ID" ] || fail "$SRC is not SofMicBar (bundle id '$(plv CFBundleIdentifier)')"
[ "$(plv CFBundleExecutable)" = "$APP" ] || fail "$SRC: CFBundleExecutable is not $APP"
[ "$(plv CFBundlePackageType)" = APPL ] || fail "$SRC: CFBundlePackageType is not APPL"
[ -f "$EXE" ] || fail "$SRC has no executable"
file -b "$EXE" | grep -q 'Mach-O 64-bit executable x86_64' || fail "$EXE is not an x86_64 executable"
codesign -v "$SRC" 2>/dev/null || fail "$SRC: code signature is missing or broken"
[ -d "$APPS" ] && [ ! -L "$APPS" ] || fail "$APPS is missing or a symbolic link"

if [ "$DRY" = 1 ]; then
	say "dry run - nothing is changed"
	say "  source  $SRC ($(plv CFBundleShortVersionString), signature OK)"
	say "  target  $DST ($([ -d "$DST" ] && echo "replaces the installed app" || echo "new install"))"
	[ ! -d "$LOCK" ] || say "  NOTE: $LOCK exists - an earlier install did not finish; use --recover"
	[ ! -e "$PREV" ] || say "  NOTE: $PREV exists - use --recover"
	exit 0
fi

# ---------------------------------------------------------------- lock + cleanup
if ! mkdir "$LOCK" 2>/dev/null; then
	if alive "$LOCK"; then fail "another install is running (pid $(cat "$LOCK/pid"))"; fi
	echo "error: an earlier install did not finish. Run: sudo bash $0 --recover" >&2
	exit 3
fi
mark "$LOCK"
phase=locked		# locked staged swapped done | broken
was_running=0
restore() {	# 0 = previous state back and verified
	trap '' INT TERM
	if [ -d "$PREV" ]; then
		rm -rf "$DST" 2>/dev/null || true
		if [ ! -e "$DST" ] && mv "$PREV" "$DST" && app_ok "$DST"; then echo "   previous app restored and verified" >&2; return 0; fi
		echo "   could not restore the previous app (see $PREV / $DST)" >&2; return 1
	fi
	if [ "$had_previous" = 0 ]; then
		rm -rf "$DST" 2>/dev/null || true
		if [ ! -e "$DST" ]; then return 0; fi
		echo "   could not remove the new app $DST" >&2; return 1
	fi
	app_ok "$DST"		# swap never started: the old app must still be intact
}
on_exit() {
	local rc=$?
	trap - EXIT
	rm -rf "$STAGE" 2>/dev/null || true
	if [ "$phase" = swapped ]; then
		if restore; then rc=1; else rc=3; phase=broken; fi
	fi
	if [ "$rc" != 0 ] && [ "$was_running" = 1 ]; then
		echo "note: SofMicBar was quit for the install; open it again from /Applications" >&2
	fi
	if [ "$phase" = broken ]; then echo "The lock stays; fix the cause, then run: sudo bash $0 --recover" >&2
	else release_lock; fi
	exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM
[ ! -e "$PREV" ] || { echo "error: $PREV exists; run: sudo bash $0 --recover" >&2; phase=broken; exit 3; }
[ ! -L "$DST" ] || fail "$DST is a symbolic link; refusing"
if [ -e "$DST" ] && [ ! -d "$DST" ]; then fail "$DST exists but is not a directory"; fi

# ---------------------------------------------------------------- stage
had_previous=0
[ ! -d "$DST" ] || had_previous=1
echo "had_previous=$had_previous" > "$STATE" || fail "cannot write $STATE - nothing was changed"
phase=staged
ditto "$SRC" "$STAGE"
same_tree "$SRC" "$STAGE" || fail "staged copy does not match $SRC - nothing was changed"
xattr -dr com.apple.quarantine "$STAGE" 2>/dev/null || true	# only the download flag
if [ "$TESTMODE" = 0 ]; then chown -R root:wheel "$STAGE"; fi	# admin-owned, like other apps in /Applications
find "$STAGE" -type d -exec chmod 755 {} +
find "$STAGE" -type f -exec chmod 644 {} +
chmod 755 "$STAGE/Contents/MacOS/$APP"
app_ok "$STAGE" || fail "staged app fails the checks - nothing was changed"

# ---------------------------------------------------------------- quit the user's running copy
if [ "$TESTMODE" = 0 ] && pgrep -x -u "$UID_N" "$APP" >/dev/null 2>&1; then
	was_running=1
	launchctl asuser "$UID_N" sudo -u "$USR" osascript -e "tell application id \"$APP_ID\" to quit" >/dev/null 2>&1 || true
	for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x -u "$UID_N" "$APP" >/dev/null 2>&1 || break; sleep 0.5; done
	if pgrep -x -u "$UID_N" "$APP" >/dev/null 2>&1; then
		pkill -x -u "$UID_N" "$APP" || true
		sleep 1
		! pgrep -x -u "$UID_N" "$APP" >/dev/null 2>&1 || fail "$APP is still running for $USR - quit it and try again"
	fi
fi

# ---------------------------------------------------------------- swap + verify
phase=swapped
[ "$had_previous" = 0 ] || mv "$DST" "$PREV"
mv "$STAGE" "$DST"
same_tree "$SRC" "$DST" && codesign -v "$DST" 2>/dev/null || fail "installed app does not verify"
rm -rf "$PREV"
phase='done'
say "== installed: $DST"

# ---------------------------------------------------------------- start it as the user
if [ "$LAUNCH" = 1 ]; then
	console=$(stat -f %Su /dev/console 2>/dev/null || true)
	if [ "$console" != "$USR" ]; then
		say "== not started: $USR is not logged in at the screen (open it from /Applications later)"
	elif launchctl asuser "$UID_N" sudo -u "$USR" open "$DST"; then
		say "== started: microphone icon in the menu bar"
	else
		warn "installed, but it could not be started; open it from /Applications"
	fi
fi
exit 0
