#!/bin/bash
# Hermetic tests for install/install-kext.sh: a fake /Library/Extensions under a temp dir, a fake
# kmutil (and, for one case, a fake ditto) in PATH. Never touches the real system; runs unprivileged
# (the VOODOOHDA_TEST_* overrides are ignored by the installer when it runs as root).
#
#   tests/test-install-kext.sh [path/to/VoodooHDA.kext]     (default: build/VoodooHDA.kext)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="$HERE/../install/install-kext.sh"
KEXT="$(cd "${1:-$HERE/../build/VoodooHDA.kext}" && pwd)"
[ "$(id -u)" != 0 ] || { echo "run the tests as a normal user"; exit 1; }

T="$(mktemp -d -t voodoohda-test.XXXXXX)"
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/bin-ditto"

# fake kmutil: KM_MODE = ok | fail (every call) | fail1 (only the first call) | approve (every call)
#                        | mixed1 (approval text + a real error, first call) | term | kill
#                        | kdk (no KDK: what kmutil says on most systems without one, every call)
#                        | kdkerr1 (no KDK + a real error on the first call, then KDK only)
cat > "$T/bin/kmutil" <<'EOF'
#!/bin/bash
n=$(cat "$KM_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$KM_COUNT"
echo "fake kmutil call $n"
case "${KM_MODE:-ok}" in
ok)	exit 0 ;;
fail)	echo "Error: kext collection build failed (approval check skipped)"; exit 3 ;;
fail1)	[ "$n" -gt 1 ] && exit 0; echo "Error: kext collection build failed (approval check skipped)"; exit 3 ;;
approve) echo "Error: the extension org.voodoo.driver.VoodooHDA requires user approval"; exit 1 ;;
mixed1)	[ "$n" -gt 1 ] && exit 0
	echo "Error: the extension org.voodoo.driver.VoodooHDA requires user approval"
	echo "Error: link failed: undefined symbol _foo"; exit 1 ;;
term)	[ "$n" -gt 1 ] && exit 0; kill -TERM "$PPID"; sleep 1; exit 0 ;;
kdk|kdkerr1)
	echo "Missing Developer Kit: As of macOS 13.0, you will need to install a KDK matching your build 25G342 to rebuild kernel collections."
	echo "Warning: kmutil install's usage of --update-all is deprecated. Use kmutil create --update-all instead"
	echo "checking collections..."
	echo "warning: unable to create release extension manager, expect errors"
	[ "$KM_MODE" = kdkerr1 ] && [ "$n" = 1 ] && echo "Error: link failed: undefined symbol _foo"
	exit 71 ;;
kill)	kill -KILL "$PPID"; exit 0 ;;
esac
EOF
# fake ditto that corrupts the copy when it writes a backup
cat > "$T/bin-ditto/ditto" <<'EOF'
#!/bin/bash
/usr/bin/ditto "$@" || exit $?
case "${@: -1}" in */backups/*) echo corrupt >> "${@: -1}/Contents/Info.plist" ;; esac
EOF
chmod +x "$T/bin/kmutil" "$T/bin-ditto/ditto"

OLD="$T/old.kext"			# a different "installed" kext: same bundle, other version
ditto "$KEXT" "$OLD"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 0.0.1test" "$OLD/Contents/Info.plist"
codesign --force --sign - "$OLD" 2>/dev/null

pass=0; failed=0
R="$T/root"
LE="$R/Library/Extensions"
LOCK="$LE/.VoodooHDA.install.lock"
reset() {
	chmod -R u+w "$R" 2>/dev/null || true
	rm -rf "$R" "$T/kmcount"
	mkdir -p "$LE" "$R/home"
	[ "${1:-old}" = none ] || ditto "$OLD" "$LE/VoodooHDA.kext"
}
run() {		# run [ENV=..] -- args ; sets rc and out
	local envs=()
	while [ "$1" != -- ]; do envs+=("$1"); shift; done
	shift
	rc=0
	out=$(env PATH="$T/bin:$PATH" VOODOOHDA_TEST_ROOT="$R" KM_COUNT="$T/kmcount" ${envs[@]+"${envs[@]}"} \
		/bin/bash "$INSTALLER" "$@" 2>&1) || rc=$?
}
installed() {	# PlistBuddy prints "File Doesn't Exist" with exit 0, so check the file first
	if [ -f "$LE/VoodooHDA.kext/Contents/Info.plist" ]; then
		/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$LE/VoodooHDA.kext/Contents/Info.plist" 2>/dev/null || echo unreadable
	else echo none; fi
}
leftovers() { find "$LE" -maxdepth 1 -name '.VoodooHDA*' | wc -l | tr -d ' '; }
haslock() { if [ -d "$LOCK" ]; then echo lock; else echo nolock; fi; }
hasprev() { if [ -d "$LE/.VoodooHDA.kext.previous" ]; then echo prev; else echo noprev; fi; }
check() {	# check NAME CONDITION...
	local name="$1"; shift
	if "$@"; then pass=$((pass + 1)); echo "ok    $name"
	else failed=$((failed + 1)); echo "FAIL  $name (rc=$rc, installed=$(installed), leftovers=$(leftovers))"; echo "$out" | sed 's/^/      | /'; fi
}
NEW=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$KEXT/Contents/Info.plist")
is() { [ "$1" = "$2" ]; }
has() { grep -q -- "$1" <<<"$out"; }
fake_lock() {	# fake_lock DIR alive|dead
	mkdir -p "$1"
	if [ "$2" = alive ]; then echo $$ > "$1/pid"; ps -o lstart= -p $$ | sed 's/^ *//' > "$1/start"
	else echo 99999 > "$1/pid"; echo "Thu Jan  1 00:00:00 1970" > "$1/start"; fi
}

# ------------------------------------------------------------ normal paths
reset none; run -- "$KEXT"
check "first install"                         is "$rc/$(installed)/$(leftovers)" "0/$NEW/0"

reset; run -- "$KEXT"
check "update: installed, no leftovers"       is "$rc/$(installed)/$(leftovers)" "0/$NEW/0"
check "update: root backup verified"          test "$(find "$R/Library/Application Support/VoodooHDA-SOF/backups" -name Info.plist | wc -l | tr -d ' ')" = 1
check "update: user copy written"             test "$(find "$R/home/VoodooHDA-backup" -name Info.plist | wc -l | tr -d ' ')" = 1

reset; run -- "$KEXT" --dry-run
check "dry run changes nothing"               is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

# ------------------------------------------------------------ kmutil failures
reset; run KM_MODE=fail1 -- "$KEXT"
check "kmutil error -> rollback (exit 1)"     is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"
check "  'approval' inside a real error is not an approval request" has "previous kext is back"

reset; run KM_MODE=mixed1 -- "$KEXT"
check "approval text + real error -> rollback" is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"

reset; run KM_MODE=approve -- "$KEXT"
check "approval -> exit 2, new kext, lock + .previous kept" is "$rc/$(installed)/$(haslock)/$(hasprev)" "2/$NEW/lock/prev"
run -- "$KEXT"
check "  another install refuses (exit 3)"    is "$rc" 3
check "  ... and points to --finish"          has "finish"
run KM_MODE=approve -- --finish
check "  --finish, still not approved -> exit 2, kept" is "$rc/$(haslock)/$(hasprev)" "2/lock/prev"
rm -f "$T/kmcount"; run -- --finish
check "  --finish after approval -> done"     is "$rc/$(installed)/$(leftovers)" "0/$NEW/0"

reset; run KM_MODE=approve -- "$KEXT"; run -- --recover
check "approval pending, --recover -> previous back" is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

# no KDK: macOS rebuilds the collection itself after approval
AUX="$R/Library/KernelCollections/AuxiliaryKernelExtensions.kc"
reset; run KM_MODE=kdk -- "$KEXT"
check "no KDK -> exit 2, new kext, lock + .previous kept" is "$rc/$(installed)/$(haslock)/$(hasprev)" "2/$NEW/lock/prev"
check "  ... explains it and points to --finish" has "no KDK"
run KM_MODE=kdk -- --finish
check "  --finish before macOS rebuilt it -> exit 2, kept" is "$rc/$(haslock)/$(hasprev)" "2/lock/prev"
mkdir -p "$(dirname "$AUX")"; touch "$AUX"; touch -t 203001010000 "$AUX"
run KM_MODE=kdk -- --finish
check "  --finish after macOS rebuilt it -> done" is "$rc/$(installed)/$(leftovers)" "0/$NEW/0"

reset; run KM_MODE=kdk -- "$KEXT"; run KM_MODE=kdk -- --recover
check "no KDK, --recover -> previous back (exit 0)" is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

reset; run KM_MODE=kdkerr1 -- "$KEXT"
check "no KDK + real error -> rollback, verified (exit 1)" is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"

reset; run KM_MODE=kdk -- "$KEXT"; rm -f "$LOCK/installed-at"; run KM_MODE=kdk -- --finish
check "  --finish without the install mark -> still waiting" is "$rc/$(haslock)" "2/lock"

reset; run KM_MODE=term -- "$KEXT"
check "SIGTERM during kmutil -> rollback"     is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"

reset; run KM_MODE=fail -- "$KEXT"
check "rollback kmutil fails -> exit 3, lock kept" is "$rc/$(haslock)" "3/lock"
run -- "$KEXT"
check "  next install refuses (exit 3)"       is "$rc" 3
run -- --recover
check "  --recover keeps the verified old kext" is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

# ------------------------------------------------------------ crashes (SIGKILL = power loss)
reset; run KM_MODE=kill -- "$KEXT"
check "SIGKILL after swap leaves lock + .previous" is "$(haslock)/$(hasprev)" "lock/prev"
run -- "$KEXT"
check "  next install refuses (exit 3)"       is "$rc" 3
run -- --recover
check "  --recover restores old"              is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

reset none; run KM_MODE=kill -- "$KEXT"; run -- --recover
check "first install + SIGKILL, --recover removes the new kext" is "$rc/$(installed)/$(leftovers)" "0/none/0"

# ------------------------------------------------------------ recovery without a usable journal (K2-01)
reset; fake_lock "$LOCK" dead; run -- --recover
check "stale lock, no journal, kext in place -> kept" is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"
check "  says it kept it"                     has "keeping the installed kext"

reset; fake_lock "$LOCK" dead; printf 'version=9\nphase=swap2\nhad_previous=0\n' > "$LOCK/journal"; run -- --recover
check "unknown journal version -> kext kept"  is "$rc/$(installed)" "0/0.0.1test"

reset; fake_lock "$LOCK" dead; printf 'garbage\n' > "$LOCK/journal"; ditto "$OLD" "$LE/.VoodooHDA.kext.previous"
rm -rf "$LE/VoodooHDA.kext"; ditto "$KEXT" "$LE/VoodooHDA.kext"; run -- --recover
check "bad journal + .previous -> previous restored" is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

reset none; fake_lock "$LOCK" dead; run -- --recover
check "nothing anywhere, no journal -> exit 3, nothing touched" is "$rc/$(haslock)" "3/lock"

# ------------------------------------------------------------ journal write failures (fail closed)
for ph in start staged swap1; do
	reset; run VOODOOHDA_TEST_FAIL_JOURNAL=$ph -- "$KEXT"
	check "journal write fails at $ph -> nothing changed" is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"
done

# ------------------------------------------------------------ concurrency
reset; fake_lock "$LOCK" alive; run -- "$KEXT"
check "second concurrent install stops"       is "$rc/$(installed)" "1/0.0.1test"
check "  ... and says why"                    has "another install is running"
run -- --recover
check "recover while an install runs stops"   is "$rc/$(installed)/$(haslock)" "1/0.0.1test/lock"
reset; fake_lock "$LOCK" dead; fake_lock "$LOCK/recovering" alive; run -- --recover
check "second concurrent recovery stops"      is "$rc" 1

# ------------------------------------------------------------ inputs
reset; run PATH="$T/bin-ditto:$T/bin:$PATH" -- "$KEXT"
check "corrupt backup -> nothing changed"     is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"

reset; ditto "$KEXT" "$T/bad.kext"; /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.example.x" "$T/bad.kext/Contents/Info.plist"
run -- "$T/bad.kext"
check "wrong bundle id refused"               is "$rc/$(installed)" "1/0.0.1test"

reset; ln -s "$KEXT" "$T/link.kext"; run -- "$T/link.kext"
check "symlinked source refused"              is "$rc/$(installed)" "1/0.0.1test"

reset; rm -rf "$LE/VoodooHDA.kext"; echo x > "$LE/VoodooHDA.kext"; run -- "$KEXT"
check "target that is a file is refused"      is "$rc/$(cat "$LE/VoodooHDA.kext")" "1/x"

reset; ditto "$KEXT" "$T/rel.kext"; rc=0
out=$(cd "$T" && env PATH="$T/bin:$PATH" VOODOOHDA_TEST_ROOT="$R" KM_COUNT="$T/kmcount" /bin/bash "$INSTALLER" ./rel.kext 2>&1) || rc=$?
check "relative source path"                  is "$rc/$(installed)" "0/$NEW"

reset; mkdir -p "$T/zip"; rm -rf "$T/zip/VoodooHDA.kext"; ditto "$KEXT" "$T/zip/VoodooHDA.kext"; cp "$INSTALLER" "$T/zip/install-kext.sh"; rc=0
out=$(cd "$T/zip" && env PATH="$T/bin:$PATH" VOODOOHDA_TEST_ROOT="$R" KM_COUNT="$T/kmcount" /bin/bash install-kext.sh 2>&1) || rc=$?
check "release zip layout (no argument)"      is "$rc/$(installed)" "0/$NEW"

reset; run -- "$KEXT"
perm=$(stat -f '%Lp' "$LE/VoodooHDA.kext/Contents/Info.plist")/$(stat -f '%Lp' "$LE/VoodooHDA.kext/Contents/MacOS/VoodooHDA")
check "permissions 644 data / 755 executable" is "$perm" "644/755"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
