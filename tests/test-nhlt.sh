#!/bin/bash
# Tests for sof/linux-capture/nhlt_parse.py (plan v2 PR-09: V14, V16, V17) on synthetic tables built
# here, so no real ACPI dump is needed. Needs only python3; runs on Linux and macOS.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
P="$HERE/../sof/linux-capture/nhlt_parse.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; failed=0
ok()  { pass=$((pass + 1)); echo "ok    $1"; }
bad() { failed=$((failed + 1)); echo "FAIL  $1"; [ -z "${2:-}" ] || echo "$2" | sed 's/^/      | /'; }

# mk OUT [python statements changing the dict `t` before it is packed]
mk() { python3 -I - "$1" "${2:-pass}" <<'PY'
import struct, sys
def fmt(ch, rate, bits, blob):
    return struct.pack('<HHIIHHHHI', 0xFFFE, ch, rate, rate * ch * bits // 8, ch * bits // 8, bits, 22, bits,
                       (1 << ch) - 1) + bytes(range(16)) + struct.pack('<I', len(blob)) + blob
def ep(link, dev, direction, caps, fmts, devinfo=True):
    body = struct.pack('<BBHHHIBBB', link, 0, 0x8086, dev, 1, 1, 0, direction, 0)
    body += struct.pack('<I', len(caps)) + caps + bytes([len(fmts)]) + b''.join(fmts) + (b'\0' if devinfo else b'')
    return struct.pack('<I', 4 + len(body)) + body
t = {'oem': b'HPQOEM', 'rev': 0,
     'dmic_caps': bytes([0, 1, 0x0f]) + bytes(45),
     'dmic_fmts': [(2, 48000, 16, bytes([0x11]) * 64), (2, 48000, 32, bytes([0x22]) * 64)],
     'ssp_blob': bytes([0x33]) * 20, 'extra_eps': 0, 'trailing': b'\0' * 8, 'devinfo': True,
     'len_delta': 0, 'count_delta': 0, 'ep0_len_delta': 0, 'fmt_size_delta': 0}
exec(sys.argv[2])
dm = [fmt(c, r, b, x) for c, r, b, x in t['dmic_fmts']]
if t['fmt_size_delta']:
    blob = t['dmic_fmts'][0][3]
    dm[0] = dm[0][:40] + struct.pack('<I', len(blob) + t['fmt_size_delta']) + blob
e0 = ep(2, 0xae20, 1, t['dmic_caps'], dm, t['devinfo'])
if t['ep0_len_delta']:
    e0 = struct.pack('<I', len(e0) + t['ep0_len_delta']) + e0[4:]
e1 = ep(3, 0xae30, 0, b'\0', [fmt(1, 16000, 16, t['ssp_blob'])], t['devinfo'])
eps = [e0, e1][:2 + t['extra_eps']] if t['extra_eps'] <= 0 else [e0, e1]
body = bytes([len(eps) + t['count_delta']]) + b''.join(eps) + t['trailing']
hdr = struct.pack('<4sIBB6s8sI4sI', b'NHLT', 36 + len(body) + t['len_delta'], t['rev'], 0, t['oem'], b'TABLE   ', 1, b'ACPI', 1)
d = bytearray(hdr + body)
d[9] = (256 - sum(d) % 256) % 256
open(sys.argv[1], 'wb').write(bytes(d))
PY
}
sig() { python3 -I "$P" "$1" --signature; }
refuse() {	# refuse NAME FILE GREP
	local rc=0 out
	out=$(python3 -I "$P" "$2" --json 2>&1) || rc=$?
	if [ "$rc" = 1 ] && grep -q -- "$3" <<<"$out" && ! grep -q Traceback <<<"$out"; then ok "$1"; else bad "$1 (rc=$rc)" "$out"; fi
}

mk "$T/ref.dat"
out=$(python3 -I "$P" "$T/ref.dat" --json)
python3 -I -c 'import json,sys; t=json.loads(sys.argv[1]); assert t["parser_version"]==2 and t["checksum_ok"] and len(t["endpoints"])==2 and t["endpoints"][0]["link"]=="PDM" and t["trailing_bytes"]==8 and len(t["dmic_signature"])==64' "$out" &&
	ok "valid table: structured output with parser version, checksum, endpoints, signature" || bad "valid table" "$out"
REF=$(sig "$T/ref.dat")
mk "$T/old.dat" "t['devinfo'] = False"
[ "$(sig "$T/old.dat")" = "$REF" ] && ok "older endpoints without a device-info count parse to the same signature" || bad "old layout"

# ---------------------------------------------------------------- V14: bounds
mk "$T/a.dat" "t['len_delta'] = 100";        refuse "V14 declared length beyond the file" "$T/a.dat" "declared length"
mk "$T/a.dat" "t['ep0_len_delta'] = 5000";   refuse "V14 endpoint longer than the table" "$T/a.dat" "outside the table"
mk "$T/a.dat" "t['fmt_size_delta'] = 4000";  refuse "V14 format config past its endpoint" "$T/a.dat" "format 0 config needs"
mk "$T/a.dat" "t['count_delta'] = 3";        refuse "V14 more endpoints counted than present" "$T/a.dat" "endpoint 2"
mk "$T/a.dat"; head -c 30 "$T/a.dat" > "$T/b.dat"; refuse "V14 truncated header" "$T/b.dat" "too short"
mk "$T/a.dat"; printf 'XXXX' | dd of="$T/a.dat" conv=notrunc 2>/dev/null; refuse "not an NHLT table" "$T/a.dat" "not NHLT"
mk "$T/a.dat" "t['ep0_len_delta'] = -60";    refuse "V14 endpoint shorter than its contents" "$T/a.dat" "needs"

# ---------------------------------------------------------------- V16: irrelevant changes keep the signature
for change in "t['oem'] = b'DELLXX'" "t['rev'] = 3" "t['ssp_blob'] = bytes([0x44]) * 20" "t['trailing'] = b'\\1' * 8"; do
	mk "$T/c.dat" "$change"
	[ "$(sig "$T/c.dat")" = "$REF" ] && ok "V16 same signature after: $change" || bad "V16 signature changed after: $change"
done
mk "$T/c.dat"; printf '\x55' | dd of="$T/c.dat" bs=1 seek=9 conv=notrunc 2>/dev/null
out=$(python3 -I "$P" "$T/c.dat" --json); [ "$(sig "$T/c.dat")" = "$REF" ] && grep -q '"checksum_ok": false' <<<"$out" &&
	ok "V16 bad checksum: reported, signature unchanged" || bad "V16 checksum"

# ---------------------------------------------------------------- V17: relevant changes are reported
v17() {	# v17 NAME CHANGE GREP
	mk "$T/d.dat" "$2"
	local d; d=$(python3 -I "$P" "$T/ref.dat" --diff "$T/d.dat")
	if [ "$(sig "$T/d.dat")" != "$REF" ] && grep -q -- "$3" <<<"$d"; then ok "$1"; else bad "$1" "$d"; fi
}
v17 "V17 one byte inside a DMIC format blob" "t['dmic_fmts'][0] = (2, 48000, 16, bytes([0x11]) * 63 + b'\\x12')" "format 0 config_sha256"
v17 "V17 4 mics instead of 2" "t['dmic_fmts'][0] = (4, 48000, 16, bytes([0x11]) * 64)" "format 0 channels: 2 vs 4"
v17 "V17 mic array geometry" "t['dmic_caps'] = bytes([0, 1, 0x0b]) + bytes(45)" "endpoint 0 config"
v17 "V17 a format less" "t['dmic_fmts'] = t['dmic_fmts'][:1]" "formats: 2 vs 1"
out=$(python3 -I "$P" "$T/ref.dat" --diff "$T/ref.dat"); grep -q "are the same" <<<"$out" && ok "diff of a table with itself: same" || bad "self diff" "$out"
mk "$T/e.dat" "t['dmic_fmts'] = []; t['dmic_caps'] = b''"
python3 -I - "$T/e.dat" <<'PY'
import struct, sys
d = bytearray(open(sys.argv[1], 'rb').read()); d[37 + 4] = 3	# endpoint 0 link: PDM -> SSP
d[9] = 0; d[9] = (256 - sum(d) % 256) % 256; open(sys.argv[1], 'wb').write(bytes(d))
PY
rc=0; out=$(python3 -I "$P" "$T/e.dat" --signature 2>&1) || rc=$?
[ "$rc" = 1 ] && grep -q "no PDM capture endpoint" <<<"$out" && ok "no DMIC endpoint: no signature (never a made-up one)" || bad "no DMIC" "$out"

echo
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
