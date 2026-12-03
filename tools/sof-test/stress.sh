#!/bin/bash
# Stress test for the SOF microphone on a running system (needs rec + sofctl: ./build.sh).
#   tools/sof-test/stress.sh [rounds]        (default 1 round, about 4 minutes)
#
# What it does, per round: many short open/close cycles on both devices, both devices at once,
# overlapping starts/stops, cold start/stop cycles (the HAL keeps a stream running for a moment
# after its last client, so these pause in between), mute and noise-reduction changes during a
# recording, and idle pauses long enough for the DSP to enter D0i3 and wake again. Nothing is saved: rec only measures.
# The mute state and the noise-reduction strength are put back at the end (also on Ctrl-C).
# Afterwards it checks the kernel log of the run for errors and prints a summary.
# Exit code: 0 = no problem found, 1 = problems (listed), 2 = could not run.
set -uo pipefail
cd "$(dirname "$0")"
REC=./rec; CTL=./sofctl
[ -x "$REC" ] && [ -x "$CTL" ] || { echo "build the tools first: ./build.sh"; exit 2; }
ROUNDS="${1:-1}"
printf '%s' "$ROUNDS" | grep -Eq '^[1-9][0-9]?$' || { echo "rounds must be 1..99"; exit 2; }

# device names from their UIDs (the names are English or Turkish depending on the build)
RAW=$("$REC" list | sed -n "s/^[0-9]* '\(.*\)' uid=VoodooHDASofEngine:2$/\1/p")
NR=$("$REC" list | sed -n "s/^[0-9]* '\(.*\)' uid=VoodooHDASofEngine:3$/\1/p")
[ -n "$RAW" ] || { echo "no SOF microphone device (is the kext loaded with -voodoosof?)"; exit 2; }

# every check below must be able to fail: a tool that cannot read or set something is a problem,
# never a silent pass
mute0=$("$CTL" mute get | awk 'NR==1{print $NF}')
case "$mute0" in 0|1) ;; *) echo "sofctl mute get failed (got '$mute0')"; exit 2 ;; esac
nr0=""
if [ -n "$NR" ]; then
	nr0=$("$CTL" nr get | awk '{print $NF}')
	printf '%s' "$nr0" | grep -Eq '^[0-9]+$' || { echo "sofctl nr get failed (got '$nr0')"; exit 2; }
fi
CTLFAIL=0
restore() { "$CTL" mute "$mute0" >/dev/null 2>&1; [ -z "$nr0" ] || "$CTL" nr "$nr0" >/dev/null 2>&1; }
trap restore EXIT
trap 'exit 130' INT TERM
START=$(date '+%Y-%m-%d %H:%M:%S')
health() { "$CTL" status 2>/dev/null | awk -v k="$1" '$1==k{print $2}'; }
wd0=$(health WatchdogRestarts); st0=$(health Stalls); to0=$(health IpcTimeouts)
LOG=$(mktemp "${TMPDIR:-/tmp}/sof-stress.XXXXXX") || { echo "mktemp failed"; exit 2; }
EXPECT=0	# recordings started; each one must leave a RESULT line

# one recording; the result goes into $LOG as a line, so recordings run in the background count too
rec1() {	# rec1 <device> <seconds>
	local out rc=0 got res=ok
	echo "START" >> "$LOG"
	out=$("$REC" "$1" "$2" 2>&1) || rc=$?
	got=$(sed -n 's/.* \([0-9.]*\) s  rms.*/\1/p' <<<"$out")
	if [ "$rc" != 0 ]; then res=fail
	# less than half of the asked time means the stream did not deliver data
	elif [ -z "$got" ] || awk -v g="$got" -v w="$2" 'BEGIN{exit !(g < w / 2)}'; then res=short; fi
	echo "RESULT $res | $1 | ${2}s | $out" >> "$LOG"
	[ "$res" = ok ] || echo "  $res ($1, ${2}s): $out"
}

for r in $(seq 1 "$ROUNDS"); do
	echo "== round $r/$ROUNDS"
	echo "-- 40 short open/close cycles, raw device"
	for _ in $(seq 1 40); do rec1 "$RAW" 0.3; done
	if [ -n "$NR" ]; then
		echo "-- 40 short open/close cycles, noise-reduction device"
		for _ in $(seq 1 40); do rec1 "$NR" 0.3; done
		echo "-- 20x both devices at once"
		for _ in $(seq 1 20); do rec1 "$RAW" 1 & rec1 "$NR" 1 & wait; done
		echo "-- 20x overlapping start/stop (one starts while the other stops)"
		for _ in $(seq 1 20); do rec1 "$NR" 0.6 & sleep 0.3; rec1 "$RAW" 0.6 & wait; done
	fi
	echo "-- 15 cold start/stop cycles (pause long enough for the stream to stop in between)"
	for i in $(seq 1 15); do
		if [ -n "$NR" ] && [ $((i % 2)) = 0 ]; then rec1 "$NR" 0.5; else rec1 "$RAW" 0.5; fi
		sleep 1.5
	done
	echo "-- mute / noise reduction changes during a 12 s recording"
	rec1 "$RAW" 12 &
	for i in $(seq 1 20); do
		sleep 0.25; "$CTL" mute $((i % 2)) >/dev/null || CTLFAIL=$((CTLFAIL + 1))
		[ -z "$NR" ] || "$CTL" nr $(( (i * 37) % 101 )) >/dev/null || CTLFAIL=$((CTLFAIL + 1))
	done
	wait
	"$CTL" mute "$mute0" >/dev/null || CTLFAIL=$((CTLFAIL + 1))
	echo "-- 3x idle 7 s (DSP to D0i3), then a 1 s recording (wakes it)"
	for _ in 1 2 3; do sleep 7; rec1 "$RAW" 1; done
done
restore
trap - EXIT
sleep 4		# the HAL stops a stream a moment after its last client, and the log is written lazily

# ---------------------------------------------------------------- kernel log of the run
KLOG=$(mktemp "${TMPDIR:-/tmp}/sof-stress-klog.XXXXXX") || { echo "mktemp failed"; exit 2; }
logrc=0
/usr/bin/log show --start "$START" --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact > "$KLOG" 2>/dev/null || logrc=$?
bad=$(grep -iE 'error|timeout|broken|recovery|halt|panic|warning|failed|stuck|watchdog|frozen' "$KLOG" | grep -v 'error 0 (' || true)
started=$(grep -c 'DMIC capture started' "$KLOG" || true)
stopped=$(grep -c 'DMIC capture stopped' "$KLOG" || true)
idle=$(grep -c 'DSP idle: D0i3' "$KLOG" || true)
awake=$(grep -c 'DSP awake: D0i0' "$KLOG" || true)
skips=$(grep -c 'noise reduction: read jumped' "$KLOG" || true)

runs=$(grep -c '^RESULT' "$LOG" || true)
begun=$(grep -c '^START$' "$LOG" || true)
fails=$(grep -c '^RESULT fail' "$LOG" || true)
short=$(grep -c '^RESULT short' "$LOG" || true)
echo
echo "recordings:        $runs ($fails failed, $short got too little data)"
echo "DMIC start/stop:   $started / $stopped"
echo "D0i3 idle/awake:   $idle / $awake"
echo "NR skip-aheads:    $skips"
echo "kernel log:        $(wc -l < "$KLOG" | tr -d ' ') lines ($KLOG)"
problems=0
wd1=$(health WatchdogRestarts); st1=$(health Stalls); to1=$(health IpcTimeouts)
if [ -n "$wd0" ] && [ -n "$wd1" ] && [ -n "$st1" ] && [ -n "$to1" ]; then
	echo "SofHealth delta:   watchdog +$((wd1 - wd0)), stalls +$((st1 - st0)), IPC timeouts +$((to1 - to0))"
	[ "$((wd1 - wd0))" = 0 ] && [ "$((st1 - st0))" = 0 ] && [ "$((to1 - to0))" = 0 ] || { echo "PROBLEM: SofHealth counters went up"; problems=1; }
else
	echo "PROBLEM: SofHealth not readable (sofctl status) - counters not checked"; problems=1
fi
[ "$fails" = 0 ] && [ "$short" = 0 ] || problems=1
[ "$runs" -gt 0 ] && [ "$runs" = "$begun" ] || { echo "PROBLEM: $begun recordings started, $runs results recorded"; problems=1; }
[ "$CTLFAIL" = 0 ] || { echo "PROBLEM: $CTLFAIL sofctl mute/nr calls failed"; problems=1; }
if [ "$logrc" != 0 ] || [ ! -s "$KLOG" ] || [ "$started" = 0 ]; then
	echo "PROBLEM: kernel log not readable or empty (log show exit $logrc, $started DMIC starts) - log checks not done"; problems=1
fi
[ "$started" = "$stopped" ] || { echo "PROBLEM: DMIC start/stop do not match"; problems=1; }
if [ -n "$bad" ]; then echo "PROBLEM: kernel log lines:"; echo "$bad" | cut -c1-220 | head -40; problems=1; fi
[ "$problems" = 0 ] && echo "OK: no problem found" || echo "problems found (rec output: $LOG)"
exit "$problems"
