#!/bin/bash
# Hermetic tests for install/install-kext.sh: a fake /Library/Extensions under a temp dir, a fake
# kmutil (and, for one case, a fake ditto) in PATH. Never touches the real system; runs unprivileged
# (VOODOOHDA_TEST_ROOT is ignored by the installer when it runs as root).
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

# fake kmutil: KM_MODE = ok | fail (every call) | fail1 (only the first call) | approve | term | kill
cat > "$T/bin/kmutil" <<'EOF'
#!/bin/bash
n=$(cat "$KM_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$KM_COUNT"
echo "fake kmutil call $n"
case "${KM_MODE:-ok}" in
ok)	exit 0 ;;
fail)	echo "Error: kext collection build failed (approval check skipped)"; exit 3 ;;
fail1)	[ "$n" -gt 1 ] && exit 0; echo "Error: kext collection build failed (approval check skipped)"; exit 3 ;;
approve) echo "Error: the extension org.voodoo.driver.VoodooHDA requires user approval"; exit 1 ;;
term)	[ "$n" -gt 1 ] && exit 0; kill -TERM "$PPID"; sleep 1; exit 0 ;;
kill)	kill -KILL "$PPID"; exit 0 ;;
esac
EOF
# fake ditto that corrupts the copy when it writes a backup
cat > "$T/bin-ditto/ditto" <<'EOF'
#!/bin/bash
/usr/bin/ditto "$@" || exit $?
case "${@: -1}" in */VoodooHDA-backup/*) echo corrupt >> "${@: -1}/Contents/Info.plist" ;; esac
EOF
chmod +x "$T/bin/kmutil" "$T/bin-ditto/ditto"

OLD="$T/old.kext"			# a different "installed" kext: same bundle, other version
ditto "$KEXT" "$OLD"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 0.0.1test" "$OLD/Contents/Info.plist"
codesign --force --sign - "$OLD" 2>/dev/null

pass=0; failed=0
R="$T/root"
reset() {
	chmod -R u+w "$R" 2>/dev/null || true
	rm -rf "$R" "$T/kmcount"
	mkdir -p "$R/Library/Extensions" "$R/home"
	[ "${1:-old}" = none ] || ditto "$OLD" "$R/Library/Extensions/VoodooHDA.kext"
}
run() {		# run [ENV=..] -- args ; sets rc and out
	local envs=()
	while [ "$1" != -- ]; do envs+=("$1"); shift; done
	shift
	rc=0
	out=$(env PATH="$T/bin:$PATH" VOODOOHDA_TEST_ROOT="$R" KM_COUNT="$T/kmcount" ${envs[@]+"${envs[@]}"} \
		/bin/bash "$INSTALLER" "$@" 2>&1) || rc=$?
}
installed() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$R/Library/Extensions/VoodooHDA.kext/Contents/Info.plist" 2>/dev/null || echo none; }
leftovers() { ls -a "$R/Library/Extensions" | grep -c '^\.VoodooHDA' || true; }
check() {	# check NAME CONDITION...
	local name="$1"; shift
	if "$@"; then pass=$((pass + 1)); echo "ok    $name"
	else failed=$((failed + 1)); echo "FAIL  $name (rc=$rc, installed=$(installed), leftovers=$(leftovers))"; echo "$out" | sed 's/^/      | /'; fi
}
NEW=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$KEXT/Contents/Info.plist")
is() { [ "$1" = "$2" ]; }

reset none; run -- "$KEXT"
check "first install"                         is "$rc/$(installed)/$(leftovers)" "0/$NEW/0"

reset; run -- "$KEXT"
check "update: installed, no leftovers"       is "$rc/$(installed)/$(leftovers)" "0/$NEW/0"
check "update: verified backup kept"          test "$(find "$R/home/VoodooHDA-backup" -name Info.plist | wc -l | tr -d ' ')" = 1

reset; run -- "$KEXT" --dry-run
check "dry run changes nothing"               is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

reset; run KM_MODE=fail1 -- "$KEXT"
check "kmutil error -> rollback (exit 1)"     is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"
check "  error text with 'approval' is not taken for an approval request" grep -q "previous kext is back" <<<"$out"

reset; run KM_MODE=approve -- "$KEXT"
check "approval -> keep new kext (exit 2)"    is "$rc/$(installed)/$(leftovers)" "2/$NEW/0"

reset; run KM_MODE=term -- "$KEXT"
check "SIGTERM during kmutil -> rollback"     is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"

reset; run KM_MODE=fail -- "$KEXT" ; 		# fail -> rollback's kmutil fails too
check "rollback kmutil fails -> exit 3, lock kept" is "$rc/$(test -d "$R/Library/Extensions/.VoodooHDA.install.lock" && echo lock)" "3/lock"
run -- "$KEXT"
check "  next install refuses (exit 3)"       is "$rc" 3
run -- --recover
check "  --recover restores old (exit 0)"     is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

reset; run KM_MODE=kill -- "$KEXT"
check "SIGKILL after swap leaves lock + .previous" test "$(leftovers)" -ge 2
run -- "$KEXT"
check "  next install refuses (exit 3)"       is "$rc" 3
run -- --recover
check "  --recover restores old"              is "$rc/$(installed)/$(leftovers)" "0/0.0.1test/0"

reset; mkdir "$R/Library/Extensions/.VoodooHDA.install.lock"; echo $$ > "$R/Library/Extensions/.VoodooHDA.install.lock/pid"
run -- "$KEXT"
check "second concurrent run stops"           is "$rc/$(installed)" "1/0.0.1test"
grep -q "another install is running" <<<"$out" || { failed=$((failed + 1)); echo "FAIL  concurrent message"; }

reset; run PATH="$T/bin-ditto:$T/bin:$PATH" -- "$KEXT"
check "corrupt backup -> nothing changed"     is "$rc/$(installed)/$(leftovers)" "1/0.0.1test/0"

reset; ditto "$KEXT" "$T/bad.kext"; /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.example.x" "$T/bad.kext/Contents/Info.plist"
run -- "$T/bad.kext"
check "wrong bundle id refused"               is "$rc/$(installed)" "1/0.0.1test"

reset; ln -s "$KEXT" "$T/link.kext"; run -- "$T/link.kext"
check "symlinked source refused"              is "$rc/$(installed)" "1/0.0.1test"

reset; ditto "$KEXT" "$T/rel.kext"; rc=0
out=$(cd "$T" && env PATH="$T/bin:$PATH" VOODOOHDA_TEST_ROOT="$R" KM_COUNT="$T/kmcount" /bin/bash "$INSTALLER" ./rel.kext 2>&1) || rc=$?
check "relative source path"                  is "$rc/$(installed)" "0/$NEW"

reset; mkdir -p "$T/zip"; rm -rf "$T/zip/VoodooHDA.kext"; ditto "$KEXT" "$T/zip/VoodooHDA.kext"; cp "$INSTALLER" "$T/zip/install-kext.sh"; rc=0
out=$(cd "$T/zip" && env PATH="$T/bin:$PATH" VOODOOHDA_TEST_ROOT="$R" KM_COUNT="$T/kmcount" /bin/bash install-kext.sh 2>&1) || rc=$?
check "release zip layout (no argument)"      is "$rc/$(installed)" "0/$NEW"

reset; run -- "$KEXT"
perm=$(stat -f '%Lp' "$R/Library/Extensions/VoodooHDA.kext/Contents/Info.plist")/$(stat -f '%Lp' "$R/Library/Extensions/VoodooHDA.kext/Contents/MacOS/VoodooHDA")
check "permissions 644 data / 755 executable" is "$perm" "644/755"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
