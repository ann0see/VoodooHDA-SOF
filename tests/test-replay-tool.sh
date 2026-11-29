#!/bin/bash
# Tests for sof/replay_tool.py (the ipc-replay.json contract). Needs only python3; runs on Linux and macOS.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="$HERE/../sof/replay_tool.py"
JSON="$HERE/../sof/ipc-replay.json"
HDR="$HERE/../tranc/VoodooHDASof.h"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; failed=0

# mutate <python expression on list m> : writes $T/r.json
mutate() { python3 -I - "$JSON" "$T/r.json" "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
exec(sys.argv[3])
json.dump(m, open(sys.argv[2], 'w'))
PY
}
expect() {	# expect NAME RC GREP
	local rc=0 out
	out=$(python3 -I "$TOOL" check "$T/r.json" "$HDR" 2>&1) || rc=$?
	if [ "$rc" = "$2" ] && grep -q -- "$3" <<<"$out"; then pass=$((pass + 1)); echo "ok    $1"
	else failed=$((failed + 1)); echo "FAIL  $1: rc=$rc out=$out"; fi
}

cp "$JSON" "$T/r.json";                                   expect "the real replay passes"          0 "OK"
mutate "m = m[:31]";                                      expect "31 messages"                      1 "31 messages"
mutate "m[0]['cmd'] = '0x40010000'";                      expect "#0 right type, wrong cmd"         1 "message 0 (CTX_RESTORE): cmd"
mutate "m[20]['cmd'] = '0x60040000'";                     expect "#20 wrong cmd"                    1 "message 20"
mutate "m[21], m[22] = m[22], m[21]; m[21]['seq'] = 21; m[22]['seq'] = 22"
                                                          expect "two messages swapped"             1 "the driver expects TRIG_START"
mutate "m[10]['payload'] = m[10]['payload'][:2*80]; m[10]['size'] = 88"
                                                          expect "SET_VALUE too short to patch"     1 "SET_VALUE payload"
mutate "m[20]['payload'] = m[20]['payload'][:2*40]; m[20]['size'] = 48"
                                                          expect "PCM_PARAMS too short to patch"    1 "PCM_PARAMS payload"
mutate "m[5]['size'] = 999";                              expect "size above the IPC maximum"       1 "outside 8.."
mutate "m[3]['payload'] = 'zz' + m[3]['payload'][2:]";    expect "payload not hex"                  1 "not hex"
mutate "m[4]['seq'] = True";                              expect "seq is a bool"                    1 "seq is"
mutate "m[2]['cmd'] = '0x1\"; evil'";                     expect "injection in cmd"                 1 "not a 32-bit hex"
mutate "m[7]['type'] = 'BUFFER_NEW\"; x'";                expect "injection in type"                1 "the driver expects"
mutate "m = {'a': 1}";                                    expect "top level not a list"             1 "must be a list"
echo '[' > "$T/r.json";                                   expect "not JSON"                         1 "cannot read"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
