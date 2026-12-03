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

expect "the real catalog passes" 0 "profiles OK: 2 profile(s), 1 platform(s)"

# ---------------------------------------------------------------- references and identity
fresh; edit "c['profiles'][0]['firmware'] = 'nope'";                 expect "V02 missing firmware reference" 1 "firmware 'nope' is not in the catalog"
fresh; edit "c['profiles'][0]['topology'] = 'nope'";                 expect "V02 missing topology reference" 1 "topology 'nope' is not in the catalog"
fresh; edit "c['profiles'][0]['platform'] = 'nope'";                 expect "V02 missing platform reference" 1 "unknown platform"
fresh; cp "$T/sof/firmware/sof-adl.ri" "$T/sof/firmware/copy.ri"
edit "c['firmware'].append(dict(c['firmware'][0], id='copy', file='firmware/copy.ri'))"
                                                                    expect "V03 same firmware content twice" 1 "same content as firmware"
fresh; cp "$T/sof/ipc-replay.json" "$T/sof/copy.json"
edit "c['topologies'].append(dict(c['topologies'][0], id='copy', replay='copy.json')); c['profiles'][1]['topology'] = 'copy'"
(cd "$T/sof" && shasum -a 256 copy.json >> SHA256SUMS)
                                                                    expect "V04 same topology content twice" 1 "same messages as topology"
fresh; edit "c['profiles'].append(dict(c['profiles'][0]))";          expect "V05 profile id used twice" 1 "id used twice"
fresh; edit "c['profiles'][0]['id'] = 'Bad Id'";                     expect "id with spaces/capitals" 1 "id 'Bad Id'"
fresh; edit "c['profiles'][0]['label'] = 'x\", evil'";              expect "label with a quote (C string)" 1 "not a short plain string"

# ---------------------------------------------------------------- protocol, platform, firmware, format
fresh; edit "c['firmware'][0]['ipc'] = 'IPC4'";                      expect "V06 IPC4 firmware refused" 1 "IPC4/ACE needs its own backend"
fresh; edit "c['topologies'][0]['ipc'] = 'IPC4'";                    expect "V06 IPC4 topology refused" 1 "ipc 'IPC4' is not supported"
fresh; edit "c['platforms'][0]['backend'] = 'ipc4-ace'";             expect "V06 backend the driver lacks" 1 "not implemented by the driver"
fresh; edit "c['firmware'][0]['abi'] = '3:21:0'";                    expect "V07 ABI differs from the blob" 1 "the blob says 3:22:1"
fresh; edit "c['firmware'][0]['version'] = '2.3.0'";                 expect "V07 version differs from the blob" 1 "the blob says 2.2.0"
fresh; edit "c['firmware'][0]['platforms'] = []";                   expect "V07 firmware without platforms" 1 "non-empty list"
fresh; edit "c['platforms'].append(dict(c['platforms'][0], id='other', pci=['8086:a0c8'])); c['profiles'][1]['platform'] = 'other'; c['profiles'][1]['match'] = [{'pci': '8086:a0c8'}]"
                                                                    expect "V07 firmware not validated for that platform" 1 "not validated for platform other"
fresh; edit "c['profiles'][0]['capture']['channels'] = 4";           expect "V08 4-channel capture refused" 1 "not the format the driver is built for"
fresh; edit "c['profiles'][0]['capture']['rate_hz'] = 96000";        expect "V08 96 kHz refused" 1 "not the format the driver is built for"
fresh; edit "del c['profiles'][0]['capture']['ring_bytes']";         expect "V08 incomplete capture format" 1 'has no "ring_bytes"'
fresh; edit "c['profiles'][0]['capture']['period_bytes'] = 4100";    expect "15.4 period not whole frames / aligned" 1 "whole periods"
fresh; edit "c['profiles'][0]['capture']['period_bytes'] = 0";       expect "15.4 zero period" 1 "0 < period"
fresh; edit "c['platforms'][0]['quirks'] = ['dmic-swap']";           expect "quirk the driver does not implement" 1 "quirk 'dmic-swap' is not implemented"
fresh; edit "c['profiles'][0]['quirks'] = ['dmic-swap']";            expect "quirk not allowed on the platform" 1 "not allowed on platform"
fresh; edit "del c['profiles'][0]['tested']";                        expect "reference-tested needs a test record" 1 "needs a \"tested\" record"
fresh; edit "c['profiles'][0]['tested']['d0i3'] = 'maybe'";          expect "tested values are fixed words" 1 "tested.d0i3"
fresh; edit "c['profiles'][0]['nhlt']['signature'] = 'abc'";         expect "NHLT signature must be a SHA-256" 1 "nhlt.signature"

# ---------------------------------------------------------------- IPC messages, operations, resource IDs
fresh; editreplay "m[5]['size'] += 4";                               expect "V09 payload length != size" 1 "payload"
fresh; editreplay "m[5]['size'] = 999; m[5]['payload'] = '00' * 991"; expect "V09 message above the IPC maximum" 1 "outside 8.."
fresh; editreplay "m[0]['cmd'] = '0x40010000'";                      expect "V09 wrong command word" 1 "cmd 0x40010000, expected"
fresh; editreplay "m[0]['payload'] = ''; m[0]['size'] = 8; m[0]['type'] = 'PIPE_NEW'; m[0]['cmd'] = '0x30100000'"
                                                                    expect "V10 init without CTX_RESTORE" 1 "start with CTX_RESTORE"
fresh; edit "c['topologies'][0]['controls']['volume'] = 13";         expect "V11 control that is not a SET_VALUE" 1 "must be a SET_VALUE inside init"
fresh; edit "c['topologies'][0]['controls']['switch'] = 10";         expect "V11 switch = volume" 1 "same message"
fresh; editreplay "m[13]['payload'] = '63000000' + m[13]['payload'][8:]"
                                                                    expect "V11 connect to an ID nobody created" 1 "source ID 99 was not created"
fresh; editreplay "m[9]['payload'] = m[9]['payload'][:8] + '63000000' + m[9]['payload'][16:]"
                                                                    expect "V11 control on a component nobody created" 1 "component ID 99"
fresh; editreplay "m[19]['payload'] = '63000000'";                   expect "V11 PIPE_COMPLETE on an unknown pipeline" 1 "pipeline ID 99"
fresh; editreplay "m[21]['payload'] = '63000000'";                   expect "V11 trigger on an unknown component" 1 "trigger_start names component ID 99"
fresh; edit "c['topologies'][0]['ops']['teardown'] = [24, 30]";      expect "V12 teardown misses the last free" 1 "belong to no operation"
fresh; editreplay "m[25]['type'] = 'COMP_FREE'; m[25]['cmd'] = '0x30020000'"
                                                                    expect "V12 teardown frees the wrong kinds" 1 "init creates"
fresh; editreplay "m[26]['payload'] = m[24]['payload']";             expect "V12 the same ID freed twice" 1 "freed twice"
fresh; editreplay "m[24]['payload'] = '63000000'";                   expect "V12 free of an ID init never created" 1 "frees ID 99"
fresh; edit "c['topologies'][0]['ops']['pcm_params'] = [20, 21]; c['topologies'][0]['ops']['trigger_start'] = [22, 22]"
                                                                    expect "operations out of order / overlapping" 1 "must start at"
fresh; edit "c['topologies'][0]['ops']['trigger_start'] = [22, 22]; c['topologies'][0]['ops']['trigger_stop'] = [21, 21]"
                                                                    expect "start/stop swapped" 1 "must start at"
fresh; edit "c['topologies'][0]['ops']['init'] = [0, 18]";           expect "gap between operations" 1 "must start at"

# ---------------------------------------------------------------- matching (plan 16)
fresh; edit "c['profiles'][0]['match'] = [{'pci': '8086:51C8'}]";    expect "PCI id must be lowercase vvvv:dddd" 1 "lowercase"
fresh; edit "c['profiles'][0]['match'] = [{'pci': '10de:51c8'}]";    expect "non-Intel PCI refused" 1 "not an Intel id"
fresh; edit "c['profiles'][0]['match'] = [{'pci': '8086:a0c8'}]";    expect "PCI outside the platform's candidates" 1 "not a PCI candidate of platform"
fresh; edit "c['profiles'][0]['match'][0]['revision'] = 300";        expect "revision out of range" 1 "revision = 300"
fresh; cp "$T/sof/ipc-replay.json" "$T/sof/other.json"
python3 -I - "$T/sof/other.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); p = m[3]['payload']; m[3]['payload'] = p[:-2] + ('00' if p[-2:] != '00' else '01')
json.dump(m, open(sys.argv[1], 'w'))
PY
edit "c['topologies'].append(dict(c['topologies'][0], id='other', replay='other.json')); c['profiles'].append(dict(c['profiles'][1], id='p2', topology='other'))"
(cd "$T/sof" && shasum -a 256 other.json >> SHA256SUMS)
                                                                    expect "V13 the same rule, two different profiles" 1 "ambiguous"
fresh; edit "c['profiles'].append(dict(c['profiles'][1], id='p2', label='Twin'))"
                                                                    expect "the same rule, identical profile data is fine" 0 "profiles OK: 3"
fresh; edit "c['unsupported'].append({'pci': '8086:51c8', 'reason': 'x'})"
                                                                    expect "unsupported id that a platform claims" 1 "is a candidate of platform"
fresh; edit "c['unsupported'].append({'pci': '8086:7f50', 'reason': 'again'})"
                                                                    expect "unsupported id listed twice" 1 "listed twice"
fresh; edit "c['firmware'].append(dict(c['firmware'][0], id='unused', file='firmware/x.ri'))"
cp "$T/sof/firmware/sof-adl.ri" "$T/sof/firmware/x.ri"; printf 'x' >> "$T/sof/firmware/x.ri"; resum
                                                                    expect "firmware used by no profile" 1 "used by no profile"

# ---------------------------------------------------------------- integrity and paths (V19)
fresh; printf 'x' >> "$T/sof/firmware/sof-adl.ri";                   expect "V19 firmware changed after hashing" 1 "SHA-256"
fresh; printf ' ' >> "$T/sof/ipc-replay.json";                       expect "V19 replay changed after hashing" 1 "SHA-256"
fresh; grep -v ipc-replay.json "$T/sof/SHA256SUMS" > "$T/s" && mv "$T/s" "$T/sof/SHA256SUMS"
                                                                    expect "V19 replay not in SHA256SUMS" 1 "not listed in SHA256SUMS"
fresh; edit "c['topologies'][0]['replay'] = '../ipc-replay.json'";   expect "path leaving the catalog directory" 1 "must be relative"
fresh; edit "c['profiles'][0]['extra'] = 1";                         expect "unknown key refused" 1 'unknown key "extra"'
fresh; edit "c['schema_version'] = 1";                              expect "unknown schema version" 1 "schema_version"
fresh; head -c 64 /dev/zero > "$T/sof/firmware/sof-adl.ri"; resum;  expect "firmware without an extended manifest" 1 "XMan"

# ---------------------------------------------------------------- generated tables, selection, records
fresh
python3 -I "$TOOL" generate "$T/sof/profiles.json" "$HDR" "$T/a.cpp"
edit "c['profiles'].reverse(); c['unsupported'].reverse()"
python3 -I "$TOOL" generate "$T/sof/profiles.json" "$HDR" "$T/b.cpp"
if diff <(sed 1d "$T/a.cpp") <(sed 1d "$T/b.cpp") >/dev/null; then ok "V18 profile/unsupported order does not change the tables"; else bad "V18 order changes output" "$(diff <(sed 1d "$T/a.cpp") <(sed 1d "$T/b.cpp") | head)"; fi
fresh
cp "$T/sof/firmware/sof-adl.ri" "$T/sof/firmware/b.ri"; printf 'x' >> "$T/sof/firmware/b.ri"
edit "c['firmware'].append(dict(c['firmware'][0], id='a-second', file='firmware/b.ri')); c['platforms'][0]['pci'].append('8086:a0c8'); c['profiles'].append(dict(c['profiles'][1], id='a-second-dev', firmware='a-second', match=[{'pci': '8086:a0c8'}]))"
python3 -I "$TOOL" generate "$T/sof/profiles.json" "$HDR" "$T/c.cpp"
n=$(grep -c 'const unsigned char gSofFw[0-9]*\[\];' "$T/c.cpp")
[ "$n" = 2 ] && ok "V20 two firmware blobs -> two symbols" || bad "V20 symbols: $n"
n=$(grep -c 'static const SofTopologyDesc' "$T/c.cpp")
[ "$n" = 1 ] && ok "V04 three profiles on one topology -> one topology table" || bad "V04 topology tables: $n"
python3 -I "$TOOL" firmware "$T/sof/profiles.json" "$HDR" --profiles hp-probook-440-g9 > "$T/fw.txt"
[ "$(wc -l < "$T/fw.txt" | tr -d ' ')" = 1 ] && ok "selected build: only the firmware its profiles use" || bad "selected firmware" "$(cat "$T/fw.txt")"
m=$(python3 -I "$TOOL" manifest "$T/sof/profiles.json" "$HDR" --profiles hp-probook-440-g9)
python3 -I -c 'import json,sys; m=json.loads(sys.argv[1]); assert m["selected_profiles"]==["hp-probook-440-g9"] and len(m["unique_firmware_blobs"])==1 and m["schema_version"]==2' "$m" &&
	ok "V20 manifest lists exactly the selected profiles and blobs" || bad "manifest" "$m"
fresh; out=$(python3 -I "$TOOL" check "$T/sof/profiles.json" "$HDR" --profiles nope 2>&1 || true)
grep -q "no profile 'nope'" <<<"$out" && ok "--profiles with an unknown id refused" || bad "--profiles unknown" "$out"
grep -q '{ 0x8086U, 0x51c8U, 0x103cU, 0x8977U, 0U, 1U, ' "$T/a.cpp" && grep -q '{ 0x8086U, 0x51c8U, 0x0000U, 0x0000U, 0U, 0U, ' "$T/a.cpp" &&
	grep -q '{ 0U, 20U }, { 20U, 1U }, { 21U, 1U }, { 22U, 1U }, { 23U, 1U }, { 24U, 8U }, 9U, 10U' "$T/a.cpp" &&
	grep -q '0x7f50U, "Arrow Lake' "$T/a.cpp" &&
	ok "generated tables: subsystem + generic rule, spans/controls as before, unsupported list" || bad "generated tables" "$(grep -n 'kTopo0 =\|0x51c8\|7f50' "$T/a.cpp")"

# ---------------------------------------------------------------- compare (plan 18.1)
fresh
out=$(python3 -I "$TOOL" compare "$T/sof/profiles.json" "$HDR" "$T/sof/ipc-replay.json" --nhlt-signature "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["profiles"][0]["nhlt"]["signature"])' "$T/sof/profiles.json")")
grep -q "result: MATCHES_TOPOLOGY sof-hda-generic-2ch, CANDIDATE_NOT_VALIDATED" <<<"$out" && grep -q "same DMIC signature as hp-probook-440-g9" <<<"$out" &&
	ok "compare: identical capture -> existing topology, still CANDIDATE_NOT_VALIDATED" || bad "compare identical" "$out"
python3 -I - "$T/sof/ipc-replay.json" "$T/cand.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); p = m[3]['payload']; m[3]['payload'] = p[:-2] + ('00' if p[-2:] != '00' else '01')
json.dump(m, open(sys.argv[2], 'w'))
PY
out=$(python3 -I "$TOOL" compare "$T/sof/profiles.json" "$HDR" "$T/cand.json")
grep -q "same shape, 1 message(s) differ: #3 CONFIG" <<<"$out" && grep -q "result: NEW_TOPOLOGY_NEEDED, CANDIDATE_NOT_VALIDATED" <<<"$out" &&
	ok "compare: one DMIC config byte differs -> reported, new topology needed" || bad "compare differs" "$out"
out=$(python3 -I "$TOOL" matrix "$T/sof/profiles.json" "$HDR")
grep -q '| HP ProBook 440 G9 | 8086:51c8 subsystem 103c:8977 | reference-tested | 2.2.0 (3:22:1) | 26.7.3 | yes' <<<"$out" &&
	ok "support matrix row for the reference device" || bad "matrix" "$out"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
