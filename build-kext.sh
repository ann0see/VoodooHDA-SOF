#!/bin/bash
# Build VoodooHDA.kext with the Command Line Tools only (no Xcode needed).
# Mirrors tranc/VoodooHDA_BS.xcodeproj (Release): same sources, flags, Info.plist.
#
#   ./build-kext.sh                 # -> build/VoodooHDA.kext
#   KEXT_VERSION=3.6.9 ./build-kext.sh
#   SOF_LANG=tr ./build-kext.sh     # Turkish names for the SOF microphone devices
#
# The SOF part needs sof/firmware/sof-adl.ri and sof/ipc-replay.json (checked against
# sof/SHA256SUMS and, for the replay, against what the driver expects); see sof/README.md.
#
# Order: tool and input checks first, then a private snapshot of the SOF data (the bytes that
# were checked are the bytes that get embedded), then the build in build/.work.<pid>. Only a
# fully linked, checked and signed kext replaces build/VoodooHDA.kext, so a failed build never
# destroys the last good one. Several builds can run at once; the last one to finish wins.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SRC="$ROOT/tranc"
OUTDIR="$ROOT/build"
KEXT_OUT="$OUTDIR/VoodooHDA.kext"

BUNDLE_ID=org.voodoo.driver.VoodooHDA
KEXT_VERSION="${KEXT_VERSION:-3.6.9}"
SOF_LANG="${SOF_LANG:-en}"
SOFDIR="${SOFDIR:-$ROOT/sof}"
MIN_OS=10.13

die() { echo "error: $*" >&2; exit 1; }

# ---------------------------------------------------------------- preflight
case "$SOF_LANG" in en) LANGDEF=0 ;; tr) LANGDEF=1 ;; *) die "SOF_LANG must be en or tr" ;; esac
# goes into C source and Info.plist: digits and dots, optionally a letter+digits suffix (3.6.9d19)
printf '%s' "$KEXT_VERSION" | grep -Eq '^[0-9]{1,4}(\.[0-9]{1,4}){0,2}([a-z]{1,2}[0-9]{1,4})?$' ||
	die "KEXT_VERSION '$KEXT_VERSION' is not like 3.6.9 or 3.6.9d19"
[ "$(uname -s)" = Darwin ] || die "this builds a macOS kext; run it on macOS"
for t in xcrun xxd python3 shasum awk sed plutil codesign file; do
	command -v "$t" >/dev/null 2>&1 || die "$t not found (install the Command Line Tools: xcode-select --install)"
done
[ -x /usr/libexec/PlistBuddy ] || die "/usr/libexec/PlistBuddy not found"
xcrun -f clang >/dev/null 2>&1 || die "clang not found (xcode-select --install)"
xcrun -f nm >/dev/null 2>&1 || die "nm not found (xcode-select --install)"

SDK="${SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
KHDR="$SDK/System/Library/Frameworks/Kernel.framework/Headers"
[ -d "$KHDR" ] || die "Kernel.framework headers not found in $SDK"
# the kext C++ runtime of the clang that is actually used
CC_KEXT="$(xcrun clang -print-resource-dir)/lib/darwin/libclang_rt.cc_kext.a"
[ -f "$CC_KEXT" ] || die "$CC_KEXT not found"
[ -f "$SOFDIR/SHA256SUMS" ] || die "$SOFDIR/SHA256SUMS not found (see sof/README.md)"

WORK="$OUTDIR/.work.$$"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUTDIR"
rm -rf "$WORK"
mkdir -p "$WORK/data" "$WORK/obj"
OBJ="$WORK/obj"
KEXT="$WORK/VoodooHDA.kext"

# ---------------------------------------------------------------- SOF data: snapshot, hash, contract
# <path relative to $SOFDIR>: copy it into the private snapshot and check the copy's SHA-256
snapshot() {
	local want have
	want=$(awk -v f="$1" '$2==f{print $1}' "$SOFDIR/SHA256SUMS")
	[ -n "$want" ] || die "$1 is not listed in $SOFDIR/SHA256SUMS"
	cp "$SOFDIR/$1" "$WORK/data/$(basename "$1")" 2>/dev/null || die "$SOFDIR/$1 missing (see sof/README.md)"
	have=$(shasum -a 256 "$WORK/data/$(basename "$1")" | awk '{print $1}')
	[ "$want" = "$have" ] || die "$SOFDIR/$1: SHA-256 mismatch (see sof/README.md)"
}
snapshot firmware/sof-adl.ri
snapshot ipc-replay.json
FW="$WORK/data/sof-adl.ri"
RJ="$WORK/data/ipc-replay.json"
MAXMSG=$(sed -n 's/^#define SOF_IPC_MSG_MAX_SIZE[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$SRC/VoodooHDASof.h")
[ -n "$MAXMSG" ] || die "SOF_IPC_MSG_MAX_SIZE not found in VoodooHDASof.h"

# The driver uses fixed replay indices (VoodooHDASof.cpp / .h): check the data before it is built in.
python3 -I - "$RJ" "$WORK/sof_replay.cpp" "$MAXMSG" <<'PY'
import json, re, sys
src, dst, maxmsg = sys.argv[1], sys.argv[2], int(sys.argv[3])
def die(msg):
    sys.stderr.write('error: ipc-replay.json: %s\n' % msg)
    sys.exit(1)
try:
    with open(src) as f:
        msgs = json.load(f)
except ValueError as e:
    die('not valid JSON (%s)' % e)
if not isinstance(msgs, list):
    die('the top level must be a list')
# what the driver expects at its fixed indices (count, type, cmd)
EXPECT_COUNT = 32
FIXED = {0: ('CTX_RESTORE', None), 9: ('SET_VALUE', None), 10: ('SET_VALUE', None),
         19: ('PIPE_COMPLETE', None), 20: ('PCM_PARAMS', 0x60010000), 21: ('TRIG_START', None),
         22: ('TRIG_STOP', None), 23: ('PCM_FREE', None), 31: ('PIPE_FREE', None)}
if len(msgs) != EXPECT_COUNT:
    die('%d messages, the driver expects %d (fixed indices in VoodooHDASof.cpp)' % (len(msgs), EXPECT_COUNT))
out = ['/* generated from sof/ipc-replay.json */', '#include "VoodooHDASof.h"']
rows = []
for i, m in enumerate(msgs):
    if not isinstance(m, dict):
        die('message %d is not an object' % i)
    for k in ('seq', 'cmd', 'size', 'type', 'payload'):
        if k not in m:
            die('message %d has no "%s"' % (i, k))
    if not isinstance(m['seq'], int) or m['seq'] != i:
        die('message %d: seq is %r' % (i, m['seq']))
    if not isinstance(m['cmd'], str) or not re.match(r'^0x[0-9a-fA-F]{1,8}$', m['cmd']):
        die('message %d: cmd %r is not a 32-bit hex number' % (i, m['cmd']))
    cmd = int(m['cmd'], 16)
    if not isinstance(m['size'], int) or not 8 <= m['size'] <= maxmsg:
        die('message %d: size %r outside 8..%d' % (i, m['size'], maxmsg))
    if not isinstance(m['type'], str) or not re.match(r'^[A-Z][A-Z0-9_]{0,31}$', m['type']):
        die('message %d: type %r' % (i, m['type']))
    if not isinstance(m['payload'], str) or not re.match(r'^([0-9a-fA-F]{2})*$', m['payload']):
        die('message %d: payload is not hex' % i)
    p = bytes.fromhex(m['payload'])
    if len(p) != m['size'] - 8:
        die('message %d: payload %d bytes, size says %d' % (i, len(p), m['size'] - 8))
    if i in FIXED:
        want_type, want_cmd = FIXED[i]
        if m['type'] != want_type:
            die('message %d is %s, the driver expects %s there' % (i, m['type'], want_type))
        if want_cmd is not None and cmd != want_cmd:
            die('message %d: cmd 0x%08x, expected 0x%08x' % (i, cmd, want_cmd))
    out.append('static const UInt8 p%d[] = { %s };' % (i, ', '.join('0x%02x' % b for b in p)))
    rows.append('\t{ 0x%08xU, %dU, p%d, "%s" },' % (cmd, m['size'], i, m['type']))
out.append('extern "C" {')
out.append('extern __attribute__((visibility("hidden"))) const SofReplayMsg gSofReplay[] = {')
out.extend(rows)
out.append('};')
out.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofReplayCount = %d;' % len(msgs))
out.append('}')
with open(dst, 'w') as f:
    f.write('\n'.join(out) + '\n')
PY

# ---------------------------------------------------------------- compile
# Same as the Xcode kext template + project settings (OTHER_CFLAGS, -O3, fast-math, LTO).
# -fno-stack-protector: kexts have no stack-protector runtime to link against (as in the Xcode project).
COMMON=(
  -arch x86_64 -isysroot "$SDK" -mmacosx-version-min=$MIN_OS
  -mkernel -nostdinc -fno-builtin -fno-common
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT
  -I"$KHDR" -I"$SDK/System/Library/Frameworks/Kernel.framework/PrivateHeaders" -I"$SRC"
  -O3 -ffast-math -flto
  -fno-stack-protector -DMULTICHANNEL -DDP_AUDIO -msse4 -DSOF_LANG_TR=$LANGDEF
  -Wall -Wextra -Wno-unused-parameter
)
CXXFLAGS=(-x c++ -std=gnu++17 -fapple-kext -fno-rtti -fno-exceptions -fno-asynchronous-unwind-tables)
CFLAGS=(-x c -std=gnu11)

# source  extra-flags (per-file COMPILER_FLAGS from the project)
SOURCES=(
  "AppleAudioClip.cpp|-Wno-unused-function -fvisibility=hidden"
  "TigerAdditionals.cpp|"
  "PCMBlitterLib.cpp|-fvisibility=hidden"
  "VoodooHDAFramebufferNotifier.cpp|"
  "AppleALCPinConfigs.cpp|"
  "Parser.cpp|"
  "VoodooHDADevice.cpp|"
  "VoodooHDAEngine.cpp|"
  "VoodooHDAUserClient.cpp|"
  "Tables.c|"
  "PCMBlitterLibX86.cpp|-fvisibility=hidden"
  "VoodooHDASof.cpp|"
  "VoodooHDASofEngine.cpp|-Wno-deprecated-declarations -Wno-inconsistent-missing-override"
  # RNNoise v0.1.1 (BSD-3-Clause), kernel build: no fast-math (NaN checks), no libm, no VLAs.
  # Upstream code, warnings silenced (-w) to keep our own warnings readable.
  "rnnoise/denoise.c|-fno-fast-math -fno-math-errno -w"
  "rnnoise/rnn.c|-fno-fast-math -fno-math-errno -w"
  "rnnoise/rnn_data.c|-w"
  "rnnoise/pitch.c|-fno-fast-math -fno-math-errno -w"
  "rnnoise/celt_lpc.c|-fno-fast-math -fno-math-errno -w"
  "rnnoise/kiss_fft.c|-fno-fast-math -fno-math-errno -w"
)

objs=()
for entry in "${SOURCES[@]}"; do
  f="${entry%%|*}"; extra="${entry#*|}"
  o="$OBJ/${f%.*}.o"
  mkdir -p "$(dirname "$o")"
  if [[ "$f" == *.c ]]; then lang=("${CFLAGS[@]}"); else lang=("${CXXFLAGS[@]}"); fi
  echo "  CC  $f"
  # shellcheck disable=SC2086
  xcrun clang "${lang[@]}" "${COMMON[@]}" $extra -c "$SRC/$f" -o "$o"
  objs+=("$o")
done

# Embedded SOF firmware (sof-bin v2.2.x/sof-v2.2/intel-signed/sof-adl.ri), from the checked snapshot
have=$(shasum -a 256 "$FW" | awk '{print $1}')
{
  echo "/* generated from sof-adl.ri sha256 $have */"
  echo "__attribute__((visibility(\"hidden\"), aligned(16))) const unsigned char gSofFirmware[] = {"
  xxd -i < "$FW"
  echo "};"
  echo "__attribute__((visibility(\"hidden\"))) const unsigned int gSofFirmwareSize = sizeof(gSofFirmware);"
} > "$OBJ/sof_firmware.c"
echo "  CC  sof_firmware.c ($(wc -c < "$FW" | tr -d ' ') bytes)"
xcrun clang "${CFLAGS[@]}" -arch x86_64 -isysroot "$SDK" -mmacosx-version-min=$MIN_OS -mkernel \
  -nostdinc -O0 -c "$OBJ/sof_firmware.c" -o "$OBJ/sof_firmware.o"
objs+=("$OBJ/sof_firmware.o")

echo "  CC  sof_replay.cpp"
mv "$WORK/sof_replay.cpp" "$OBJ/sof_replay.cpp"
xcrun clang "${CXXFLAGS[@]}" "${COMMON[@]}" -c "$OBJ/sof_replay.cpp" -o "$OBJ/sof_replay.o"
objs+=("$OBJ/sof_replay.o")

# kmod_info (what Xcode generates as <product>_info.c); KEXT_VERSION was checked above
cat > "$OBJ/kmod_info.c" <<EOF
#include <mach/mach_types.h>
extern kern_return_t _start(kmod_info_t *ki, void *data);
extern kern_return_t _stop(kmod_info_t *ki, void *data);
__attribute__((visibility("default"))) KMOD_EXPLICIT_DECL($BUNDLE_ID, "$KEXT_VERSION", _start, _stop)
__private_extern__ kmod_start_func_t *_realmain = 0;
__private_extern__ kmod_stop_func_t *_antimain = 0;
__private_extern__ int _kext_apple_cc = __APPLE_CC__;
EOF
echo "  CC  kmod_info.c"
xcrun clang -x c -arch x86_64 -isysroot "$SDK" -mmacosx-version-min=$MIN_OS -mkernel -nostdinc \
  -DKERNEL -DKERNEL_PRIVATE -I"$KHDR" -c "$OBJ/kmod_info.c" -o "$OBJ/kmod_info.o"

mkdir -p "$KEXT/Contents/MacOS"
EXE="$KEXT/Contents/MacOS/VoodooHDA"
echo "  LD  VoodooHDA"
xcrun clang -arch x86_64 -isysroot "$SDK" -mmacosx-version-min=$MIN_OS -flto \
  -nostdlib -Xlinker -kext -Xlinker -no_source_version -Xlinker -dead_strip \
  -L"$SDK/usr/lib" -lkmodc++ "${objs[@]}" "$OBJ/kmod_info.o" -lkmod "$CC_KEXT" \
  -o "$EXE"

# ---------------------------------------------------------------- checks on the binary
file -b "$EXE" | grep -q 'Mach-O 64-bit kext bundle x86_64' || die "$EXE is not an x86_64 kext bundle"
# Our own symbols must never be left undefined (kext linking defers them to load time)
xcrun nm -u "$EXE" > "$WORK/undef.txt" || die "nm failed on $EXE"
if grep -E '_gSof|VoodooHDASof|_rnnk|_rnn_|_rnnoise|_celt|_compute_rnn' "$WORK/undef.txt"; then
  die "unresolved SOF symbols above"
fi

# ---------------------------------------------------------------- Info.plist
P="$KEXT/Contents/Info.plist"
sed -e "s/\${EXECUTABLE_NAME}/VoodooHDA/; s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$BUNDLE_ID/; s/\${PRODUCT_NAME}/VoodooHDA/" \
    -e "s/\$(MARKETING_VERSION)/$KEXT_VERSION/; s/\$(CURRENT_PROJECT_VERSION)/$KEXT_VERSION/" \
    "$SRC/Info.plist" > "$P"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MIN_OS" "$P"
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" -c "Add :CFBundleSupportedPlatforms:0 string MacOSX" "$P"
if BUILD_ID=$(cd "$ROOT" && git rev-parse --short HEAD 2>/dev/null); then
  # tracked changes or new files in anything that goes into the kext
  if [ -n "$(cd "$ROOT" && git status --porcelain -- tranc sof build-kext.sh 2>/dev/null)" ]; then
    BUILD_ID="$BUILD_ID-dirty"
  fi
else
  BUILD_ID=nogit
fi
/usr/libexec/PlistBuddy -c "Add :VoodooSofBuild string $BUILD_ID-$SOF_LANG" "$P"
if grep -Eq '\$\(|\$\{' "$P"; then die "unsubstituted variable in Info.plist"; fi
plutil -lint "$P" >/dev/null || die "Info.plist does not lint"
pv() { /usr/libexec/PlistBuddy -c "Print :$1" "$P" 2>/dev/null || true; }
[ "$(pv CFBundleIdentifier)" = "$BUNDLE_ID" ] || die "Info.plist: CFBundleIdentifier"
[ "$(pv CFBundleExecutable)" = VoodooHDA ] || die "Info.plist: CFBundleExecutable"
[ "$(pv CFBundleVersion)" = "$KEXT_VERSION" ] || die "Info.plist: CFBundleVersion"

# ---------------------------------------------------------------- sign (ad hoc: local use, not a distribution signature)
if ! sigout=$(codesign --force --sign - "$KEXT" 2>&1); then
  echo "$sigout" >&2
  die "codesign failed"
fi
codesign -v "$KEXT" 2>/dev/null || die "codesign verification failed"

# ---------------------------------------------------------------- publish: replace the last good kext only now
rm -rf "$WORK/previous.kext"
[ ! -e "$KEXT_OUT" ] || mv "$KEXT_OUT" "$WORK/previous.kext"
mv "$KEXT" "$KEXT_OUT"
echo "OK: $KEXT_OUT ($KEXT_VERSION, SOF_LANG=$SOF_LANG, $BUILD_ID)"
