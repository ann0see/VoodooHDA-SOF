#!/bin/bash
# Tests for sof/linux-capture/sof-trace.sh against a fake Linux tree (sysfs, debugfs, /etc,
# firmware) and fake dmesg/ffmpeg/sha256sum/getent/timeout. Runs unprivileged on macOS or Linux;
# never touches the real kernel log, debug settings or microphone.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../sof/linux-capture/sof-trace.sh"
[ "$(id -u)" != 0 ] || { echo "run the tests as a normal user"; exit 1; }
T="$(mktemp -d -t softrace-test.XXXXXX)"
trap 'rm -rf "$T"' EXIT
B="$T/bin"; mkdir -p "$B"

cat > "$B/dmesg" <<'EOF'
#!/bin/bash
n=$(cat "$T_DMESG_COUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$T_DMESG_COUNT"
printf '[    1.0] boot line\n[    2.0] older line\n'
if [ "$n" -gt 1 ]; then
  printf '[   10.0] sof-audio-pci-intel-tgl: booting DSP firmware\n'
  printf '[   10.1] sof-audio-pci-intel-tgl: ipc tx      : 0x40020000: GLB_PM_MSG: CTX_RESTORE\n'
  printf '[   10.2] sof-audio-pci-intel-tgl: 4c 00 00 00 00 00 02 40\n'
fi
EOF
cat > "$B/ffmpeg" <<'EOF'
#!/bin/bash
echo call >> "$T_CALLS"
[ -z "${T_LOCK_IMR:-}" ] || chmod 444 "$T_LOCK_IMR"	# make the later restore of skip_imr_boot fail
[ "${T_FFMPEG:-ok}" != fail ] || { echo "ffmpeg: device busy" >&2; exit 1; }
out="${@: -1}"
python3 -I -c "import wave,sys; w=wave.open(sys.argv[1],'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000); w.writeframes(b'\0\0\0\0'*48000*4); w.close()" "$out"
if [ "${T_FFMPEG:-ok}" = trunc ]; then python3 -I -c "import os,sys; os.truncate(sys.argv[1], 44 + 4*48000)" "$out"; fi
EOF
cat > "$B/pw-record" <<'EOF'
#!/bin/bash
out="${@: -1}"
python3 -I -c "import wave,sys; w=wave.open(sys.argv[1],'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000); w.writeframes(b'\0\0\0\0'*48000*4); w.close()" "$out"
exit 124
EOF
printf '#!/bin/bash\nexit 1\n' > "$B/zstd"
printf '#!/bin/bash\nexec shasum -a 256 "$@"\n' > "$B/sha256sum"
printf '#!/bin/bash\necho "$2:x:501:20::$T_HOME:/bin/bash"\n' > "$B/getent"
cat > "$B/timeout" <<'EOF'
#!/bin/bash
while [ "${1#-}" != "$1" ]; do if [ "$1" = -k ]; then shift 2; else shift; fi; done
shift
exec "$@"
EOF
chmod +x "$B"/*

pass=0; failed=0
mkroot() {	# fresh fake system
	R="$T/root"; rm -rf "$R" "$T/dmesgcount"
	mkdir -p "$R/sys/bus/pci/devices/0000:00:1f.3/power" "$R/sys/bus/pci/drivers/sof-audio-pci-intel-tgl" \
		"$R/sys/module/snd_sof/parameters" "$R/sys/kernel/debug/sof" "$R/sys/kernel/debug/dynamic_debug" \
		"$R/etc/modprobe.d" "$R/lib/firmware/intel/sof" "$R/lib/firmware/intel/sof-tplg" "$R/sys/firmware/acpi/tables" "$R/home"
	ln -s ../../../bus/pci/drivers/sof-audio-pci-intel-tgl "$R/sys/bus/pci/devices/0000:00:1f.3/driver"
	echo suspended > "$R/sys/bus/pci/devices/0000:00:1f.3/power/runtime_status"
	echo 2560 > "$R/sys/module/snd_sof/parameters/sof_debug"
	echo 0 > "$R/sys/kernel/debug/sof/skip_imr_boot"
	printf '%s\n' 'sound/soc/sof/ipc3.c:10 [snd_sof]foo =_ "a"' 'sound/soc/sof/ipc3.c:20 [snd_sof]bar =p "b"' 'drivers/x/y.c:5 [other]baz =_ "c"' > "$R/sys/kernel/debug/dynamic_debug/control"
	echo fw > "$R/lib/firmware/intel/sof/sof-adl.ri"
	echo tplg > "$R/lib/firmware/intel/sof-tplg/sof-hda-generic-2ch.tplg"
	echo nhlt > "$R/sys/firmware/acpi/tables/NHLT"
}
run() { rc=0; rm -f "$T/calls"; out=$(env PATH="$B:$PATH" SOF_TRACE_TEST_ROOT="$R" T_DMESG_COUNT="$T/dmesgcount" T_HOME="$R/home" T_CALLS="$T/calls" NOAUDIO_WAIT=0 "$@" 2>&1) || rc=$?; }
DCF() { cat "$R/sys/kernel/debug/dynamic_debug/control"; }
check() { local n="$1"; shift; if [ "$1" = "$2" ]; then pass=$((pass + 1)); echo "ok    $n"; else failed=$((failed + 1)); echo "FAIL  $n: got '$1' want '$2'"; echo "$out" | sed 's/^/      | /'; fi; }
manifest() { cat "$R"/home/sof-ref/trace-*/MANIFEST.txt 2>/dev/null | sed -n 's/^status: *//p'; }

mkroot; run bash "$SCRIPT" collect
check "collect: complete"                  "$rc/$(manifest)" "0/COMPLETE"
check "collect: skip_imr_boot put back"    "$(cat "$R/sys/kernel/debug/sof/skip_imr_boot")" "0"
check "collect: only new kernel lines"     "$(grep -c 'older line' "$R"/home/sof-ref/trace-*/dmesg-trace.txt)" "0"
check "collect: IPC lines found"           "$(test -s "$(ls "$R"/home/sof-ref/trace-*/ipc-with-payload.txt)" && echo yes)" "yes"

check "dyndbg: off callsite switched off again" "$(DCF | grep -c '^file sound/soc/sof/ipc3.c line 10 -p$')" "1"
check "dyndbg: callsite that was on stays on"  "$(DCF | grep -c 'line 20 -p')/$(DCF | grep -c 'y.c line')" "0/0"
check "full sha256 in the manifest"           "$(grep -cE '^  [0-9a-f]{64}  ' "$R"/home/sof-ref/trace-*/MANIFEST.txt | tr -d ' ' | grep -v '^0$' | wc -l | tr -d ' ')" "1"

mkroot; run env T_LOCK_IMR="$R/sys/kernel/debug/sof/skip_imr_boot" bash "$SCRIPT" collect
check "restore fails -> PARTIAL restore (exit 2)" "$rc/$(manifest | grep -o restore)" "2/restore"

mkroot; run env T_FFMPEG=trunc bash "$SCRIPT" collect
check "truncated WAV is rejected"             "$rc/$(manifest | grep -o 'recording')" "2/recording"

mkroot; rm "$R/lib/firmware/intel/sof/sof-adl.ri"; echo zz > "$R/lib/firmware/intel/sof/sof-adl.ri.zst"; run bash "$SCRIPT" collect
check "failed decompress -> PARTIAL, no empty file" "$rc/$(manifest | grep -o firmware)/$(ls "$R"/home/sof-ref/trace-*/firmware/ | grep -c sof-adl || true)" "2/firmware/0"

mkroot; run env T_FFMPEG=fail bash "$SCRIPT" collect
check "PipeWire fallback (exit 124) accepted, marked unverified" "$rc/$(manifest | grep -o recording-source)/$(ls "$R"/home/sof-ref/trace-*/ | grep -c pipewire)" "2/recording-source/1"

mkroot; run bash "$SCRIPT" collect --no-audio
check "--no-audio never starts a recorder"    "$(test -e "$T/calls" && echo called || echo none)" "none"

mkroot; rm "$R/lib/firmware/intel/sof/sof-adl.ri"; run bash "$SCRIPT" collect
check "missing firmware -> PARTIAL (exit 2)" "$rc/$(manifest | cut -d: -f1)" "2/PARTIAL"

mkroot; rm "$B/pw-record"; run env T_FFMPEG=fail bash "$SCRIPT" collect
check "recording fails -> PARTIAL"         "$rc/$(manifest | grep -o 'recording' | head -1)" "2/recording"
cat > "$B/pw-record" <<'EOF'
#!/bin/bash
out="${@: -1}"
python3 -I -c "import wave,sys; w=wave.open(sys.argv[1],'wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000); w.writeframes(b'\0\0\0\0'*48000*4); w.close()" "$out"
exit 124
EOF
chmod +x "$B/pw-record"

mkroot; echo 0 > "$R/sys/module/snd_sof/parameters/sof_debug"; run bash "$SCRIPT" collect --no-audio
check "sof_debug not set -> PARTIAL"       "$rc/$(manifest | grep -o sof_debug)" "2/sof_debug"

mkroot; rm -r "$R/sys/kernel/debug/sof"; run bash "$SCRIPT" collect
check "no debugfs -> error, nothing made"  "$rc/$(ls "$R/home" | wc -l | tr -d ' ')" "1/0"

mkroot; run bash "$SCRIPT" collect --pci 'x;rm -rf /'
check "bad --pci refused"                  "$rc" "1"

mkroot; run bash "$SCRIPT" setup
check "setup writes the marked config"     "$rc/$(head -1 "$R/etc/modprobe.d/zz-sof-trace.conf")" "0/# written by VoodooHDA-SOF sof-trace.sh"
run bash "$SCRIPT" cleanup
check "cleanup removes it"                 "$rc/$(test -e "$R/etc/modprobe.d/zz-sof-trace.conf" && echo there || echo gone)" "0/gone"
run bash "$SCRIPT" setup; echo "options snd_hda_intel foo=1" >> "$R/etc/modprobe.d/zz-sof-trace.conf"; run bash "$SCRIPT" cleanup
check "cleanup leaves a file edited after setup alone" "$rc/$(test -e "$R/etc/modprobe.d/zz-sof-trace.conf" && echo there)" "1/there"

mkroot; echo "options snd_sof foo=1" > "$R/etc/modprobe.d/zz-sof-trace.conf"; run bash "$SCRIPT" setup
check "setup leaves a foreign file alone"  "$rc/$(cat "$R/etc/modprobe.d/zz-sof-trace.conf")" "1/options snd_sof foo=1"
run bash "$SCRIPT" cleanup
check "cleanup leaves a foreign file alone" "$rc/$(test -e "$R/etc/modprobe.d/zz-sof-trace.conf" && echo there)" "1/there"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
