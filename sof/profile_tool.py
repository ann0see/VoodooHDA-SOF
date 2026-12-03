#!/usr/bin/env python3
"""The SOF profile catalog (sof/profiles.json): check it, and generate the driver's tables.

  python3 -I sof/profile_tool.py check     sof/profiles.json tranc/VoodooHDASof.h
  python3 -I sof/profile_tool.py firmware  sof/profiles.json tranc/VoodooHDASof.h   # "<symbol> <file>" per blob
  python3 -I sof/profile_tool.py generate  sof/profiles.json tranc/VoodooHDASof.h OUT.cpp
  python3 -I sof/profile_tool.py inventory sof/profiles.json tranc/VoodooHDASof.h   # for build-info
  python3 -I sof/profile_tool.py golden    sof/profiles.json tranc/VoodooHDASof.h PROFILE_ID

The catalog separates what used to be one hard-wired device:
  firmware   one entry per signed blob (embedded once, however many profiles use it)
  topologies one IPC3 message list per pipeline, cut into named operations (init, pcm_params,
             trigger_start, trigger_stop, pcm_free, teardown) and controls (switch, volume)
  profiles   a validated device: PCI match + platform + firmware + topology + capture format

Everything is checked here, in user space, before anything reaches the kernel: unknown keys,
references, IPC3 command words and sizes, the order an operation needs, that teardown frees what
init creates, duplicate content, ambiguous PCI matches, SHA-256 against sof/SHA256SUMS. The kernel
only gets small read-only tables. Exit 1 with a message on the first problem.
"""
import hashlib
import json
import os
import re
import sys

SCHEMA = 1
# what the driver implements; anything else is refused, never guessed
PLATFORMS = {'cavs-adl-ipc3': 'IPC3'}
CAPTURE_FORMATS = [{'rate_hz': 48000, 'channels': 2, 'bits': 16}]
STATUSES = ('reference-tested', 'candidate')
OPS = ('init', 'pcm_params', 'trigger_start', 'trigger_stop', 'pcm_free', 'teardown')
MAX_MESSAGES = 256

# IPC3 global|command words (sound/soc/sof/ipc3.c, include/sound/sof/header.h)
CMDS = {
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
ID_RE = re.compile(r'^[a-z0-9][a-z0-9.-]{0,47}$')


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


def intval(v, where):
    if not isinstance(v, int) or isinstance(v, bool):
        die('%s is not an integer' % where)
    return v


def text(v, where, maxlen=96):
    if not isinstance(v, str) or not v or len(v) > maxlen or any(c in v for c in '"\\\n\r\t') or not v.isprintable():
        die('%s: %r is not a short plain string' % (where, v))
    return v


def relpath(base, v, where):
    """a file inside the catalog's directory: relative, no '..', no links, exists"""
    if not isinstance(v, str) or not re.match(r'^[A-Za-z0-9._/-]{1,128}$', v) or v.startswith('/') \
            or any(p in ('', '.', '..') for p in v.split('/')):
        die('%s: path %r must be relative and stay inside %s' % (where, v, base))
    full = os.path.join(base, v)
    cur = base
    for p in v.split('/'):
        cur = os.path.join(cur, p)
        if os.path.islink(cur):
            die('%s: %s is a symbolic link' % (where, v))
    if not os.path.isfile(full):
        die('%s: %s not found' % (where, v))
    return full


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
        'rate': num('SOF_DMIC_RATE'), 'channels': num('SOF_DMIC_CHANNELS'), 'bits': num('SOF_DMIC_BITS'),
    }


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
    return spans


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
    keys(c, 'catalog', ('schema_version', 'firmware', 'topologies', 'profiles'))
    if c['schema_version'] != SCHEMA:
        die('schema_version %r, this tool reads %d' % (c['schema_version'], SCHEMA))
    for k in ('firmware', 'topologies', 'profiles'):
        if not isinstance(c[k], list) or not c[k]:
            die('"%s" must be a non-empty list' % k)

    fw, fw_by_hash = {}, {}
    for f in c['firmware']:
        keys(f, 'firmware entry', ('id', 'file', 'ipc', 'platforms'), ('source', 'licence'))
        fid = ident(f['id'], 'firmware')
        w = 'firmware %s' % fid
        if fid in fw:
            die('%s: id used twice' % w)
        if f['ipc'] not in ('IPC3',):
            die('%s: ipc %r is not supported (IPC3 only; IPC4/ACE needs its own backend)' % (w, f['ipc']))
        if not isinstance(f['platforms'], list) or not f['platforms']:
            die('%s: platforms must be a non-empty list' % w)
        for p in f['platforms']:
            if p not in PLATFORMS:
                die('%s: unknown platform %r' % (w, p))
            if PLATFORMS[p] != f['ipc']:
                die('%s: platform %s speaks %s, the firmware %s' % (w, p, PLATFORMS[p], f['ipc']))
        for k in ('source',):
            if k in f:
                text(f[k], '%s %s' % (w, k))
        if 'licence' in f:
            relpath(base, f['licence'], w + ' licence')
        full, h = hashed(base, f['file'], table, w)
        if h in fw_by_hash:
            die('%s: same content as firmware %s (one blob, one entry)' % (w, fw_by_hash[h]))
        with open(full, 'rb') as fh:
            head = fh.read(12)
        if len(head) < 12 or int.from_bytes(head[0:4], 'little') != hv['xman']:
            die('%s: %s has no SOF extended manifest ("XMan")' % (w, f['file']))
        fw_by_hash[h] = fid
        fw[fid] = {'id': fid, 'file': f['file'], 'sha256': h, 'size': os.path.getsize(full),
                   'ipc': f['ipc'], 'platforms': list(f['platforms'])}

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
        spans = check_topology(t, msgs, hv)
        content = hashlib.sha256(b''.join(m['cmd'].to_bytes(4, 'little') + m['size'].to_bytes(4, 'little')
                                          + m['payload'] for m in msgs)).hexdigest()
        if content in topo_by_hash:
            die('%s: same messages as topology %s (share it instead)' % (w, topo_by_hash[content]))
        topo_by_hash[content] = tid
        topo[tid] = {'id': tid, 'replay': t['replay'], 'sha256': h, 'ipc': t['ipc'], 'msgs': msgs,
                     'spans': spans, 'controls': dict(t['controls'])}

    prof, pci_seen = {}, {}
    for p in c['profiles']:
        keys(p, 'profile entry', ('id', 'label', 'platform', 'firmware', 'topology', 'match', 'capture', 'status'))
        pid = ident(p['id'], 'profile')
        w = 'profile %s' % pid
        if pid in prof:
            die('%s: id used twice' % w)
        text(p['label'], w + ' label', 48)
        if p['platform'] not in PLATFORMS:
            die('%s: unknown platform %r' % (w, p['platform']))
        if p['firmware'] not in fw:
            die('%s: firmware %r is not in the catalog' % (w, p['firmware']))
        if p['topology'] not in topo:
            die('%s: topology %r is not in the catalog' % (w, p['topology']))
        f, t = fw[p['firmware']], topo[p['topology']]
        if p['platform'] not in f['platforms']:
            die('%s: firmware %s is not validated for platform %s' % (w, f['id'], p['platform']))
        if t['ipc'] != f['ipc']:
            die('%s: topology %s is %s, firmware %s is %s' % (w, t['id'], t['ipc'], f['id'], f['ipc']))
        if p['status'] not in STATUSES:
            die('%s: status %r (one of %s)' % (w, p['status'], ', '.join(STATUSES)))
        keys(p['capture'], w + ' capture', ('rate_hz', 'channels', 'bits'))
        cap = {k: intval(p['capture'][k], '%s capture.%s' % (w, k)) for k in ('rate_hz', 'channels', 'bits')}
        if cap not in CAPTURE_FORMATS:
            die('%s: capture %d Hz / %d ch / %d bit is not supported (only %s)' % (
                w, cap['rate_hz'], cap['channels'], cap['bits'],
                ', '.join('%d Hz/%d ch/%d bit' % (x['rate_hz'], x['channels'], x['bits']) for x in CAPTURE_FORMATS)))
        if (cap['rate_hz'], cap['channels'], cap['bits']) != (hv['rate'], hv['channels'], hv['bits']):
            die('%s: capture format differs from the driver (SOF_DMIC_*)' % w)
        keys(p['match'], w + ' match', ('pci',))
        if not isinstance(p['match']['pci'], list) or not p['match']['pci']:
            die('%s: match.pci must be a non-empty list' % w)
        pcis = []
        for s in p['match']['pci']:
            if not isinstance(s, str) or not re.match(r'^8086:[0-9a-f]{4}$', s):
                die('%s: match.pci %r (lowercase "8086:xxxx"; Intel only)' % (w, s))
            if s in pcis:
                die('%s: %s listed twice' % (w, s))
            pcis.append(s)
            key = (p['firmware'], p['topology'], p['platform'])
            if s in pci_seen and pci_seen[s][1] != key:
                die('%s: %s also matches profile %s with other firmware/topology/platform (ambiguous)'
                    % (w, s, pci_seen[s][0]))
            pci_seen.setdefault(s, (pid, key))
        prof[pid] = {'id': pid, 'label': p['label'], 'platform': p['platform'], 'firmware': p['firmware'],
                     'topology': p['topology'], 'pci': pcis, 'capture': cap, 'status': p['status']}
    used_fw = {p['firmware'] for p in prof.values()}
    used_topo = {p['topology'] for p in prof.values()}
    for f in fw:
        if f not in used_fw:
            die('firmware %s is used by no profile (it would be embedded for nothing)' % f)
    for t in topo:
        if t not in used_topo:
            die('topology %s is used by no profile' % t)
    return {'fw': fw, 'topo': topo, 'prof': prof, 'catalog_sha256': hashlib.sha256(raw.encode()).hexdigest()}


def fw_symbol(i):
    return 'gSofFw%d' % i


def ordered(d):
    return [d[k] for k in sorted(d)]


def generate(cat, dst):
    fws, topos, profs = ordered(cat['fw']), ordered(cat['topo']), ordered(cat['prof'])
    fwi = {f['id']: i for i, f in enumerate(fws)}
    ti = {t['id']: i for i, t in enumerate(topos)}
    L = ['/* generated by sof/profile_tool.py from sof/profiles.json sha256 %s */' % cat['catalog_sha256'],
         '#include "VoodooHDASof.h"', 'extern "C" {']
    for i, f in enumerate(fws):
        L.append('extern const unsigned char %s[];' % fw_symbol(i))
        L.append('extern const unsigned int %sSize;' % fw_symbol(i))
    L.append('}')
    for i, f in enumerate(fws):
        L.append('static const SofFirmwareDesc kFw%d = { "%s", %s, &%sSize, %dU };'
                 % (i, f['id'], fw_symbol(i), fw_symbol(i), f['size']))
    for i, t in enumerate(topos):
        for j, m in enumerate(t['msgs']):
            L.append('static const UInt8 t%dp%d[] = { %s };' % (i, j, ', '.join('0x%02x' % b for b in m['payload']) or '0'))
        L.append('static const SofReplayMsg t%dm[] = {' % i)
        for j, m in enumerate(t['msgs']):
            L.append('\t{ 0x%08xU, %dU, t%dp%d, "%s" },' % (m['cmd'], m['size'], i, j, m['type']))
        L.append('};')
        sp = t['spans']
        span = lambda op: '{ %dU, %dU }' % (sp[op][0], sp[op][1] - sp[op][0] + 1)
        L.append('static const SofTopologyDesc kTopo%d = { "%s", t%dm, %dU, %s, %s, %s, %s, %s, %s, %dU, %dU };'
                 % (i, t['id'], i, len(t['msgs']), span('init'), span('pcm_params'), span('trigger_start'),
                    span('trigger_stop'), span('pcm_free'), span('teardown'),
                    t['controls']['switch'], t['controls']['volume']))
    L.append('extern "C" {')
    L.append('extern __attribute__((visibility("hidden"))) const SofProfileDesc gSofProfiles[] = {')
    for p in profs:
        c = p['capture']
        L.append('\t{ "%s", "%s", "%s", "%s", &kFw%d, &kTopo%d, { %dU, %dU, %dU } },'
                 % (p['id'], p['label'], p['platform'], p['status'], fwi[p['firmware']], ti[p['topology']],
                    c['rate_hz'], c['channels'], c['bits']))
    L.append('};')
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofProfileCount = %d;' % len(profs))
    matches = sorted((int(s[5:], 16), pi) for pi, p in enumerate(profs) for s in p['pci'])
    L.append('extern __attribute__((visibility("hidden"))) const SofPciMatch gSofPciMatches[] = {')
    for dev, pi in matches:
        L.append('\t{ 0x8086U, 0x%04xU, %dU },' % (dev, pi))
    L.append('};')
    L.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofPciMatchCount = %d;' % len(matches))
    L.append('}')
    with open(dst, 'w') as f:
        f.write('\n'.join(L) + '\n')


def golden(cat, pid):
    if pid not in cat['prof']:
        die('no profile %r' % pid)
    p = cat['prof'][pid]
    f, t = cat['fw'][p['firmware']], cat['topo'][p['topology']]
    out = ['profile %s' % pid, 'firmware %s sha256 %s size %d' % (f['id'], f['sha256'], f['size']),
           'topology %s messages %d' % (t['id'], len(t['msgs']))]
    for op in OPS:
        a, b = t['spans'][op]
        blob = b''.join(m['cmd'].to_bytes(4, 'little') + m['size'].to_bytes(4, 'little') + m['payload']
                        for m in t['msgs'][a:b + 1])
        out.append('op %-13s #%d-%d %s sha256 %s' % (op, a, b, ','.join(m['type'] for m in t['msgs'][a:b + 1]),
                                                     hashlib.sha256(blob).hexdigest()))
    for c in ('switch', 'volume'):
        i = t['controls'][c]
        out.append('control %-6s #%d %s sha256 %s' % (c, i, t['msgs'][i]['type'],
                                                     hashlib.sha256(t['msgs'][i]['payload']).hexdigest()))
    cap = p['capture']
    out.append('capture %d Hz %d ch %d bit' % (cap['rate_hz'], cap['channels'], cap['bits']))
    out.append('match %s' % ' '.join(p['pci']))
    return '\n'.join(out) + '\n'


def main(argv):
    if len(argv) < 4:
        sys.stderr.write(__doc__)
        sys.exit(2)
    cmd, catalog, header = argv[1], argv[2], argv[3]
    if cmd == 'check' and len(argv) == 4:
        cat = load(catalog, header)
        print('profiles OK: %d profile(s), %d firmware blob(s), %d topology(ies)'
              % (len(cat['prof']), len(cat['fw']), len(cat['topo'])))
    elif cmd == 'firmware' and len(argv) == 4:
        cat = load(catalog, header)
        for i, f in enumerate(ordered(cat['fw'])):
            print('%s %s %s' % (fw_symbol(i), f['file'], f['sha256']))
    elif cmd == 'generate' and len(argv) == 5:
        generate(load(catalog, header), argv[4])
    elif cmd == 'inventory' and len(argv) == 4:
        cat = load(catalog, header)
        print('catalog:       profiles.json sha256 %s (schema %d)' % (cat['catalog_sha256'], SCHEMA))
        for p in ordered(cat['prof']):
            print('profile:       %s (%s) %s, %s, firmware %s, topology %s, pci %s'
                  % (p['id'], p['label'], p['status'], p['platform'], p['firmware'], p['topology'], ' '.join(p['pci'])))
        for f in ordered(cat['fw']):
            print('firmware:      %s %s sha256 %s (%d bytes)' % (f['id'], f['file'], f['sha256'], f['size']))
        for t in ordered(cat['topo']):
            print('topology:      %s %s sha256 %s (%d messages)' % (t['id'], t['replay'], t['sha256'], len(t['msgs'])))
    elif cmd == 'golden' and len(argv) == 5:
        sys.stdout.write(golden(load(catalog, header), argv[4]))
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)


if __name__ == '__main__':
    main(sys.argv)
