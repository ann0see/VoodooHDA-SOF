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
# fully linked, checked and signed kext replaces build/VoodooHDA.kext: publishing takes a lock,
# keeps the previous kext next to it (outside the work dir) until the new one is in place and
# verified, and puts it back if that fails. build/VoodooHDA.kext.build-info records what the kext
# was built from. Parallel builds publish one after the other; the last one to publish wins.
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
# a publish that was cut short (power loss) leaves the previous kext as build/.VoodooHDA.kext.old.*
if [ ! -e "$KEXT_OUT" ]; then
	for o in "$OUTDIR"/.VoodooHDA.kext.old.*; do
		[ -d "$o" ] || continue
		mv "$o" "$KEXT_OUT" && echo "note: restored the previous build from an interrupted publish ($o)"
		break
	done
fi

# ---------------------------------------------------------------- preflight
case "$SOF_LANG" in en) LANGDEF=0 ;; tr) LANGDEF=1 ;; *) die "SOF_LANG must be en or tr" ;; esac
# goes into C source and Info.plist: digits and dots, optionally a letter+digits suffix (3.6.9d19)
printf '%s' "$KEXT_VERSION" | grep -Eq '^[0-9]{1,4}(\.[0-9]{1,4}){0,2}([a-z]{1,2}[0-9]{1,4})?$' ||
	die "KEXT_VERSION '$KEXT_VERSION' is not like 3.6.9 or 3.6.9d19"
[ "$(uname -s)" = Darwin ] || die "this builds a macOS kext; run it on macOS"
for t in xcrun xxd python3 shasum awk sed plutil codesign file uname date; do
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
REPLAY_TOOL="$ROOT/sof/replay_tool.py"
[ -f "$REPLAY_TOOL" ] || die "$REPLAY_TOOL missing"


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
# The driver uses fixed replay indices (VoodooHDASof.cpp / .h): sof/replay_tool.py checks the whole
# contract (types, command words, sizes, patched fields; offsets read from VoodooHDASof.h) and writes
# the table from the checked snapshot.
python3 -I "$REPLAY_TOOL" generate "$RJ" "$SRC/VoodooHDASof.h" "$WORK/sof_replay.cpp"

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

# ---------------------------------------------------------------- build record (written next to the kext)
FWSHA=$(shasum -a 256 "$FW" | awk '{print $1}')
RJSHA=$(shasum -a 256 "$RJ" | awk '{print $1}')
{
  echo "kext:          $BUNDLE_ID $KEXT_VERSION ($BUILD_ID-$SOF_LANG)"
  echo "built:         $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(uname -sr)"
  echo "sdk:           $(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo ?) ($SDK)"
  echo "clang:         $(xcrun clang --version | head -1)"
  echo "min macOS:     $MIN_OS (deployment target only; tested on macOS 26 Tahoe)"
  echo "language:      $SOF_LANG"
  echo "firmware:      sof-adl.ri sha256 $FWSHA"
  echo "ipc replay:    ipc-replay.json sha256 $RJSHA ($(sed -n "s/^PROFILE = '\(.*\)'$/\1/p" "$REPLAY_TOOL"))"
  echo "kext binary:   sha256 $(shasum -a 256 "$EXE" | awk '{print $1}')"
} > "$WORK/build-info"

# ---------------------------------------------------------------- publish: replace the last good kext only now
PLOCK="$OUTDIR/.publish.lock"
for _ in $(seq 1 120); do			# parallel builds publish one after the other
  if mkdir "$PLOCK" 2>/dev/null; then echo $$ > "$PLOCK/pid"; break; fi
  lp=$(cat "$PLOCK/pid" 2>/dev/null || true)
  if [ -n "$lp" ] && ! kill -0 "$lp" 2>/dev/null; then rm -rf "$PLOCK"; continue; fi
  sleep 0.5
done
[ -d "$PLOCK" ] && [ "$(cat "$PLOCK/pid" 2>/dev/null)" = $$ ] || die "could not get $PLOCK (another build publishing?)"
OLD="$OUTDIR/.VoodooHDA.kext.old.$$"		# outside $WORK: the EXIT trap never deletes it
trap 'rm -rf "$WORK"; [ "$(cat "$PLOCK/pid" 2>/dev/null)" != $$ ] || rm -rf "$PLOCK"' EXIT
rm -rf "$OLD"
if [ -e "$KEXT_OUT" ]; then mv "$KEXT_OUT" "$OLD" || die "cannot move the previous kext aside"; fi
if mv "$KEXT" "$KEXT_OUT" && codesign -v "$KEXT_OUT" 2>/dev/null &&
   [ "$(/usr/libexec/PlistBuddy -c "Print :VoodooSofBuild" "$KEXT_OUT/Contents/Info.plist" 2>/dev/null)" = "$BUILD_ID-$SOF_LANG" ]; then
  rm -rf "$OLD"
  mv "$WORK/build-info" "$OUTDIR/VoodooHDA.kext.build-info"
else
  rm -rf "$KEXT_OUT"
  [ ! -e "$OLD" ] || mv "$OLD" "$KEXT_OUT"
  die "publishing the new kext failed; the previous one is back in place"
fi
echo "OK: $KEXT_OUT ($KEXT_VERSION, SOF_LANG=$SOF_LANG, $BUILD_ID)"
