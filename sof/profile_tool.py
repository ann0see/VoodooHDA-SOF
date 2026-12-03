#!/usr/bin/env python3
"""The SOF profile catalog (sof/profiles.json): check it, compare new data with it, generate tables.

  python3 -I sof/profile_tool.py check     CATALOG HEADER
  python3 -I sof/profile_tool.py firmware  CATALOG HEADER [--profiles a,b]   "<symbol> <file> <sha256>" per blob
  python3 -I sof/profile_tool.py generate  CATALOG HEADER OUT.cpp [--profiles a,b]
  python3 -I sof/profile_tool.py inventory CATALOG HEADER [--profiles a,b]   build-info record (plan 18.3)
  python3 -I sof/profile_tool.py manifest  CATALOG HEADER [--profiles a,b]   the same as JSON (kext Info.plist)
  python3 -I sof/profile_tool.py golden    CATALOG HEADER PROFILE_ID
  python3 -I sof/profile_tool.py compare   CATALOG HEADER REPLAY.json [--nhlt-signature SHA]
  python3 -I sof/profile_tool.py matrix    CATALOG HEADER                  support table (markdown)

CATALOG is sof/profiles.json, HEADER tranc/VoodooHDASof.h (limits, offsets and the driver's capture
format are read from it). The catalog (schema 2):
  platforms   a DSP family the driver has a backend for: backend, candidate PCI IDs, capture modes,
              allowed quirks
  firmware    one entry per signed blob; version and ABI are checked against the blob's manifest
  topologies  an IPC3 message list cut into named operations and controls; resource IDs checked
  profiles    a device: match rules (PCI + optional subsystem/revision), platform, firmware,
              topology, capture format, NHLT signature, quirks, status, tested features
  unsupported PCI IDs that are known and refused on purpose, with the reason the driver logs

Everything is checked here, in user space, before anything reaches the kernel. Exit 1 with a message
on the first problem. --profiles builds a kext with only those profiles (and the firmware/topologies
they use).
"""
import hashlib
import json
import os
import re
import struct
import sys

SCHEMA = 2
# what the driver implements; anything else is refused, never guessed
BACKENDS = {'ipc3-cavs': 'IPC3'}
KNOWN_QUIRKS = ()		# typed exceptions the driver implements: none yet
STATUSES = ('reference-tested', 'candidate')
TESTED_KEYS = ('capture', 'noise_reduction', 'mute_volume', 'two_inputs', 'long_capture', 'd0i3',
               'sleep_wake', 'noise_gate')
TESTED_VALUES = ('yes', 'no', 'partial', 'experimental', 'untested')
OPS = ('init', 'pcm_params', 'trigger_start', 'trigger_stop', 'pcm_free', 'teardown')
MAX_MESSAGES = 256
MAX_MATCHES = 64

CMDS = {	# IPC3 global|command words (sound/soc/sof/ipc3.c, include/sound/sof/header.h)
    'CTX_RESTORE': 0x40020000, 'PIPE_NEW': 0x30100000, 'PIPE_FREE': 0x30110000,
    'PIPE_COMPLETE': 0x30130000, 'COMP_NEW': 0x30010000, 'COMP_FREE': 0x30020000,
    'COMP_CONNECT': 0x30030000, 'BUFFER_NEW': 0x30200000, 'BUFFER_FREE': 0x30210000,
    'CONFIG': 0x80010000, 'SET_VALUE': 0x50010000, 'SET_DATA': 0x50030000,
    'PCM_PARAMS': 0x60010000, 'PCM_FREE': 0x60030000, 'TRIG_START': 0x60040000,
    'TRIG_STOP': 0x60050000,
}
INIT_TYPES = {'CTX_RESTORE', 'PIPE_NEW', 'COMP_NEW', 'CONFIG', 'BUFFER_NEW', 'SET_DATA', 'SET_VALUE',
              'COMP_CONNECT', 'PIPE_COMPLETE'}
SINGLE = {'pcm_params': 'PCM_PARAMS', 'trigger_start': 'TRIG_START', 'trigger_stop': 'TRIG_STOP',
          'pcm_free': 'PCM_FREE'}
FREES = {'COMP_NEW': 'COMP_FREE', 'BUFFER_NEW': 'BUFFER_FREE', 'PIPE_NEW': 'PIPE_FREE'}
NO_CREATOR = 0xFFFF
ID_RE = re.compile(r'^[a-z0-9][a-z0-9.-]{0,47}$')
PCI_RE = re.compile(r'^([0-9a-f]{4}):([0-9a-f]{4})$')


def die(msg):
    sys.stderr.write('error: profiles: %s\n' % msg)
    sys.exit(1)


def keys(obj, where, required, optional=()):
    if not isinstance(obj, dict):
        die('%s is not an object' % where)
    for k in required:
        if k not in obj:
            die('%s has no "%s"' % (where, k))
    for k in obj:
        if k not in required and k not in optional:
            die('%s: unknown key "%s"' % (where, k))


def ident(v, where):
    if not isinstance(v, str) or not ID_RE.match(v):
        die('%s: id %r (lowercase letters, digits, "-" and ".", at most 48)' % (where, v))
    return v


def intval(v, where, lo=None, hi=None):
    if not isinstance(v, int) or isinstance(v, bool):
        die('%s is not an integer' % where)
    if (lo is not None and v < lo) or (hi is not None and v > hi):
        die('%s = %d outside %s..%s' % (where, v, lo, hi))
    return v


def text(v, where, maxlen=96):
    if not isinstance(v, str) or not v or len(v) > maxlen or any(c in v for c in '"\\') or not v.isprintable():
        die('%s: %r is not a short plain string' % (where, v))
    return v


def lst(v, where, empty_ok=False):
    if not isinstance(v, list) or (not v and not empty_ok):
        die('%s must be a %slist' % (where, '' if empty_ok else 'non-empty '))
    return v


def pci(v, where, intel=True):
    m = PCI_RE.match(v) if isinstance(v, str) else None
    if not m:
        die('%s: %r is not a lowercase "vvvv:dddd" id' % (where, v))
    if intel and m.group(1) != '8086':
        die('%s: %s is not an Intel id' % (where, v))
    return int(m.group(1), 16), int(m.group(2), 16)


def relpath(base, v, where):
    """a file inside the catalog's directory: relative, no '..', no links, exists"""
    if not isinstance(v, str) or not re.match(r'^[A-Za-z0-9._/-]{1,128}$', v) or v.startswith('/') \
            or any(p in ('', '.', '..') for p in v.split('/')):
        die('%s: path %r must be relative and stay inside %s' % (where, v, base))
    cur = base
    for p in v.split('/'):
        cur = os.path.join(cur, p)
        if os.path.islink(cur):
            die('%s: %s is a symbolic link' % (where, v))
    if not os.path.isfile(cur):
        die('%s: %s not found' % (where, v))
    return cur


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for b in iter(lambda: f.read(65536), b''):
            h.update(b)
    return h.hexdigest()


def sums(base):
    p = os.path.join(base, 'SHA256SUMS')
    out = {}
    try:
        with open(p) as f:
            for line in f:
                m = re.match(r'^([0-9a-f]{64})  (\S+)$', line.rstrip('\n'))
                if not m:
                    die('SHA256SUMS: bad line %r' % line)
                out[m.group(2)] = m.group(1)
    except OSError as e:
        die('cannot read %s (%s)' % (p, e))
    return out


def hashed(base, rel, table, where):
    full = relpath(base, rel, where)
    if rel not in table:
        die('%s: %s is not listed in SHA256SUMS' % (where, rel))
    have = sha256(full)
    if have != table[rel]:
        die('%s: %s SHA-256 %s, SHA256SUMS says %s' % (where, rel, have, table[rel]))
    return full, have


def header_values(path):
    try:
        with open(path) as f:
            h = f.read()
    except OSError as e:
        die('cannot read %s (%s)' % (path, e))

    def num(name):
        m = re.search(r'^#define\s+%s\s+(0x[0-9a-fA-F]+|\d+)U?\b' % name, h, re.M)
        if not m:
            die('%s not found in %s' % (name, path))
        return int(m.group(1), 0)
    m = re.search(r'^#define\s+SOF_CTRL_CHAN_VALUE\(ch\)\s+\((\d+)\s*\+\s*(\d+)\s*\*\s*\(ch\)\)', h, re.M)
    if not m:
        die('SOF_CTRL_CHAN_VALUE(ch) not found in %s' % path)
    return {
        'max': num('SOF_IPC_MSG_MAX_SIZE'),
        'xman': num('SOF_EXT_MAN_MAGIC'),
        'set_value_min': int(m.group(1)) + int(m.group(2)) + 4,	# chanv[1].value, 4 bytes
        'pcm_params_min': max(num('SOF_PCMP_PHY_ADDR') + 4, num('SOF_PCMP_PAGES') + 4,
                              num('SOF_PCMP_SIZE') + 4, num('SOF_PCMP_STREAM_TAG') + 2),
        'capture': {'rate_hz': num('SOF_DMIC_RATE'), 'channels': num('SOF_DMIC_CHANNELS'),
                    'bits': num('SOF_DMIC_BITS'), 'ring_bytes': num('SOF_DMIC_BUF_SIZE'),
                    'period_bytes': num('SOF_DMIC_PERIOD')},
    }


# ---------------------------------------------------------------- capture spec (plan 15.4)
CAPTURE_KEYS = ('rate_hz', 'channels', 'bits', 'ring_bytes', 'period_bytes')


def capture(v, where, hv):
    keys(v, where, CAPTURE_KEYS)
    c = {k: intval(v[k], '%s.%s' % (where, k)) for k in CAPTURE_KEYS}
    if c['rate_hz'] not in (8000, 16000, 32000, 44100, 48000, 96000):
        die('%s: rate %d Hz is not a standard rate' % (where, c['rate_hz']))
    if not 1 <= c['channels'] <= 8 or c['bits'] not in (16, 24, 32):
        die('%s: %d channels / %d bits out of range' % (where, c['channels'], c['bits']))
    frame = c['channels'] * c['bits'] // 8
    if not 0 < c['period_bytes'] <= c['ring_bytes'] <= 1 << 20:
        die('%s: ring %d / period %d bytes (0 < period <= ring <= 1 MiB)' % (where, c['ring_bytes'], c['period_bytes']))
    if c['ring_bytes'] % c['period_bytes'] or c['period_bytes'] % frame or c['period_bytes'] % 128:
        die('%s: ring must be whole periods, a period whole frames (%d bytes) and 128-byte aligned' % (where, frame))
    if c != hv['capture']:
        die('%s: %s is not the format the driver is built for (%s); other formats need DMA, CoreAudio and '
            'RNNoise changes first' % (where, fmt_capture(c), fmt_capture(hv['capture'])))
    return c


def fmt_capture(c):
    return '%d Hz/%d ch/%d bit, ring %d, period %d' % (c['rate_hz'], c['channels'], c['bits'], c['ring_bytes'],
                                                       c['period_bytes'])


# ---------------------------------------------------------------- firmware manifest
def fw_manifest(path, hv, where):
    with open(path, 'rb') as f:
        d = f.read()
    if len(d) < 16 or struct.unpack_from('<I', d, 0)[0] != hv['xman']:
        die('%s: no SOF extended manifest ("XMan")' % where)
    full, hsz = struct.unpack_from('<II', d, 4)
    if not 16 <= hsz < full <= len(d):
        die('%s: extended manifest header out of range' % where)
    off = hsz
    while off + 8 <= full:
        typ, size = struct.unpack_from('<II', d, off)
        if size < 8 or off + size > full:
            die('%s: extended manifest element at %d out of range' % (where, off))
        if typ == 0 and size >= 8 + 4 + 8 + 28 + 4:	# SOF_EXT_MAN_ELEM_FW_VERSION: sof_ipc_fw_version
            ma, mi, mc = struct.unpack_from('<HHH', d, off + 12)
            abi = struct.unpack_from('<I', d, off + 12 + 8 + 28)[0]
            return '%d.%d.%d' % (ma, mi, mc), abi
        off += size
    die('%s: no FW_VERSION element in the extended manifest' % where)


def abi_word(s, where):
    m = re.match(r'^(\d{1,3}):(\d{1,4}):(\d{1,4})$', s) if isinstance(s, str) else None
    if not m or int(m.group(1)) > 255 or int(m.group(2)) > 4095 or int(m.group(3)) > 4095:
        die('%s: abi %r is not "major:minor:patch"' % (where, s))
    return (int(m.group(1)) << 24) | (int(m.group(2)) << 12) | int(m.group(3))


# ---------------------------------------------------------------- IPC messages and topologies
def load_messages(path, hv, where):
    try:
        with open(path) as f:
            msgs = json.load(f)
    except (OSError, ValueError) as e:
        die('%s: cannot read %s (%s)' % (where, path, e))
    if not isinstance(msgs, list) or not 1 <= len(msgs) <= MAX_MESSAGES:
        die('%s: the replay must be a list of 1..%d messages' % (where, MAX_MESSAGES))
    out = []
    for i, m in enumerate(msgs):
        w = '%s message %d' % (where, i)
        keys(m, w, ('seq', 'cmd', 'size', 'type', 'payload'), ('time', 'glb', 'context'))	# trace metadata, unused
        if intval(m['seq'], w + ' seq') != i:
            die('%s: seq is %r' % (w, m['seq']))
        if not isinstance(m['type'], str) or m['type'] not in CMDS:
            die('%s: unknown type %r' % (w, m['type']))
        if not isinstance(m['cmd'], str) or not re.match(r'^0x[0-9a-fA-F]{1,8}$', m['cmd']):
            die('%s: cmd %r is not a 32-bit hex number' % (w, m['cmd']))
        cmd = int(m['cmd'], 16)
        if cmd != CMDS[m['type']]:
            die('%s (%s): cmd 0x%08x, expected 0x%08x' % (w, m['type'], cmd, CMDS[m['type']]))
        size = intval(m['size'], w + ' size')
        if not 8 <= size <= hv['max']:
            die('%s: size %d outside 8..%d' % (w, size, hv['max']))
        if not isinstance(m['payload'], str) or not re.match(r'^([0-9a-fA-F]{2})*$', m['payload']):
            die('%s: payload is not hex' % w)
        p = bytes.fromhex(m['payload'])
        if len(p) != size - 8:
            die('%s: payload %d bytes, size says %d' % (w, len(p), size - 8))
        out.append({'type': m['type'], 'cmd': cmd, 'size': size, 'payload': p})
    return out


def word(m, i, w):
    if len(m['payload']) < 4 * (i + 1):
        die('%s: %s payload too short for its IDs' % (w, m['type']))
    return struct.unpack_from('<I', m['payload'], 4 * i)[0]


def check_resources(msgs, spans, w):
    """IPC3 resource IDs (first payload word of PIPE/COMP/BUFFER_NEW and of every FREE): every
    reference must name something created, every free a resource of the right kind created in init.
    Returns, per message, the init index that created what it frees (NO_CREATOR otherwise)."""
    a, b = spans['init']
    kind, created_at, pipes = {}, {}, set()
    for i in range(a, b + 1):
        m = msgs[i]
        if m['type'] in FREES:
            rid = word(m, 0, '%s message %d' % (w, i))
            if rid in kind:
                die('%s: message %d creates ID %d again' % (w, i, rid))
            kind[rid], created_at[rid] = m['type'], i
            if m['type'] == 'PIPE_NEW':
                pipes.add(rid)
    comps = {r for r, k in kind.items() if k == 'COMP_NEW'}
    for i in range(a, b + 1):
        m, mw = msgs[i], '%s message %d (%s)' % (w, i, msgs[i]['type'])
        if m['type'] == 'COMP_CONNECT':
            for j, what in ((0, 'source'), (1, 'sink')):
                rid = word(m, j, mw)
                if rid not in kind or kind[rid] == 'PIPE_NEW' or created_at[rid] > i:
                    die('%s: %s ID %d was not created before' % (mw, what, rid))
        elif m['type'] == 'PIPE_COMPLETE':
            if word(m, 0, mw) not in pipes:
                die('%s: pipeline ID %d was not created' % (mw, word(m, 0, mw)))
        elif m['type'] == 'PIPE_NEW':
            if word(m, 2, mw) not in comps:
                die('%s: scheduling component ID %d is not created in init' % (mw, word(m, 2, mw)))
        elif m['type'] in ('SET_VALUE', 'SET_DATA'):
            rid = word(m, 1, mw)
            if rid not in comps or created_at[rid] > i:
                die('%s: component ID %d was not created before' % (mw, rid))
    for op in ('pcm_params', 'trigger_start', 'trigger_stop', 'pcm_free'):
        i = spans[op][0]
        if word(msgs[i], 0, '%s %s' % (w, op)) not in comps:
            die('%s: %s names component ID %d, which init does not create' % (w, op, word(msgs[i], 0, w)))
    creator = [NO_CREATOR] * len(msgs)
    freed = set()
    a, b = spans['teardown']
    for i in range(a, b + 1):
        m, mw = msgs[i], '%s message %d (%s)' % (w, i, msgs[i]['type'])
        rid = word(m, 0, mw)
        if rid not in kind or FREES[kind[rid]] != m['type']:
            die('%s: frees ID %d, which init does not create as %s' % (mw, rid,
                {v: k for k, v in FREES.items()}[m['type']]))
        if rid in freed:
            die('%s: ID %d freed twice' % (mw, rid))
        freed.add(rid)
        creator[i] = created_at[rid]
    missing = sorted(set(kind) - freed)
    if missing:
        die('%s: teardown does not free ID(s) %s' % (w, ', '.join(map(str, missing))))
    return creator


def check_topology(t, msgs, hv):
    """the operations must cover the list exactly once, in order, each with the shape the driver needs"""
    w = 'topology %s' % t['id']
    keys(t['ops'], w + ' ops', OPS)
    spans, nxt = {}, 0
    for op in OPS:
        s = t['ops'][op]
        if not isinstance(s, list) or len(s) != 2:
            die('%s: ops.%s must be [first, last]' % (w, op))
        a, b = intval(s[0], '%s ops.%s' % (w, op)), intval(s[1], '%s ops.%s' % (w, op))
        if a != nxt or b < a or b >= len(msgs):
            die('%s: ops.%s [%d, %d] must start at %d and stay inside %d messages (ops in order, no gaps)'
                % (w, op, a, b, nxt, len(msgs)))
        spans[op] = (a, b)
        nxt = b + 1
    if nxt != len(msgs):
        die('%s: messages %d..%d belong to no operation' % (w, nxt, len(msgs) - 1))
    ty = [m['type'] for m in msgs]
    a, b = spans['init']
    init = ty[a:b + 1]
    if init[0] != 'CTX_RESTORE' or init[-1] != 'PIPE_COMPLETE':
        die('%s: init must start with CTX_RESTORE and end with PIPE_COMPLETE' % w)
    bad = [x for x in init if x not in INIT_TYPES]
    if bad:
        die('%s: %s does not belong in init' % (w, bad[0]))
    if init.count('PIPE_COMPLETE') != 1 or init.count('CTX_RESTORE') != 1:
        die('%s: init needs exactly one CTX_RESTORE and one PIPE_COMPLETE' % w)
    for op, typ in SINGLE.items():
        a, b = spans[op]
        if a != b or ty[a] != typ:
            die('%s: %s must be exactly one %s' % (w, op, typ))
    a, b = spans['teardown']
    down = ty[a:b + 1]
    if any(x not in FREES.values() for x in down) or down[-1] != 'PIPE_FREE':
        die('%s: teardown may only free (COMP/BUFFER/PIPE_FREE) and must end with PIPE_FREE' % w)
    for new, free in FREES.items():
        if init.count(new) != down.count(free):
            die('%s: init creates %d %s, teardown frees %d (%s)' % (w, init.count(new), new, down.count(free), free))
    p = msgs[spans['pcm_params'][0]]['payload']
    if len(p) < hv['pcm_params_min']:
        die('%s: PCM_PARAMS payload %d bytes, the driver patches up to byte %d' % (w, len(p), hv['pcm_params_min']))
    keys(t['controls'], w + ' controls', ('switch', 'volume'))
    a, b = spans['init']
    for c in ('switch', 'volume'):
        i = intval(t['controls'][c], '%s controls.%s' % (w, c))
        if not a <= i <= b or ty[i] != 'SET_VALUE':
            die('%s: controls.%s = %d must be a SET_VALUE inside init' % (w, c, i))
        if len(msgs[i]['payload']) < hv['set_value_min']:
            die('%s: controls.%s payload %d bytes, the driver patches up to byte %d'
                % (w, c, len(msgs[i]['payload']), hv['set_value_min']))
    if t['controls']['switch'] == t['controls']['volume']:
        die('%s: switch and volume are the same message' % w)
    creator = check_resources(msgs, spans, w)
    return spans, creator


def wire(msgs):
    return b''.join(m['cmd'].to_bytes(4, 'little') + m['size'].to_bytes(4, 'little') + m['payload'] for m in msgs)


# ---------------------------------------------------------------- the catalog
def load(catalog, header):
    hv = header_values(header)
    base = os.path.dirname(os.path.abspath(catalog))
    table = sums(base)
    try:
        with open(catalog) as f:
            raw = f.read()
        c = json.loads(raw)
    except (OSError, ValueError) as e:
        die('cannot read %s (%s)' % (catalog, e))
    keys(c, 'catalog', ('schema_version', 'platforms', 'firmware', 'topologies', 'profiles'), ('unsupported',))
    if c['schema_version'] != SCHEMA:
        die('schema_version %r, this tool reads %d' % (c['schema_version'], SCHEMA))
    for k in ('platforms', 'firmware', 'topologies', 'profiles'):
        lst(c[k], '"%s"' % k)

    plat = {}
    for p in c['platforms']:
        keys(p, 'platform entry', ('id', 'backend', 'pci', 'capture_modes', 'quirks'))
        pid = ident(p['id'], 'platform')
        w = 'platform %s' % pid
        if pid in plat:
            die('%s: id used twice' % w)
        if p['backend'] not in BACKENDS:
            die('%s: backend %r is not implemented by the driver (only %s; ACE/IPC4 needs its own)'
                % (w, p['backend'], ', '.join(BACKENDS)))
        ids = [pci(s, '%s pci' % w) for s in lst(p['pci'], w + ' pci')]
        modes = [capture(m, '%s capture_modes[%d]' % (w, i), hv) for i, m in enumerate(lst(p['capture_modes'], w + ' capture_modes'))]
        quirks = lst(p['quirks'], w + ' quirks', True)
        for q in quirks:
            if q not in KNOWN_QUIRKS:
                die('%s: quirk %r is not implemented by the driver' % (w, q))
        plat[pid] = {'id': pid, 'backend': p['backend'], 'ipc': BACKENDS[p['backend']], 'pci': ids,
                     'capture_modes': modes, 'quirks': list(quirks)}
    seen_pci = {}
    for p in plat.values():
        for i in p['pci']:
            if i in seen_pci:
                die('platform %s: PCI %04x:%04x is also a candidate of platform %s' % (p['id'], i[0], i[1], seen_pci[i]))
            seen_pci[i] = p['id']

    fw, fw_by_hash = {}, {}
    for f in c['firmware']:
        keys(f, 'firmware entry', ('id', 'file', 'ipc', 'version', 'abi', 'platforms'), ('source', 'licence'))
        fid = ident(f['id'], 'firmware')
        w = 'firmware %s' % fid
        if fid in fw:
            die('%s: id used twice' % w)
        if f['ipc'] != 'IPC3':
            die('%s: ipc %r is not supported (IPC3 only; IPC4/ACE needs its own backend)' % (w, f['ipc']))
        for p in lst(f['platforms'], w + ' platforms'):
            if p not in plat:
                die('%s: unknown platform %r' % (w, p))
            if plat[p]['ipc'] != f['ipc']:
                die('%s: platform %s speaks %s, the firmware %s' % (w, p, plat[p]['ipc'], f['ipc']))
        if 'source' in f:
            text(f['source'], w + ' source')
        if 'licence' in f:
            relpath(base, f['licence'], w + ' licence')
        full, h = hashed(base, f['file'], table, w)
        if h in fw_by_hash:
            die('%s: same content as firmware %s (one blob, one entry)' % (w, fw_by_hash[h]))
        version, abi = fw_manifest(full, hv, w)
        if f['version'] != version:
            die('%s: version %r, the blob says %s' % (w, f['version'], version))
        if abi_word(f['abi'], w) != abi:
            die('%s: abi %s, the blob says %d:%d:%d' % (w, f['abi'], abi >> 24, (abi >> 12) & 0xfff, abi & 0xfff))
        fw_by_hash[h] = fid
        fw[fid] = {'id': fid, 'file': f['file'], 'sha256': h, 'size': os.path.getsize(full), 'ipc': f['ipc'],
                   'version': version, 'abi': abi, 'abi_text': f['abi'], 'platforms': list(f['platforms'])}

    topo, topo_by_hash = {}, {}
    for t in c['topologies']:
        keys(t, 'topology entry', ('id', 'replay', 'ipc', 'ops', 'controls'))
        tid = ident(t['id'], 'topology')
        w = 'topology %s' % tid
        if tid in topo:
            die('%s: id used twice' % w)
        if t['ipc'] != 'IPC3':
            die('%s: ipc %r is not supported' % (w, t['ipc']))
        full, h = hashed(base, t['replay'], table, w)
        msgs = load_messages(full, hv, w)
        spans, creator = check_topology(t, msgs, hv)
        content = hashlib.sha256(wire(msgs)).hexdigest()
        if content in topo_by_hash:
            die('%s: same messages as topology %s (share it instead)' % (w, topo_by_hash[content]))
        topo_by_hash[content] = tid
        topo[tid] = {'id': tid, 'replay': t['replay'], 'sha256': h, 'content': content, 'ipc': t['ipc'],
                     'msgs': msgs, 'spans': spans, 'controls': dict(t['controls']), 'creator': creator}

    prof, rules = {}, {}
    for p in c['profiles']:
        keys(p, 'profile entry', ('id', 'label', 'platform', 'firmware', 'topology', 'match', 'capture', 'quirks',
                                  'status'), ('nhlt', 'tested'))
        pid = ident(p['id'], 'profile')
        w = 'profile %s' % pid
        if pid in prof:
            die('%s: id used twice' % w)
        text(p['label'], w + ' label', 48)
        if p['platform'] not in plat:
            die('%s: unknown platform %r' % (w, p['platform']))
        if p['firmware'] not in fw:
            die('%s: firmware %r is not in the catalog' % (w, p['firmware']))
        if p['topology'] not in topo:
            die('%s: topology %r is not in the catalog' % (w, p['topology']))
        pl, f, t = plat[p['platform']], fw[p['firmware']], topo[p['topology']]
        if p['platform'] not in f['platforms']:
            die('%s: firmware %s is not validated for platform %s' % (w, f['id'], p['platform']))
        if t['ipc'] != f['ipc']:
            die('%s: topology %s is %s, firmware %s is %s' % (w, t['id'], t['ipc'], f['id'], f['ipc']))
        if p['status'] not in STATUSES:
            die('%s: status %r (one of %s)' % (w, p['status'], ', '.join(STATUSES)))
        cap = capture(p['capture'], w + ' capture', hv)
        if cap not in pl['capture_modes']:
            die('%s: capture %s is not a mode of platform %s' % (w, fmt_capture(cap), pl['id']))
        for q in lst(p['quirks'], w + ' quirks', True):
            if q not in pl['quirks']:
                die('%s: quirk %r is not allowed on platform %s' % (w, q, pl['id']))
        nhlt = None
        if 'nhlt' in p:
            keys(p['nhlt'], w + ' nhlt', ('normalizer', 'signature'))
            intval(p['nhlt']['normalizer'], w + ' nhlt.normalizer', 1, 1)
            if not isinstance(p['nhlt']['signature'], str) or not re.match(r'^[0-9a-f]{64}$', p['nhlt']['signature']):
                die('%s: nhlt.signature must be a SHA-256 from nhlt_parse.py --signature' % w)
            nhlt = p['nhlt']['signature']
        tested = None
        if 'tested' in p:
            keys(p['tested'], w + ' tested', ('macos',) + TESTED_KEYS)
            text(p['tested']['macos'], w + ' tested.macos', 16)
            for k in TESTED_KEYS:
                if p['tested'][k] not in TESTED_VALUES:
                    die('%s: tested.%s = %r (one of %s)' % (w, k, p['tested'][k], ', '.join(TESTED_VALUES)))
            tested = dict(p['tested'])
        if p['status'] == 'reference-tested' and (not tested or tested['capture'] != 'yes'):
            die('%s: reference-tested needs a "tested" record with capture = yes' % w)
        matches = []
        for i, r in enumerate(lst(p['match'], w + ' match')):
            mw = '%s match[%d]' % (w, i)
            keys(r, mw, ('pci',), ('subsystem', 'revision'))
            dev = pci(r['pci'], mw + ' pci')
            if dev not in pl['pci']:
                die('%s: %s is not a PCI candidate of platform %s' % (mw, r['pci'], pl['id']))
            sub = pci(r['subsystem'], mw + ' subsystem', intel=False) if 'subsystem' in r else None
            rev = intval(r['revision'], mw + ' revision', 0, 255) if 'revision' in r else None
            key = (dev, sub, rev)
            if key in [m for m in matches]:
                die('%s: the same rule twice' % mw)
            matches.append(key)
        func = (p['platform'], p['firmware'], p['topology'], tuple(sorted(cap.items())), tuple(p['quirks']))
        for key in matches:
            if key in rules and rules[key][1] != func:
                die('%s: the rule %s also selects profile %s with other data (ambiguous)'
                    % (w, rule_text(key), rules[key][0]))
            rules.setdefault(key, (pid, func))
        prof[pid] = {'id': pid, 'label': p['label'], 'platform': p['platform'], 'firmware': p['firmware'],
                     'topology': p['topology'], 'match': matches, 'capture': cap, 'status': p['status'],
                     'nhlt': nhlt, 'quirks': list(p['quirks']), 'tested': tested}
    if len(rules) > MAX_MATCHES:
        die('%d match rules, at most %d' % (len(rules), MAX_MATCHES))

    unsup = []
    for i, u in enumerate(lst(c.get('unsupported', []), '"unsupported"', True)):
        w = 'unsupported[%d]' % i
        keys(u, w, ('pci', 'reason'))
        dev = pci(u['pci'], w + ' pci')
        if dev in seen_pci:
            die('%s: %s is a candidate of platform %s' % (w, u['pci'], seen_pci[dev]))
        if any(x[0] == dev for x in unsup):
            die('%s: %s listed twice' % (w, u['pci']))
        unsup.append((dev, text(u['reason'], w + ' reason', 80)))

    used_fw = {p['firmware'] for p in prof.values()}
    used_topo = {p['topology'] for p in prof.values()}
    used_plat = {p['platform'] for p in prof.values()}
    for f in fw:
        if f not in used_fw:
            die('firmware %s is used by no profile (it would be embedded for nothing)' % f)
    for t in topo:
        if t not in used_topo:
            die('topology %s is used by no profile' % t)
    for p in plat:
        if p not in used_plat:
            die('platform %s is used by no profile' % p)
    return {'plat': plat, 'fw': fw, 'topo': topo, 'prof': prof, 'unsupported': unsup,
            'catalog_sha256': hashlib.sha256(raw.encode()).hexdigest()}


def rule_text(key):
    dev, sub, rev = key
    s = '%04x:%04x' % dev
    if sub:
        s += ' subsystem %04x:%04x' % sub
    if rev is not None:
        s += ' rev %02x' % rev
    return s


def select(cat, names):
    """keep only the named profiles and what they use (a smaller kext for one machine)"""
    if names is None:
        return cat
    want = [n for n in names.split(',') if n]
    for n in want:
        if n not in cat['prof']:
            die('--profiles: no profile %r' % n)
    if not want:
        die('--profiles: empty list')
    prof = {k: v for k, v in cat['prof'].items() if k in want}
    return dict(cat, prof=prof,
                fw={k: v for k, v in cat['fw'].items() if k in {p['firmware'] for p in prof.values()}},
                topo={k: v for k, v in cat['topo'].items() if k in {p['topology'] for p in prof.values()}},
                plat={k: v for k, v in cat['plat'].items() if k in {p['platform'] for p in prof.values()}})


def ordered(d):
    return [d[k] for k in sorted(d)]


def fw_symbol(i):
    return 'gSofFw%d' % i


# ---------------------------------------------------------------- generated tables
def generate(cat, dst):
    plats, fws, topos, profs = ordered(cat['plat']), ordered(cat['fw']), ordered(cat['topo']), ordered(cat['prof'])
    pli = {p['id']: i for i, p in enumerate(plats)}
    fwi = {f['id']: i for i, f in enumerate(fws)}
    ti = {t['id']: i for i, t in enumerate(topos)}
    L = ['/* generated by sof/profile_tool.py from sof/profiles.json sha256 %s */' % cat['catalog_sha256'],
         '#include "VoodooHDASof.h"', 'extern "C" {']
    for i in range(len(fws)):
        L.append('extern const unsigned char %s[];' % fw_symbol(i))
        L.append('extern const unsigned int %sSize;' % fw_symbol(i))
    L.append('}')
    for i, p in enumerate(plats):
        L.append('static const SofPlatformDesc kPlat%d = { "%s", "%s" };' % (i, p['id'], p['backend']))
    for i, f in enumerate(fws):
        L.append('static const SofFirmwareDesc kFw%d = { "%s", %s, &%sSize, %dU, 0x%08xU };'
                 % (i, f['id'], fw_symbol(i), fw_symbol(i), f['size'], f['abi']))
    for i, t in enumerate(topos):
        for j, m in enumerate(t['msgs']):
            L.append('static const UInt8 t%dp%d[] = { %s };' % (i, j, ', '.join('0x%02x' % b for b in m['payload']) or '0'))
        L.append('static const SofReplayMsg t%dm[] = {' % i)
        for j, m in enumerate(t['msgs']):
            L.append('\t{ 0x%08xU, %dU, t%dp%d, "%s" },' % (m['cmd'], m['size'], i, j, m['type']))
        L.append('};')
        L.append('static const UInt16 t%dc[] = { %s };' % (i, ', '.join('0x%04xU' % c for c in t['creator'])))
        sp = t['spans']

        def span(op):
            return '{ %dU, %dU }' % (sp[op][0], sp[op][1] - sp[op][0] + 1)
        L.append('static const SofTopologyDesc kTopo%d = { "%s", t%dm, t%dc, %dU, %s, %s, %s, %s, %s, %s, %dU, %dU };'
                 % (i, t['id'], i, i, len(t['msgs']), span('init'), span('pcm_params'), span('trigger_start'),
                    span('trigger_stop'), span('pcm_free'), span('teardown'),
                    t['controls']['switch'], t['controls']['volume']))
    L.append('extern "C" {')
    L.append('extern __attribute__((visibility("hidden"))) const SofProfileDesc gSofProfiles[] = {')
    for p in profs:
        c = p['capture']
        L.append('\t{ "%s", "%s", "%s", &kPlat%d, &kFw%d, &kTopo%d, { %dU, %dU, %dU, %dU, %dU } },'
                 % (p['id'], p['label'], p['status'], pli[p['platform']], fwi[p['firmware']], ti[p['topology']],
                    c['rate_hz'], c['channels'], c['bits'], c['ring_bytes'], c['period_bytes']))
    L.append('};')
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofProfileCount = %d;' % len(profs))
    rows = sorted(((dev, sub, rev, pi) for pi, p in enumerate(profs) for dev, sub, rev in p['match']),
                  key=lambda r: (r[0], r[1] or (0, 0), -1 if r[2] is None else r[2], r[3]))
    L.append('extern __attribute__((visibility("hidden"))) const SofPciMatch gSofPciMatches[] = {')
    for (ven, dev), sub, rev, pi in rows:
        flags = (1 if sub else 0) | (2 if rev is not None else 0)
        sv, sd = sub or (0, 0)
        L.append('\t{ 0x%04xU, 0x%04xU, 0x%04xU, 0x%04xU, %dU, %dU, %dU },' % (ven, dev, sv, sd, rev or 0, flags, pi))
    L.append('};')
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofPciMatchCount = %d;' % len(rows))
    plat_pci = sorted({i for p in plats for i in p['pci']})
    L.append('extern __attribute__((visibility("hidden"))) const SofPciId gSofPlatformPci[] = {')
    L.extend('\t{ 0x%04xU, 0x%04xU },' % i for i in plat_pci)
    L.append('};')
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofPlatformPciCount = %d;' % len(plat_pci))
    L.append('extern __attribute__((visibility("hidden"))) const SofUnsupported gSofUnsupported[] = {')
    L.extend('\t{ 0x%04xU, 0x%04xU, "%s" },' % (d[0], d[1], r) for d, r in sorted(cat['unsupported']))
    if not cat['unsupported']:
        L.append('\t{ 0U, 0U, "" },')
    L.append('};')
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofUnsupportedCount = %d;' % len(cat['unsupported']))
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofCatalogSchema = %d;' % SCHEMA)
    L.append('}')
    with open(dst, 'w') as f:
        f.write('\n'.join(L) + '\n')


# ---------------------------------------------------------------- records
def manifest(cat):
    profs = ordered(cat['prof'])
    return {
        'schema_version': SCHEMA,
        'profile_catalog_hash': cat['catalog_sha256'],
        'selected_platforms': sorted(cat['plat']),
        'selected_profiles': [p['id'] for p in profs],
        'unique_firmware_blobs': [{'id': f['id'], 'sha256': f['sha256'], 'bytes': f['size']} for f in ordered(cat['fw'])],
        'unique_topologies': [{'id': t['id'], 'sha256': t['content'], 'messages': len(t['msgs']),
                               'wire_bytes': len(wire(t['msgs']))} for t in ordered(cat['topo'])],
        'capture_modes': sorted({fmt_capture(p['capture']) for p in profs}),
        'compatibility_status': {p['id']: p['status'] for p in profs},
    }


def inventory(cat):
    m = manifest(cat)
    out = ['catalog:       profiles.json sha256 %s (schema %d)' % (m['profile_catalog_hash'], SCHEMA),
           'platforms:     %s' % ', '.join('%s (%s)' % (p['id'], p['backend']) for p in ordered(cat['plat']))]
    for p in ordered(cat['prof']):
        out.append('profile:       %s (%s) %s, %s, firmware %s, topology %s, match %s'
                   % (p['id'], p['label'], p['status'], p['platform'], p['firmware'], p['topology'],
                      '; '.join(rule_text(k) for k in p['match'])))
    for f in ordered(cat['fw']):
        out.append('firmware:      %s %s sha256 %s (%d bytes, %s, ABI %s)' % (f['id'], f['file'], f['sha256'], f['size'],
                                                                           f['version'], f['abi_text']))
    for t in m['unique_topologies']:
        out.append('topology:      %s sha256 %s (%d messages, %d bytes on the wire)'
                   % (t['id'], t['sha256'], t['messages'], t['wire_bytes']))
    out.append('capture modes: %s' % '; '.join(m['capture_modes']))
    out.append('embedded data: %d firmware blob(s) %d bytes, %d topology(ies) %d bytes'
               % (len(m['unique_firmware_blobs']), sum(f['bytes'] for f in m['unique_firmware_blobs']),
                  len(m['unique_topologies']), sum(t['wire_bytes'] for t in m['unique_topologies'])))
    if cat['unsupported']:
        out.append('unsupported:   %s' % ', '.join('%04x:%04x' % d for d, _ in cat['unsupported']))
    return '\n'.join(out) + '\n'


def golden(cat, pid):
    if pid not in cat['prof']:
        die('no profile %r' % pid)
    p = cat['prof'][pid]
    f, t = cat['fw'][p['firmware']], cat['topo'][p['topology']]
    out = ['profile %s' % pid, 'firmware %s sha256 %s size %d' % (f['id'], f['sha256'], f['size']),
           'topology %s messages %d' % (t['id'], len(t['msgs']))]
    for op in OPS:
        a, b = t['spans'][op]
        out.append('op %-13s #%d-%d %s sha256 %s' % (op, a, b, ','.join(m['type'] for m in t['msgs'][a:b + 1]),
                                                     hashlib.sha256(wire(t['msgs'][a:b + 1])).hexdigest()))
    for c in ('switch', 'volume'):
        i = t['controls'][c]
        out.append('control %-6s #%d %s sha256 %s' % (c, i, t['msgs'][i]['type'],
                                                     hashlib.sha256(t['msgs'][i]['payload']).hexdigest()))
    a, b = t['spans']['teardown']
    out.append('teardown frees what #%s created' % ','.join(str(t['creator'][i]) for i in range(a, b + 1)))
    cap = p['capture']
    out.append('capture %d Hz %d ch %d bit ring %d period %d' % (cap['rate_hz'], cap['channels'], cap['bits'],
                                                                 cap['ring_bytes'], cap['period_bytes']))
    out.append('match %s' % '; '.join(rule_text(k) for k in p['match']))
    return '\n'.join(out) + '\n'


def compare(cat, hv, path, nhlt):
    """a capture from another machine against the catalog (plan 18.1): structural differences only;
    the result is never 'supported' - that needs a test on the machine"""
    msgs = load_messages(path, hv, 'candidate')
    out = ['candidate: %s (%d messages, sha256 %s)' % (os.path.basename(path), len(msgs),
                                                        hashlib.sha256(wire(msgs)).hexdigest())]
    same = [t for t in ordered(cat['topo']) if wire(t['msgs']) == wire(msgs)]
    if same:
        out.append('topology: identical to %s' % same[0]['id'])
    for t in ordered(cat['topo']):
        if t in same:
            continue
        ta, tb = [m['type'] for m in t['msgs']], [m['type'] for m in msgs]
        if ta != tb:
            out.append('topology %s: message types differ (%d vs %d messages)' % (t['id'], len(ta), len(tb)))
            continue
        diffs = ['#%d %s' % (i, a['type']) for i, (a, b) in enumerate(zip(t['msgs'], msgs)) if a['size'] != b['size']
                 or a['payload'] != b['payload']]
        out.append('topology %s: same shape, %d message(s) differ: %s' % (t['id'], len(diffs), ', '.join(diffs)))
        out.append('  (same shape: a new topology entry with these messages and the same ops would do)')
    if nhlt:
        hits = [p['id'] for p in ordered(cat['prof']) if p['nhlt'] == nhlt]
        out.append('nhlt: %s' % ('same DMIC signature as ' + ', '.join(hits) if hits else 'DMIC signature matches no profile'))
    out.append('result: %s, CANDIDATE_NOT_VALIDATED' % ('MATCHES_TOPOLOGY ' + same[0]['id'] if same else 'NEW_TOPOLOGY_NEEDED'))
    return '\n'.join(out) + '\n'


def matrix(cat):
    hdr = ('Device', 'PCI / subsystem', 'Status', 'Firmware (ABI)', 'macOS') + tuple(k.replace('_', ' ') for k in TESTED_KEYS)
    out = ['| ' + ' | '.join(hdr) + ' |', '|' + '---|' * len(hdr)]
    for p in ordered(cat['prof']):
        f = cat['fw'][p['firmware']]
        t = p['tested'] or {}
        out.append('| ' + ' | '.join([p['label'], '<br>'.join(rule_text(k) for k in p['match']), p['status'],
                                      '%s (%s)' % (f['version'], f['abi_text']), t.get('macos', '-')]
                                     + [t.get(k, '-') for k in TESTED_KEYS]) + ' |')
    for d, r in cat['unsupported']:
        out.append('| ' + ' | '.join(['-', '%04x:%04x' % d, 'unsupported', '-', '-'] + ['-'] * len(TESTED_KEYS)) + ' |')
    return '\n'.join(out) + '\n'


def main(argv):
    args, opts = [], {}
    i = 1
    while i < len(argv):
        if argv[i] in ('--profiles', '--nhlt-signature'):
            if i + 1 >= len(argv):
                die('%s needs a value' % argv[i])
            opts[argv[i]] = argv[i + 1]
            i += 2
        else:
            args.append(argv[i])
            i += 1
    if len(args) < 3:
        sys.stderr.write(__doc__)
        sys.exit(2)
    cmd, catalog, header = args[0], args[1], args[2]
    one = {'check': 3, 'firmware': 3, 'generate': 4, 'inventory': 3, 'manifest': 3, 'golden': 4, 'compare': 4, 'matrix': 3}
    if one.get(cmd) != len(args):
        sys.stderr.write(__doc__)
        sys.exit(2)
    cat = load(catalog, header)
    sel = select(cat, opts.get('--profiles'))
    if cmd == 'check':
        print('profiles OK: %d profile(s), %d platform(s), %d firmware blob(s), %d topology(ies), %d unsupported id(s)'
              % (len(cat['prof']), len(cat['plat']), len(cat['fw']), len(cat['topo']), len(cat['unsupported'])))
    elif cmd == 'firmware':
        for n, f in enumerate(ordered(sel['fw'])):
            print('%s %s %s' % (fw_symbol(n), f['file'], f['sha256']))
    elif cmd == 'generate':
        generate(sel, args[3])
    elif cmd == 'inventory':
        sys.stdout.write(inventory(sel))
    elif cmd == 'manifest':
        print(json.dumps(manifest(sel), sort_keys=True))
    elif cmd == 'golden':
        sys.stdout.write(golden(cat, args[3]))
    elif cmd == 'compare':
        nh = opts.get('--nhlt-signature')
        if nh is not None and not re.match(r'^[0-9a-f]{64}$', nh):
            die('--nhlt-signature must be a SHA-256')
        sys.stdout.write(compare(cat, header_values(header), args[3], nh))
    elif cmd == 'matrix':
        sys.stdout.write(matrix(cat))


if __name__ == '__main__':
    main(sys.argv)
