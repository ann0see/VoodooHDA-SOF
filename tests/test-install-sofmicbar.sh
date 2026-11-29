#!/bin/bash
# Hermetic tests for install/install-sofmicbar.sh (fake /Applications under a temp dir; the app is
# never started or quit in test mode). Runs unprivileged.
#   tests/test-install-sofmicbar.sh [path/to/SofMicBar.app]   (default: tools/SofMicBar/build/SofMicBar.app)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="$HERE/../install/install-sofmicbar.sh"
APPSRC="$(cd "${1:-$HERE/../tools/SofMicBar/build/SofMicBar.app}" && pwd)"
[ "$(id -u)" != 0 ] || { echo "run the tests as a normal user"; exit 1; }

T="$(mktemp -d -t sofmicbar-test.XXXXXX)"
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
R="$T/root"
mkdir -p "$T/bin-mv"
# fake mv: only the FIRST mv into Applications/SofMicBar.app (staging -> target) is affected:
#   MV_MODE=fail2 -> it fails; kill2 -> the installer is SIGKILLed there. Later mvs (restore) work.
cat > "$T/bin-mv/mv" <<'EOF'
#!/bin/bash
case "${@: -1}" in */Applications/SofMicBar.app)
	n=$(cat "$MV_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$MV_COUNT"
	if [ "$n" = 1 ]; then
		case "${MV_MODE:-}" in
		fail2) echo "mv: simulated failure" >&2; exit 1 ;;
		kill2) kill -KILL "$PPID"; exit 1 ;;
		esac
	fi ;;
esac
exec /bin/mv "$@"
EOF
chmod +x "$T/bin-mv/mv"
OLD="$T/old.app"
ditto "$APPSRC" "$OLD"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 0.0.1test" "$OLD/Contents/Info.plist"
codesign --force --sign - "$OLD" 2>/dev/null

pass=0; failed=0
reset() { chmod -R u+w "$R" 2>/dev/null || true; rm -rf "$R"; mkdir -p "$R/Applications"; [ "${1:-old}" = none ] || ditto "$OLD" "$R/Applications/SofMicBar.app"; }
run() { rc=0; out=$(env VOODOOHDA_TEST_ROOT="$R" /bin/bash "$INSTALLER" "$@" 2>&1) || rc=$?; }
runmv() { local m="$1"; shift; rc=0; out=$(env PATH="$T/bin-mv:$PATH" MV_MODE="$m" MV_COUNT="$T/mvcount" VOODOOHDA_TEST_ROOT="$R" /bin/bash "$INSTALLER" "$@" 2>&1) || rc=$?; rm -f "$T/mvcount"; }
lockdir() { if [ -d "$R/Applications/.SofMicBar.install.lock" ]; then echo lock; else echo nolock; fi; }
ver() {	# PlistBuddy prints "File Doesn't Exist" with exit 0, so check the file first
	local pl="$R/Applications/SofMicBar.app/Contents/Info.plist"
	if [ -f "$pl" ]; then /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$pl" 2>/dev/null || echo unreadable; else echo none; fi
}
left() { ls -a "$R/Applications" | grep -c '^\.SofMicBar' || true; }
check() { local n="$1"; shift; if [ "$1" = "$2" ]; then pass=$((pass + 1)); echo "ok    $n"; else failed=$((failed + 1)); echo "FAIL  $n: got '$1' want '$2'"; echo "$out" | sed 's/^/      | /'; fi; }
NEW=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APPSRC/Contents/Info.plist")

reset none; run "$APPSRC";              check "first install"            "$rc/$(ver)/$(left)" "0/$NEW/0"
reset;      run "$APPSRC";              check "update"                   "$rc/$(ver)/$(left)" "0/$NEW/0"
reset;      run --dry-run "$APPSRC";    check "dry run changes nothing"  "$rc/$(ver)/$(left)" "0/0.0.1test/0"
reset; ditto "$APPSRC" "$T/bad.app"; /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.example.x" "$T/bad.app/Contents/Info.plist"
run "$T/bad.app";                       check "wrong bundle id refused"  "$rc/$(ver)" "1/0.0.1test"
reset; ditto "$APPSRC" "$T/unsigned.app"; echo x >> "$T/unsigned.app/Contents/MacOS/SofMicBar"
run "$T/unsigned.app";                  check "broken signature refused" "$rc/$(ver)" "1/0.0.1test"
reset; L="$R/Applications/.SofMicBar.install.lock"; mkdir "$L"; echo $$ > "$L/pid"; ps -o lstart= -p $$ | sed 's/^ *//' > "$L/start"
run "$APPSRC";                          check "concurrent run stops"     "$rc/$(ver)" "1/0.0.1test"
run --recover;                          check "recover while an install runs stops" "$rc/$(ver)" "1/0.0.1test"
reset; mkdir "$L"; echo 99999 > "$L/pid"
run "$APPSRC";                          check "stale lock -> exit 3, use --recover" "$rc/$(ver)" "3/0.0.1test"
run --recover;                          check "  --recover keeps the installed app" "$rc/$(ver)/$(left)" "0/0.0.1test/0"
reset; runmv fail2 "$APPSRC";           check "mv into place fails -> old app back" "$rc/$(ver)/$(left)" "1/0.0.1test/0"
reset none; runmv fail2 "$APPSRC";      check "first install, mv fails -> nothing left" "$rc/$(ver)/$(left)" "1/none/0"
reset; runmv kill2 "$APPSRC";           check "SIGKILL mid-swap leaves lock + .previous" "$(lockdir)/$(test -d "$R/Applications/.SofMicBar.app.previous" && echo prev)" "lock/prev"
run --recover;                          check "  --recover restores the old app" "$rc/$(ver)/$(left)" "0/0.0.1test/0"
reset; run "$R/Applications/SofMicBar.app"; check "source = target refused" "$rc/$(ver)" "1/0.0.1test"
reset; mkdir -p "$T/zip"; rm -rf "$T/zip/SofMicBar.app"; ditto "$APPSRC" "$T/zip/SofMicBar.app"; cp "$INSTALLER" "$T/zip/"
rc=0; out=$(cd "$T/zip" && env VOODOOHDA_TEST_ROOT="$R" /bin/bash install-sofmicbar.sh 2>&1) || rc=$?
check "zip layout (no argument)"        "$rc/$(ver)" "0/$NEW"
reset; run "$APPSRC"
check "permissions 644 / 755"           "$(stat -f '%Lp' "$R/Applications/SofMicBar.app/Contents/Info.plist")/$(stat -f '%Lp' "$R/Applications/SofMicBar.app/Contents/MacOS/SofMicBar")" "644/755"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
