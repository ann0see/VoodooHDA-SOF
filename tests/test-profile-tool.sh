#!/bin/bash
# Tests for sof/profile_tool.py (the profile catalog). Needs only python3; runs on Linux and macOS.
#  - golden: the reference profile (HP ProBook 440 G9) still produces exactly the IPC stream, firmware
#    and controls it was verified with, and its operations are the fixed indices the driver used
#    before the catalog (#0-19, #20, #21, #22, #23, #24-31, controls #9/#10), computed independently
#  - negative: every rule of the catalog refuses a broken input
#  - determinism: the order of entries in the catalog does not change the generated tables
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SOF="$HERE/../sof"
TOOL="$SOF/profile_tool.py"
HDR="$HERE/../tranc/VoodooHDASof.h"
GOLD="$HERE/golden/hp-probook-440-g9.txt"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; failed=0
ok()   { pass=$((pass + 1)); echo "ok    $1"; }
bad()  { failed=$((failed + 1)); echo "FAIL  $1"; [ -z "${2:-}" ] || echo "$2" | sed 's/^/      | /'; }

# a private copy of sof/ (catalog, replay, firmware, SHA256SUMS) that a test may change
fresh() {
	rm -rf "$T/sof"; mkdir -p "$T/sof/firmware"
	cp "$SOF/profiles.json" "$SOF/ipc-replay.json" "$SOF/SHA256SUMS" "$T/sof/"
	cp "$SOF/firmware/sof-adl.ri" "$SOF/firmware/LICENCE.Intel" "$T/sof/firmware/"
}
resum() { (cd "$T/sof" && shasum -a 256 firmware/*.ri firmware/LICENCE.Intel *.json > SHA256SUMS); }
# edit <python on c (catalog dict)>; the catalog is rewritten and SHA256SUMS updated
edit() { python3 -I - "$T/sof/profiles.json" "$1" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(c, open(sys.argv[1], 'w'), indent=1)
PY
	resum; }
editreplay() { python3 -I - "$T/sof/ipc-replay.json" "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(m, open(sys.argv[1], 'w'))
PY
	resum; }
expect() {	# expect NAME RC GREP
	local rc=0 out
	out=$(python3 -I "$TOOL" check "$T/sof/profiles.json" "$HDR" 2>&1) || rc=$?
	if [ "$rc" = "$2" ] && grep -q -- "$3" <<<"$out"; then ok "$1"; else bad "$1 (rc=$rc)" "$out"; fi
}

# ---------------------------------------------------------------- golden / reference behaviour
fresh
out=$(python3 -I "$TOOL" golden "$T/sof/profiles.json" "$HDR" hp-probook-440-g9)
if [ "$out" = "$(cat "$GOLD")" ]; then ok "V01 reference profile matches the golden fixture"; else bad "V01 golden differs" "$(diff <(echo "$out") "$GOLD")"; fi

legacy=$(python3 -I - "$SOF/ipc-replay.json" <<'PY'
import hashlib, json, sys
m = json.load(open(sys.argv[1]))
def blob(a, b):
    return hashlib.sha256(b''.join(int(x['cmd'], 16).to_bytes(4, 'little') + x['size'].to_bytes(4, 'little')
                                   + bytes.fromhex(x['payload']) for x in m[a:b + 1])).hexdigest()
for op, a, b in (('init', 0, 19), ('pcm_params', 20, 20), ('trigger_start', 21, 21), ('trigger_stop', 22, 22),
                 ('pcm_free', 23, 23), ('teardown', 24, 31)):
    print('%s #%d-%d %s' % (op, a, b, blob(a, b)))
for c, i in (('switch', 9), ('volume', 10)):
    print('%s #%d %s' % (c, i, hashlib.sha256(bytes.fromhex(m[i]['payload'])).hexdigest()))
PY
)
mine=$(awk '$1=="op"{print $2, $3, $NF} $1=="control"{print $2, $3, $NF}' "$GOLD")
if [ "$legacy" = "$mine" ]; then ok "V01 operations = the driver's old fixed indices (independent computation)"; else bad "V01 legacy mismatch" "$(diff <(echo "$legacy") <(echo "$mine"))"; fi
grep -q "^firmware sof-adl-v2.2 sha256 $(awk '$2=="firmware/sof-adl.ri"{print $1}' "$SOF/SHA256SUMS") size 525056$" "$GOLD" &&
	ok "V01 firmware hash and size pinned" || bad "V01 firmware line"

expect "the real catalog passes" 0 "profiles OK"

# ---------------------------------------------------------------- references and identity
fresh; edit "c['profiles'][0]['firmware'] = 'nope'";                 expect "V02 missing firmware reference" 1 "firmware 'nope' is not in the catalog"
fresh; edit "c['profiles'][0]['topology'] = 'nope'";                 expect "V02 missing topology reference" 1 "topology 'nope' is not in the catalog"
fresh; cp "$T/sof/firmware/sof-adl.ri" "$T/sof/firmware/copy.ri"
edit "c['firmware'].append(dict(c['firmware'][0], id='copy', file='firmware/copy.ri'))"
                                                                    expect "V03 same firmware content twice" 1 "same content as firmware"
fresh; cp "$T/sof/ipc-replay.json" "$T/sof/copy.json"; (cd "$T/sof" && shasum -a 256 copy.json >> SHA256SUMS)
edit "c['topologies'].append(dict(c['topologies'][0], id='copy', replay='copy.json')); c['profiles'].append(dict(c['profiles'][0], id='p2', topology='copy', match={'pci': ['8086:a0c8']}))"
(cd "$T/sof" && shasum -a 256 copy.json >> SHA256SUMS)
                                                                    expect "V04 same topology content twice" 1 "same messages as topology"
fresh; edit "c['profiles'].append(dict(c['profiles'][0]))";          expect "V05 profile id used twice" 1 "id used twice"
fresh; edit "c['profiles'][0]['id'] = 'Bad Id'";                     expect "id with spaces/capitals" 1 "id 'Bad Id'"
fresh; edit "c['profiles'][0]['label'] = 'x\", evil'";               expect "label with a quote (C string)" 1 "not a short plain string"

# ---------------------------------------------------------------- protocol, platform, format
fresh; edit "c['firmware'][0]['ipc'] = 'IPC4'";                      expect "V06 IPC4 firmware refused" 1 "IPC4/ACE needs its own backend"
fresh; edit "c['topologies'][0]['ipc'] = 'IPC4'";                    expect "V06 IPC4 topology refused" 1 "ipc 'IPC4' is not supported"
fresh; edit "c['profiles'][0]['platform'] = 'ace-mtl-ipc4'";         expect "V07 unknown platform" 1 "unknown platform"
fresh; edit "c['firmware'][0]['platforms'] = ['cavs-adl-ipc3']; c['profiles'][0]['platform'] = 'cavs-adl-ipc3'; c['firmware'][0]['platforms'] = []"
                                                                    expect "V07 firmware without platforms" 1 "platforms must be a non-empty list"
fresh; edit "c['profiles'][0]['capture']['channels'] = 4";           expect "V08 4-channel capture refused" 1 "is not supported"
fresh; edit "c['profiles'][0]['capture']['rate_hz'] = 96000";        expect "V08 96 kHz refused" 1 "is not supported"
fresh; edit "del c['profiles'][0]['capture']['bits']";               expect "V08 incomplete capture format" 1 'has no "bits"'

# ---------------------------------------------------------------- IPC messages and operations
fresh; editreplay "m[5]['size'] += 4";                               expect "V09 payload length != size" 1 "payload"
fresh; editreplay "m[5]['size'] = 999; m[5]['payload'] = '00' * 991"; expect "V09 message above the IPC maximum" 1 "outside 8.."
fresh; editreplay "m[0]['cmd'] = '0x40010000'";                      expect "V09 wrong command word" 1 "cmd 0x40010000, expected"
fresh; editreplay "m[0]['payload'] = ''; m[0]['size'] = 8; m[0]['type'] = 'PIPE_NEW'; m[0]['cmd'] = '0x30100000'"
                                                                    expect "V10 init without CTX_RESTORE" 1 "start with CTX_RESTORE"
fresh; edit "c['topologies'][0]['controls']['volume'] = 13";         expect "V11 control that is not a SET_VALUE" 1 "must be a SET_VALUE inside init"
fresh; edit "c['topologies'][0]['controls']['switch'] = 10";         expect "V11 switch = volume" 1 "same message"
fresh; edit "c['topologies'][0]['ops']['teardown'] = [24, 30]";      expect "V12 teardown misses the last free" 1 "belong to no operation"
fresh; editreplay "m[25]['type'] = 'COMP_FREE'; m[25]['cmd'] = '0x30020000'"
                                                                    expect "V12 teardown frees the wrong kinds" 1 "init creates"
fresh; edit "c['topologies'][0]['ops']['pcm_params'] = [20, 21]; c['topologies'][0]['ops']['trigger_start'] = [22, 22]"
                                                                    expect "operations out of order / overlapping" 1 "must start at"
fresh; edit "c['topologies'][0]['ops']['trigger_start'] = [22, 22]; c['topologies'][0]['ops']['trigger_stop'] = [21, 21]"
                                                                    expect "start/stop swapped" 1 "must start at"
fresh; edit "c['topologies'][0]['ops']['pcm_params'] = [20, 20]; c['topologies'][0]['ops']['init'] = [0, 18]"
                                                                    expect "gap between operations" 1 "must start at"

# ---------------------------------------------------------------- matching
fresh; edit "c['profiles'][0]['match']['pci'] = ['8086:51C8']";       expect "PCI id must be lowercase 8086:xxxx" 1 "lowercase"
fresh; edit "c['profiles'][0]['match']['pci'] = ['10de:51c8']";       expect "non-Intel PCI refused" 1 "Intel only"
fresh; cp "$T/sof/ipc-replay.json" "$T/sof/other.json"
editreplay "pass"
python3 -I - "$T/sof/other.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); m[3]['payload'] = m[3]['payload'][:-2] + ('00' if m[3]['payload'][-2:] != '00' else '01')
json.dump(m, open(sys.argv[1], 'w'))
PY
edit "c['topologies'].append(dict(c['topologies'][0], id='other', replay='other.json')); c['profiles'].append(dict(c['profiles'][0], id='p2', topology='other'))"
(cd "$T/sof" && shasum -a 256 other.json >> SHA256SUMS)
                                                                    expect "V13 one PCI id, two different profiles" 1 "ambiguous"
fresh; edit "c['profiles'].append(dict(c['profiles'][0], id='p2', label='Twin'))"
                                                                    expect "same PCI id, identical profile data is fine" 0 "profiles OK: 2"
fresh; edit "c['firmware'].append(dict(c['firmware'][0], id='unused', file='firmware/x.ri'))"
printf 'XMan' > "$T/sof/firmware/x.ri"; head -c 100 /dev/zero >> "$T/sof/firmware/x.ri"; resum
                                                                    expect "firmware used by no profile" 1 "used by no profile"

# ---------------------------------------------------------------- integrity and paths
fresh; printf 'x' >> "$T/sof/firmware/sof-adl.ri";                   expect "V19 firmware changed after hashing" 1 "SHA-256"
fresh; printf ' ' >> "$T/sof/ipc-replay.json";                       expect "V19 replay changed after hashing" 1 "SHA-256"
fresh; grep -v ipc-replay.json "$T/sof/SHA256SUMS" > "$T/s" && mv "$T/s" "$T/sof/SHA256SUMS"
                                                                    expect "V19 replay not in SHA256SUMS" 1 "not listed in SHA256SUMS"
fresh; edit "c['topologies'][0]['replay'] = '../ipc-replay.json'";   expect "path leaving the catalog directory" 1 "must be relative"
fresh; edit "c['profiles'][0]['extra'] = 1";                         expect "unknown key refused" 1 'unknown key "extra"'
fresh; edit "c['schema_version'] = 2";                              expect "unknown schema version" 1 "schema_version"
fresh; head -c 64 /dev/zero > "$T/sof/firmware/sof-adl.ri"; resum;  expect "firmware without an extended manifest" 1 "XMan"

# ---------------------------------------------------------------- determinism + generated tables
fresh
python3 -I "$TOOL" generate "$T/sof/profiles.json" "$HDR" "$T/a.cpp"
cp "$T/sof/firmware/sof-adl.ri" "$T/sof/firmware/b.ri"; printf 'x' >> "$T/sof/firmware/b.ri"
edit "c['firmware'].append(dict(c['firmware'][0], id='a-second')); c['firmware'][1]['file'] = 'firmware/b.ri'; c['profiles'].append(dict(c['profiles'][0], id='a-second-dev', firmware='a-second', match={'pci': ['8086:a0c8']}))"
python3 -I "$TOOL" generate "$T/sof/profiles.json" "$HDR" "$T/b.cpp"
edit "c['firmware'].reverse(); c['profiles'].reverse()"
python3 -I "$TOOL" generate "$T/sof/profiles.json" "$HDR" "$T/c.cpp"
if diff <(sed 1d "$T/b.cpp") <(sed 1d "$T/c.cpp") >/dev/null; then ok "V18 entry order does not change the tables"; else bad "V18 order changes output"; fi
n=$(grep -c 'const unsigned char gSofFw[0-9]*\[\];' "$T/b.cpp")
[ "$n" = 2 ] && ok "V20 two firmware blobs -> two symbols" || bad "V20 symbols: $n"
n=$(grep -c 'static const SofTopologyDesc' "$T/b.cpp")
[ "$n" = 1 ] && ok "V04 two profiles on one topology -> one topology table" || bad "V04 topology tables: $n"
python3 -I "$TOOL" firmware "$T/sof/profiles.json" "$HDR" > "$T/fw.txt"
[ "$(wc -l < "$T/fw.txt" | tr -d ' ')" = 2 ] && ok "V03 firmware list has each blob once" || bad "V03 firmware list" "$(cat "$T/fw.txt")"
grep -q '{ 0x8086U, 0x51c8U, ' "$T/a.cpp" && grep -q '{ 9U, 10U\|9U, 10U };' "$T/a.cpp" &&
	grep -q '{ 0U, 20U }, { 20U, 1U }, { 21U, 1U }, { 22U, 1U }, { 23U, 1U }, { 24U, 8U }' "$T/a.cpp" &&
	ok "generated reference table: PCI 51c8, spans and controls as before" || bad "generated reference table" "$(grep -n 'kTopo0 =\|0x51c8' "$T/a.cpp")"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
