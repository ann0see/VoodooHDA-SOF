#!/bin/bash
# Reference capture for the VoodooHDA SOF/DMIC port. Run it on Linux, on the same laptop, with
# the stock SOF driver (snd_sof_pci_intel_tgl) working.
#
#   sudo bash sof-trace.sh setup     # 1) enable IPC payload dumps, then REBOOT
#   sudo bash sof-trace.sh collect   # 2) after the reboot: cold-boot DSP trace + 4 s DMIC capture
#   sudo bash sof-trace.sh cleanup   # 3) remove the debug option (reboot when convenient)
#   sudo bash sof-trace.sh status    #    show what is set up
#
# Options (or the environment variables PCI / DMIC / REC_SECONDS):
#   --pci 0000:00:1f.3    the audio controller (lspci -D | grep -i audio)
#   --dmic hw:0,6         the ALSA DMIC capture device (arecord -l)
#   --seconds 4           length of the test recording
#   --no-audio            record nothing. Then nothing wakes the DSP either: when it says
#                         "runtime_status: suspended", start any recording or playback yourself
#                         within a few seconds, or the trace will be empty (PARTIAL)
#
# setup writes /etc/modprobe.d/zz-sof-trace.conf (snd_sof sof_debug=0xA00 = IPC success logs +
# IPC payload hexdumps) and refuses to overwrite a file it did not write. collect forces a full
# (non-IMR) firmware load, records from the internal mic and saves the new kernel log lines plus
# the firmware/topology/NHLT in ~/sof-ref/trace-<date>.XXXX/, with a MANIFEST.txt that says what
# was captured and whether the capture is COMPLETE or PARTIAL. Everything collect changes
# (dynamic debug, skip_imr_boot) is put back afterwards, also on Ctrl-C; the kernel log is not cleared.
# Then: python3 -I sof_ipc_extract.py dmesg-trace.txt ipc-replay.json
#
# The output contains your kernel log, ACPI tables and a short recording from your microphone.
# Look through it before you share it; nothing is uploaded anywhere.
#
# Exit codes: 0 done (collect: COMPLETE), 1 error (nothing changed), 2 collect finished PARTIAL.
set -euo pipefail
umask 077

PCI="${PCI:-0000:00:1f.3}"
DMIC="${DMIC:-hw:0,6}"
SECONDS_REC="${REC_SECONDS:-4}"	# not $SECONDS: bash keeps its own counter there
AUDIO=1
CMD=""
die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
	case "$1" in
	setup|collect|cleanup|status) CMD="$1" ;;
	--pci)		PCI="${2:-}"; shift ;;
	--dmic)		DMIC="${2:-}"; shift ;;
	--seconds)	SECONDS_REC="${2:-}"; shift ;;
	--no-audio)	AUDIO=0 ;;
	-h|--help)	usage; exit 0 ;;
	*)		die "unknown argument $1 (see --help)" ;;
	esac
	shift
done
[ -n "$CMD" ] || { usage; exit 1; }

# tests run unprivileged against a fake tree (sysfs, debugfs, /etc); ignored as root
R=""
if [ -n "${SOF_TRACE_TEST_ROOT:-}" ] && [ "$(id -u)" != 0 ]; then R="$SOF_TRACE_TEST_ROOT"
else [ "$(id -u)" = 0 ] || die "run with sudo"; fi

CONF="$R/etc/modprobe.d/zz-sof-trace.conf"
MARK="# written by VoodooHDA-SOF sof-trace.sh"
SOFDBG_PARAM="$R/sys/module/snd_sof/parameters/sof_debug"
DBGFS="$R/sys/kernel/debug"
DC="$DBGFS/dynamic_debug/control"
SKIP_IMR="$DBGFS/sof/skip_imr_boot"
MODULES="snd_sof snd_sof_intel_hda_common snd_sof_intel_hda snd_sof_pci snd_sof_utils snd_sof_intel_hda_mlink snd_hda_ext_core"

CONF_BODY="options snd_sof sof_debug=0xA00"
# ours = exactly what setup wrote; a file someone edited afterwards is left alone
ours() { [ -f "$CONF" ] && [ "$(cat "$CONF")" = "$(printf '%s\n%s' "$MARK" "$CONF_BODY")" ]; }

case "$CMD" in
# ------------------------------------------------------------------ setup
setup)
	if [ -e "$CONF" ] && ! ours; then die "$CONF exists and was not written by this script (or was edited); leaving it alone"; fi
	other=$(grep -rls 'sof_debug' "$R/etc/modprobe.d" 2>/dev/null | grep -vxF "$CONF" || true)
	[ -z "$other" ] || echo "warning: sof_debug is also set in: $other" >&2
	mkdir -p "$(dirname "$CONF")"
	tmp=$(mktemp "$CONF.XXXXXX")
	printf '%s\n%s\n' "$MARK" "$CONF_BODY" > "$tmp"
	chmod 644 "$tmp"
	mv "$tmp" "$CONF"
	echo "wrote $CONF"
	echo ">>> reboot now, then: sudo bash $0 collect"
	;;

# ------------------------------------------------------------------ cleanup
cleanup)
	if ours; then rm -f "$CONF" && echo "removed $CONF (normal again after the next boot)"
	elif [ -e "$CONF" ]; then die "$CONF was not written by this script, or was edited since; leaving it alone"
	else echo "nothing to clean up"; fi
	;;

# ------------------------------------------------------------------ status
status)
	echo "modprobe option: $( (ours && echo "set ($CONF)") || echo "not set" )"
	echo "sof_debug now:   $(cat "$SOFDBG_PARAM" 2>/dev/null || echo "snd_sof not loaded")"
	echo "skip_imr_boot:   $(cat "$SKIP_IMR" 2>/dev/null || echo "n/a (debugfs?)")"
	;;

# ------------------------------------------------------------------ collect
collect)
	# --- checks first: nothing is changed if one fails
	printf '%s' "$PCI" | grep -Eq '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$' || die "--pci '$PCI' is not like 0000:00:1f.3"
	PDEV="$R/sys/bus/pci/devices/$PCI"
	[ -d "$PDEV" ] || die "no PCI device $PCI (lspci -D | grep -i audio)"
	drv=$(basename "$(readlink "$PDEV/driver" 2>/dev/null || echo none)")
	case "$drv" in *sof*) ;; *) die "$PCI is driven by '$drv', not SOF (snd_sof_pci_intel_*)" ;; esac
	printf '%s' "$SECONDS_REC" | grep -Eq '^[1-9][0-9]?$' || die "--seconds must be 1..99"
	for t in dmesg sha256sum python3 getent; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done
	if [ "$AUDIO" = 1 ]; then
		printf '%s' "$DMIC" | grep -Eq '^(plug)?hw:[0-9A-Za-z_]+,[0-9]+$' || die "--dmic '$DMIC' is not like hw:0,6"
		command -v ffmpeg >/dev/null 2>&1 || command -v pw-record >/dev/null 2>&1 || die "neither ffmpeg nor pw-record found (or use --no-audio)"
		command -v timeout >/dev/null 2>&1 || die "timeout not found"
	fi
	[ -w "$SKIP_IMR" ] || die "$SKIP_IMR not available: is debugfs mounted (mount -t debugfs none /sys/kernel/debug) and SOF loaded?"
	[ -w "$DC" ] || die "$DC not available (dynamic debug support missing in this kernel?)"
	dbg=$(cat "$SOFDBG_PARAM" 2>/dev/null || echo 0)
	printf '%s' "$dbg" | grep -Eq '^(0x[0-9a-fA-F]+|[0-9]+)$' || dbg=0
	dbgn=$((dbg))		# decimal or 0x...
	partial=""
	note() { partial="$partial $1"; echo "warning: $2" >&2; }
	[ $((dbgn & 0xA00)) = $((0xA00)) ] || note sof_debug "sof_debug is $dbg, not 0xA00 - run setup and reboot first; IPC payloads will be missing"

	LOCKD="$R/run/sof-trace.lock"
	mkdir -p "$R/run"
	if ! mkdir "$LOCKD" 2>/dev/null; then
		lp=$(cat "$LOCKD/pid" 2>/dev/null || true)
		if [ -n "$lp" ] && kill -0 "$lp" 2>/dev/null; then die "another collect is running (pid $lp)"; fi
		rm -rf "$LOCKD"; mkdir "$LOCKD" || die "cannot create $LOCKD"
	fi
	echo $$ > "$LOCKD/pid"

	OWNER="${SUDO_USER:-$(id -un)}"
	if [ -n "$R" ]; then UHOME="$R/home"; else UHOME=$(getent passwd "$OWNER" | cut -d: -f6); fi
	[ -n "$UHOME" ] && [ -d "$UHOME" ] || die "no home directory for $OWNER"
	REF="$UHOME/sof-ref"
	[ ! -L "$REF" ] || die "$REF is a symbolic link; refusing"
	if [ ! -d "$REF" ]; then mkdir -m 700 "$REF"; [ -n "$R" ] || chown "$OWNER": "$REF"; fi
	OUT=$(mktemp -d "$REF/trace-$(date +%Y%m%d-%H%M%S).XXXX")
	cd "$OUT"
	echo "output: $OUT"

	# --- what we change, so that exactly that is put back
	imr_old=$(cat "$SKIP_IMR")
	DD_OFF="$OUT/.dyndbg-was-off"		# callsites of our modules that had no 'p' before
	touch "$DD_OFF"
	restored=0
	restore() {	# put back exactly what we changed; prints and counts what could not be restored
		local err=0 f l
		[ "$restored" = 0 ] || return 0
		restored=1
		if [ "$imr_changed" = 1 ]; then
			if ! echo "$imr_old" > "$SKIP_IMR" 2>/dev/null || [ "$(cat "$SKIP_IMR" 2>/dev/null)" != "$imr_old" ]; then
				echo "error: could not put skip_imr_boot back to $imr_old: echo $imr_old > $SKIP_IMR" >&2; err=$((err + 1))
			fi
		fi
		while read -r f l; do
			[ -n "$f" ] || continue
			echo "file $f line $l -p" >> "$DC" 2>/dev/null || { echo "error: could not switch dynamic debug off again for $f:$l" >&2; err=$((err + 1)); }
		done < "$DD_OFF"
		rm -f "$DD_OFF"
		if [ -z "$R" ]; then chown -R "$OWNER": "$OUT" 2>/dev/null || { echo "warning: could not give $OUT to $OWNER" >&2; }; fi
		rm -rf "$LOCKD"
		restore_errors=$err
		return 0
	}
	imr_changed=0
	restore_errors=0
	finished=0
	on_exit() {
		restore
		if [ "$finished" = 0 ]; then
			echo "status:        INTERRUPTED (restore errors: $restore_errors)" > "$OUT/MANIFEST.txt" 2>/dev/null || true
			echo "collect did not finish; partial files are in $OUT" >&2
		fi
	}
	trap on_exit EXIT
	trap 'exit 130' INT TERM

	# --- reference files to carry over to macOS (plain or compressed, either firmware dir)
	mkdir -p firmware
	fetch() {	# fetch <relative path under the firmware dir> <name>; 0 only for a non-empty copy
		local d f out="firmware/$2"
		for d in "$R/lib/firmware" "$R/usr/lib/firmware"; do
			f="$d/$1"
			if [ -f "$f" ]; then
				cp -L "$f" "$out" && [ -s "$out" ] && return 0
			elif [ -f "$f.zst" ] && command -v zstd >/dev/null; then
				zstd -dcq "$f.zst" > "$out" && [ -s "$out" ] && return 0
			elif [ -f "$f.xz" ] && command -v xz >/dev/null; then
				xz -dc "$f.xz" > "$out" && [ -s "$out" ] && return 0
			else
				continue
			fi
			rm -f "$out"
			echo "warning: copying/decompressing $f failed" >&2
			return 1
		done
		return 1
	}
	fetch intel/sof/sof-adl.ri sof-adl.ri || note firmware "intel/sof/sof-adl.ri not found, not copied, or compressed without zstd/xz"
	fetch intel/sof-tplg/sof-hda-generic-2ch.tplg sof-hda-generic-2ch.tplg || note topology "sof-hda-generic-2ch.tplg not found or not copied (another topology on this laptop? see dmesg)"
	if [ -r "$R/sys/firmware/acpi/tables/NHLT" ]; then cp "$R/sys/firmware/acpi/tables/NHLT" firmware/NHLT.aml || note nhlt "NHLT could not be copied"
	else echo "note: no NHLT table (fine on some machines)"; fi

	# --- dynamic debug for the SOF modules. Remember every callsite that was off, switch the modules
	# on, and later switch exactly those callsites off again (the ones that were on stay on).
	modre=$(echo $MODULES | tr ' ' '|')
	grep -E "^[^ ]+:[0-9]+ \[($modre)\]" "$DC" 2>/dev/null | awk '{ split($1, a, ":"); fl = $3; if (fl !~ /^=/) fl = $4; if (fl !~ /p/) print a[1], a[2] }' > "$DD_OFF" || true
	for m in $MODULES; do
		echo "module $m +p" >> "$DC" 2>/dev/null || note dyndbg "dynamic debug could not be enabled for $m"
	done
	echo 1 > "$SKIP_IMR" || die "could not write $SKIP_IMR"		# full firmware download on the next DSP boot
	imr_changed=1

	echo "-> waiting for the DSP to runtime-suspend (stay quiet)..."
	st=""
	for _ in $(seq 1 30); do
		st=$(cat "$PDEV/power/runtime_status" 2>/dev/null || echo unknown)
		[ "$st" = suspended ] && break
		sleep 1
	done
	echo "runtime_status: $st"
	[ "$st" = suspended ] || note cold "the DSP did not runtime-suspend within 30 s; the next boot may not be a full (cold) firmware load"

	# kernel log: keep the full log before, and take only the lines that come after it
	dmesg > dmesg-before.txt
	nbefore=$(wc -l < dmesg-before.txt)
	lastline=$(tail -n 1 dmesg-before.txt)

	rec_src=none
	if [ "$AUDIO" = 0 ]; then
		echo "-> --no-audio: start any recording or playback NOW (e.g. arecord -d 3 /dev/null); waiting ${NOAUDIO_WAIT:-10} s"
		sleep "${NOAUDIO_WAIT:-10}"
		rec_src="none (--no-audio)"
	fi
	if [ "$AUDIO" = 1 ]; then
		echo "-> recording $SECONDS_REC s from $DMIC: talk / snap your fingers"
		wav_ok() {	# 48 kHz, 2 ch, 16 bit; the PCM data really there; 90 %..200 % of the asked length
			python3 -I - "$1" "$SECONDS_REC" <<'PY'
import sys, wave
try:
    w = wave.open(sys.argv[1], 'rb')
    secs = int(sys.argv[2])
    if (w.getframerate(), w.getnchannels(), w.getsampwidth()) != (48000, 2, 2):
        sys.exit(1)
    n = w.getnframes()
    data = w.readframes(n)
    real = len(data) // 4
    sys.exit(0 if real == n and 0.9 * 48000 * secs <= real <= 2 * 48000 * secs else 1)
except Exception:
    sys.exit(1)
PY
		}
		if command -v ffmpeg >/dev/null; then
			for args in "-sample_rate 48000 -ch_layout stereo" "-sample_rate 48000 -channels 2"; do
				rm -f rec.tmp.wav
				# shellcheck disable=SC2086
				timeout -k 3 $((SECONDS_REC + 10)) ffmpeg -hide_banner -loglevel error -f alsa $args -i "$DMIC" \
					-t "$SECONDS_REC" -c:a pcm_s16le -y rec.tmp.wav 2>> ffmpeg.log || true
				if wav_ok rec.tmp.wav; then mv rec.tmp.wav dmic.wav; rec_src="ALSA $DMIC via ffmpeg"; break; fi
			done
		fi
		if [ "$rec_src" = none ] && command -v pw-record >/dev/null; then
			# PipeWire runs as the user, who cannot write into the root-only output dir: record into a
			# directory of theirs, then move it in. Which source it records is not known (default source).
			if [ -n "$R" ]; then udir=$(mktemp -d); else udir=$(sudo -u "$OWNER" mktemp -d); fi
			rc=0
			if [ -n "$R" ]; then
				timeout -k 2 "$SECONDS_REC" pw-record --rate 48000 --channels 2 --format s16 "$udir/rec.wav" 2>> pwrecord.log || rc=$?
			else
				sudo -u "$OWNER" XDG_RUNTIME_DIR="/run/user/$(id -u "$OWNER")" \
					timeout -k 2 "$SECONDS_REC" pw-record --rate 48000 --channels 2 --format s16 "$udir/rec.wav" 2>> pwrecord.log || rc=$?
			fi
			# timeout ending pw-record (124) is the normal end; anything else is an error
			if { [ "$rc" = 0 ] || [ "$rc" = 124 ]; } && wav_ok "$udir/rec.wav"; then
				mv "$udir/rec.wav" dmic-pipewire-default.wav
				rec_src="PipeWire default source (NOT verified to be the internal DMIC)"
				note recording-source "recorded from the PipeWire default source; check that it is the internal mic"
			fi
			rm -rf "$udir"
		fi
		rm -f rec.tmp.wav
		[ "$rec_src" != none ] || note recording "no valid 48 kHz / 2 ch / 16-bit recording (see ffmpeg.log / pwrecord.log)"
	fi
	sleep 1
	dmesg > dmesg-after.txt
	if [ "$nbefore" -gt 0 ] && [ "$(sed -n "${nbefore}p" dmesg-after.txt)" != "$lastline" ]; then
		cp dmesg-after.txt dmesg-trace.txt
		note dmesg "the kernel log buffer wrapped; dmesg-trace.txt is the whole buffer"
	else
		tail -n +"$((nbefore + 1))" dmesg-after.txt > dmesg-trace.txt
	fi
	grep -E "ipc tx|ipc rx|ipc tx (succeeded|done)|[0-9a-f]{2} [0-9a-f]{2} [0-9a-f]{2} [0-9a-f]{2} " dmesg-trace.txt > ipc-with-payload.txt || [ $? = 1 ]
	grep -iE "code loader|cl_|firmware|ROM|boot|IMR|purge|stream_tag|FW Poll|core" dmesg-trace.txt > boot-path.txt || [ $? = 1 ]
	[ -s ipc-with-payload.txt ] || note ipc "no IPC lines in the new kernel log (did the DSP boot during the capture?)"

	# --- put the settings back first, then decide the status and write the manifest
	restore
	[ "$restore_errors" = 0 ] || note restore "$restore_errors debug setting(s) could not be put back (see above)"
	( cd firmware && if ls ./* >/dev/null 2>&1; then sha256sum ./* > SHA256SUMS; fi )
	status=COMPLETE; [ -z "$partial" ] || status="PARTIAL:$partial"
	{
		echo "status:        $status"
		echo "date:          $(date -Is 2>/dev/null || date)"
		echo "kernel:        $(uname -r)"
		echo "pci:           $PCI (driver $drv)"
		echo "sof_debug:     $dbg"
		echo "runtime pm:    $st before the capture"
		echo "recording:     $rec_src ($SECONDS_REC s requested)"
		echo "kernel log:    $(wc -l < dmesg-trace.txt) new lines, $(wc -l < ipc-with-payload.txt) IPC lines"
		echo "files (sha256):"
		find . -type f ! -name MANIFEST.txt | sort | while read -r f; do echo "  $(sha256sum "$f" | cut -d' ' -f1)  $f"; done
	} > MANIFEST.txt
	finished=1
	trap - EXIT
	echo
	cat MANIFEST.txt
	echo
	echo "Next: python3 -I sof_ipc_extract.py $OUT/dmesg-trace.txt ipc-replay.json"
	[ "$status" = COMPLETE ] || exit 2
	;;
esac
