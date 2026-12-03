#!/usr/bin/env python3
"""ACPI NHLT (Intel Non-HD-Audio Link Table) parser, bounds-checked.

  python3 -I nhlt_parse.py NHLT.dat [--hex]      human-readable
  python3 -I nhlt_parse.py NHLT.dat --json       structured output (parser_version, endpoints, signature)
  python3 -I nhlt_parse.py NHLT.dat --signature  only the normalized DMIC signature
  python3 -I nhlt_parse.py A.dat --diff B.dat    what differs between two tables' DMIC capture endpoints

Every read is checked against the table length (the declared length must fit in the file, every
endpoint must fit in the table, every sub-structure in its endpoint); a table that breaks that is
refused (exit 1), nothing is guessed.

The signature describes only what the DMIC capture path depends on: for each PDM capture endpoint
its link instance, device id, direction, the mic-array configuration bytes and every format
(channels, rate, container/valid bits, channel mask) with the SHA-256 of its configuration blob.
OEM fields, checksum, table revision and the other links (SSP/I2S, Bluetooth) are left out, so a
BIOS update that only touches those keeps the signature. Configuration blobs are hashed, never
dropped or zeroed: a change inside one changes the signature. NORMALIZER is stored with every
signature; a new normalization gets a new number.
"""
import hashlib
import json
import struct
import sys

PARSER_VERSION = 2
NORMALIZER = 1

LINK = {0: "HDA", 1: "DSP", 2: "PDM", 3: "SSP", 5: "SoundWire", 6: "UAOL"}
DIR = {0: "render", 1: "capture", 2: "render+capture", 3: "render-loopback"}
ARRAY = {0xA: "small linear 2-mic", 0xB: "big linear 2-mic", 0xC: "linear 4-mic 1st geom",
         0xD: "planar L 4-mic", 0xE: "linear 4-mic 2nd geom", 0xF: "vendor defined"}


class NhltError(Exception):
    pass


class Reader:
    def __init__(self, data, start, end, what):
        if not 0 <= start <= end <= len(data):
            raise NhltError('%s: range %d..%d outside the table (%d bytes)' % (what, start, end, len(data)))
        self.d, self.off, self.end, self.what = data, start, end, what

    def take(self, n, what):
        if n < 0 or self.off + n > self.end:
            raise NhltError('%s: %s needs %d bytes at %d, %s ends at %d' % (self.what, what, n, self.off, self.what, self.end))
        b = self.d[self.off:self.off + n]
        self.off += n
        return b

    def u8(self, what):
        return self.take(1, what)[0]

    def unpack(self, fmt, what):
        return struct.unpack(fmt, self.take(struct.calcsize(fmt), what))

    def blob(self, what):
        (n,) = self.unpack('<I', what + ' size')
        return self.take(n, what)


def parse(data):
    if len(data) < 37:
        raise NhltError('too short for an ACPI header + endpoint count (%d bytes)' % len(data))
    sig, length, rev, csum = struct.unpack_from('<4sIBB', data, 0)
    if sig != b'NHLT':
        raise NhltError('signature %r, not NHLT' % sig)
    if length < 37 or length > len(data):
        raise NhltError('declared length %d, file has %d bytes' % (length, len(data)))
    table = {
        'parser_version': PARSER_VERSION, 'length': length, 'revision': rev,
        'checksum_ok': sum(data[:length]) % 256 == 0,
        'oem_id': data[10:16].decode('ascii', 'replace').rstrip('\0 '),
        'oem_table_id': data[16:24].decode('ascii', 'replace').rstrip('\0 '),
        'endpoints': [],
    }
    r = Reader(data, 36, length, 'table')
    count = r.u8('endpoint count')
    for e in range(count):
        start = r.off
        (elen,) = struct.unpack('<I', r.take(4, 'endpoint %d length' % e))
        if elen < 19 + 4 + 1:
            raise NhltError('endpoint %d: length %d is too small' % (e, elen))
        er = Reader(data, start + 4, start + elen, 'endpoint %d' % e)
        r.take(elen - 4, 'endpoint %d' % e)		# the table reader skips the whole endpoint
        link, inst, ven, dev, erev, subsys, dtype, direction, vbus = er.unpack('<BBHHHIBBB', 'endpoint header')
        caps = er.blob('device specific config')
        ep = {'index': e, 'link': LINK.get(link, link), 'link_type': link, 'instance': inst,
              'vendor': ven, 'device': dev, 'revision': erev, 'subsystem': subsys, 'device_type': dtype,
              'direction': DIR.get(direction, direction), 'direction_code': direction, 'virtual_bus': vbus,
              'config': caps.hex(), 'formats': []}
        if link == 2 and len(caps) >= 3 and caps[1] == 1:
            ep['mic_array'] = {'virtual_slot': caps[0], 'array_type': caps[2],
                               'array_name': ARRAY.get(caps[2] & 0xF, '?')}
        nfmt = er.u8('format count')
        for f in range(nfmt):
            (tag, ch, rate, avg, align, bits, cbsize, valid, chmask) = er.unpack('<HHIIHHHHI', 'format %d' % f)
            guid = er.take(16, 'format %d subformat' % f)
            fcfg = er.blob('format %d config' % f)
            ep['formats'].append({'channels': ch, 'rate_hz': rate, 'container_bits': bits, 'valid_bits': valid,
                                  'channel_mask': chmask, 'subformat': guid.hex(), 'config_bytes': len(fcfg),
                                  'config_sha256': hashlib.sha256(fcfg).hexdigest(), 'config': fcfg.hex()})
        # newer tables: a device-info count (and entries) after the formats; older ones end here
        rest = er.end - er.off
        if rest:
            ndev = er.u8('device info count')
            ep['device_info'] = er.take(er.end - er.off, 'device info').hex()
            ep['device_info_count'] = ndev
        table['endpoints'].append(ep)
    table['trailing_bytes'] = length - r.off
    return table


def dmic_capture(table):
    return [e for e in table['endpoints'] if e['link_type'] == 2 and e['direction_code'] in (1, 2)]


def signature_input(table):
    eps = []
    for e in dmic_capture(table):
        eps.append({'instance': e['instance'], 'device': e['device'], 'direction': e['direction_code'],
                    'config': e['config'],
                    'formats': [{k: f[k] for k in ('channels', 'rate_hz', 'container_bits', 'valid_bits',
                                                   'channel_mask', 'subformat', 'config_sha256')}
                                for f in e['formats']]})
    return {'normalizer': NORMALIZER, 'dmic_capture_endpoints': eps}


def signature(table):
    s = signature_input(table)
    if not s['dmic_capture_endpoints']:
        return None
    return hashlib.sha256(json.dumps(s, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def diff(a, b):
    sa, sb = signature_input(a)['dmic_capture_endpoints'], signature_input(b)['dmic_capture_endpoints']
    out = []
    if len(sa) != len(sb):
        out.append('DMIC capture endpoints: %d vs %d' % (len(sa), len(sb)))
    for i, (x, y) in enumerate(zip(sa, sb)):
        for k in ('instance', 'device', 'direction', 'config'):
            if x[k] != y[k]:
                out.append('endpoint %d %s: %s vs %s' % (i, k, x[k], y[k]))
        if len(x['formats']) != len(y['formats']):
            out.append('endpoint %d formats: %d vs %d' % (i, len(x['formats']), len(y['formats'])))
        for j, (f, g) in enumerate(zip(x['formats'], y['formats'])):
            for k in f:
                if f[k] != g[k]:
                    out.append('endpoint %d format %d %s: %s vs %s' % (i, j, k, f[k], g[k]))
    return out


def show(table, hexdump):
    print('table NHLT length %d revision %d checksum %s, %d endpoint(s)'
          % (table['length'], table['revision'], 'ok' if table['checksum_ok'] else 'BAD', len(table['endpoints'])))
    for e in table['endpoints']:
        print('\n[endpoint %d] link=%s instance=%d device=0x%04x rev=0x%x subsys=0x%08x dir=%s vbus=%d'
              % (e['index'], e['link'], e['instance'], e['device'], e['revision'], e['subsystem'], e['direction'],
                 e['virtual_bus']))
        print('  device specific config: %d bytes' % (len(e['config']) // 2))
        if 'mic_array' in e:
            m = e['mic_array']
            print('    virtual_slot=%d mic array type 0x%02x (%s)' % (m['virtual_slot'], m['array_type'], m['array_name']))
        for i, f in enumerate(e['formats']):
            print('   [%d] %dch %dHz container=%dbit valid=%dbit chmask=0x%x -> config %d bytes sha256 %s'
                  % (i, f['channels'], f['rate_hz'], f['container_bits'], f['valid_bits'], f['channel_mask'],
                     f['config_bytes'], f['config_sha256'][:16]))
            if hexdump and f['config']:
                print('      ' + f['config'][:192])
        if 'device_info_count' in e:
            print('  device info entries: %d' % e['device_info_count'])
    if table['trailing_bytes']:
        print('\ntrailing data after the endpoints: %d bytes' % table['trailing_bytes'])
    s = signature(table)
    print('\nDMIC signature (normalizer %d): %s' % (NORMALIZER, s or 'none (no PDM capture endpoint)'))


def load(path):
    try:
        with open(path, 'rb') as f:
            return parse(f.read())
    except OSError as e:
        raise NhltError('cannot read %s (%s)' % (path, e))


def main(argv):
    if len(argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    try:
        t = load(argv[1])
        if '--diff' in argv:
            i = argv.index('--diff')
            if i + 1 >= len(argv):
                sys.stderr.write(__doc__)
                return 2
            d = diff(t, load(argv[i + 1]))
            print('\n'.join(d) if d else 'DMIC capture endpoints are the same')
            return 0
        if '--json' in argv:
            t['dmic_signature'] = signature(t)
            t['normalizer'] = NORMALIZER
            print(json.dumps(t, indent=1, sort_keys=True))
        elif '--signature' in argv:
            s = signature(t)
            if not s:
                raise NhltError('no PDM capture endpoint')
            print(s)
        else:
            show(t, '--hex' in argv)
    except NhltError as e:
        sys.stderr.write('error: NHLT: %s\n' % e)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
