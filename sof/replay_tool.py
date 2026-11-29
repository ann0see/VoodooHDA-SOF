#!/usr/bin/env python3
"""Check sof/ipc-replay.json against what the driver expects, and generate the C++ table.

  python3 -I sof/replay_tool.py check    ipc-replay.json VoodooHDASof.h
  python3 -I sof/replay_tool.py generate ipc-replay.json VoodooHDASof.h out.cpp

The driver (tranc/VoodooHDASof.cpp) uses fixed replay indices: #0-19 topology, #20 PCM_PARAMS
(patched at SOF_PCMP_* offsets), #21/22 trigger, #23 PCM_FREE, #24-31 teardown, #9/#10 the
switch/volume SET_VALUE (patched at SOF_CTRL_CHAN_VALUE). This is that contract, written down
once: the exact message types per index, the IPC3 command word of every type, and the payload
sizes the patched fields need. Offsets and limits are read from VoodooHDASof.h, so the header
stays the single source. Exit 1 with a message on the first problem.
"""
import json
import re
import sys

PROFILE = 'sof-hda-generic-2ch / IPC3 / 32 messages'
# index -> type: the order the driver relies on
TYPES = (['CTX_RESTORE', 'PIPE_NEW', 'COMP_NEW', 'CONFIG', 'BUFFER_NEW', 'COMP_NEW', 'SET_DATA',
          'BUFFER_NEW', 'COMP_NEW', 'SET_VALUE', 'SET_VALUE', 'BUFFER_NEW', 'COMP_NEW']
         + ['COMP_CONNECT'] * 6
         + ['PIPE_COMPLETE', 'PCM_PARAMS', 'TRIG_START', 'TRIG_STOP', 'PCM_FREE']
         + ['COMP_FREE', 'BUFFER_FREE'] * 3 + ['COMP_FREE', 'PIPE_FREE'])
# type -> IPC3 global|command word (sound/soc/sof/ipc3.c, include/sound/sof/header.h)
CMDS = {
    'CTX_RESTORE': 0x40020000, 'PIPE_NEW': 0x30100000, 'PIPE_FREE': 0x30110000,
    'PIPE_COMPLETE': 0x30130000, 'COMP_NEW': 0x30010000, 'COMP_FREE': 0x30020000,
    'COMP_CONNECT': 0x30030000, 'BUFFER_NEW': 0x30200000, 'BUFFER_FREE': 0x30210000,
    'CONFIG': 0x80010000, 'SET_VALUE': 0x50010000, 'SET_DATA': 0x50030000,
    'PCM_PARAMS': 0x60010000, 'PCM_FREE': 0x60030000, 'TRIG_START': 0x60040000,
    'TRIG_STOP': 0x60050000,
}


def die(msg):
    sys.stderr.write('error: ipc-replay.json: %s\n' % msg)
    sys.exit(1)


def header_values(path):
    with open(path) as f:
        h = f.read()

    def num(name):
        m = re.search(r'^#define\s+%s\s+(\d+)\b' % name, h, re.M)
        if not m:
            die('%s not found in %s' % (name, path))
        return int(m.group(1))
    m = re.search(r'^#define\s+SOF_CTRL_CHAN_VALUE\(ch\)\s+\((\d+)\s*\+\s*(\d+)\s*\*\s*\(ch\)\)', h, re.M)
    if not m:
        die('SOF_CTRL_CHAN_VALUE(ch) not found in %s' % path)
    chan1 = int(m.group(1)) + int(m.group(2))		# chanv[1].value offset
    return {
        'max': num('SOF_IPC_MSG_MAX_SIZE'),
        'switch': num('SOF_REPLAY_SWITCH'),
        'volume': num('SOF_REPLAY_VOLUME'),
        'set_value_min': chan1 + 4,
        'pcm_params_min': max(num('SOF_PCMP_PHY_ADDR') + 4, num('SOF_PCMP_PAGES') + 4,
                              num('SOF_PCMP_SIZE') + 4, num('SOF_PCMP_STREAM_TAG') + 2),
    }


def load_and_check(json_path, header_path):
    hv = header_values(header_path)
    if (hv['switch'], hv['volume']) != (9, 10):
        die('SOF_REPLAY_SWITCH/VOLUME are %d/%d in the header, this profile has 9/10' % (hv['switch'], hv['volume']))
    try:
        with open(json_path) as f:
            msgs = json.load(f)
    except (OSError, ValueError) as e:
        die('cannot read (%s)' % e)
    if not isinstance(msgs, list):
        die('the top level must be a list')
    if len(msgs) != len(TYPES):
        die('%d messages, the driver expects %d (%s)' % (len(msgs), len(TYPES), PROFILE))
    out = []
    for i, m in enumerate(msgs):
        if not isinstance(m, dict):
            die('message %d is not an object' % i)
        for k in ('seq', 'cmd', 'size', 'type', 'payload'):
            if k not in m:
                die('message %d has no "%s"' % (i, k))
        if not isinstance(m['seq'], int) or isinstance(m['seq'], bool) or m['seq'] != i:
            die('message %d: seq is %r' % (i, m['seq']))
        if not isinstance(m['type'], str) or m['type'] != TYPES[i]:
            die('message %d is %r, the driver expects %s there' % (i, m['type'], TYPES[i]))
        if not isinstance(m['cmd'], str) or not re.match(r'^0x[0-9a-fA-F]{1,8}$', m['cmd']):
            die('message %d: cmd %r is not a 32-bit hex number' % (i, m['cmd']))
        cmd = int(m['cmd'], 16)
        if cmd != CMDS[m['type']]:
            die('message %d (%s): cmd 0x%08x, expected 0x%08x' % (i, m['type'], cmd, CMDS[m['type']]))
        if not isinstance(m['size'], int) or isinstance(m['size'], bool) or not 8 <= m['size'] <= hv['max']:
            die('message %d: size %r outside 8..%d' % (i, m['size'], hv['max']))
        if not isinstance(m['payload'], str) or not re.match(r'^([0-9a-fA-F]{2})*$', m['payload']):
            die('message %d: payload is not hex' % i)
        p = bytes.fromhex(m['payload'])
        if len(p) != m['size'] - 8:
            die('message %d: payload %d bytes, size says %d' % (i, len(p), m['size'] - 8))
        if i in (hv['switch'], hv['volume']) and len(p) < hv['set_value_min']:
            die('message %d: SET_VALUE payload %d bytes, the driver patches up to byte %d' % (i, len(p), hv['set_value_min']))
        if m['type'] == 'PCM_PARAMS' and len(p) < hv['pcm_params_min']:
            die('message %d: PCM_PARAMS payload %d bytes, the driver patches up to byte %d' % (i, len(p), hv['pcm_params_min']))
        out.append((cmd, m['size'], p, m['type']))
    return out


def generate(msgs, dst):
    lines = ['/* generated from sof/ipc-replay.json (%s) */' % PROFILE, '#include "VoodooHDASof.h"']
    for i, (_, _, p, _) in enumerate(msgs):
        lines.append('static const UInt8 p%d[] = { %s };' % (i, ', '.join('0x%02x' % b for b in p)))
    lines.append('extern "C" {')
    lines.append('extern __attribute__((visibility("hidden"))) const SofReplayMsg gSofReplay[] = {')
    for i, (cmd, size, _, typ) in enumerate(msgs):
        lines.append('\t{ 0x%08xU, %dU, p%d, "%s" },' % (cmd, size, i, typ))
    lines.append('};')
    lines.append('extern __attribute__((visibility("hidden"))) const unsigned int gSofReplayCount = %d;' % len(msgs))
    lines.append('}')
    with open(dst, 'w') as f:
        f.write('\n'.join(lines) + '\n')


def main(argv):
    if len(argv) == 4 and argv[1] == 'check':
        load_and_check(argv[2], argv[3])
        print('ipc-replay.json OK (%s)' % PROFILE)
    elif len(argv) == 5 and argv[1] == 'generate':
        generate(load_and_check(argv[2], argv[3]), argv[4])
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)


if __name__ == '__main__':
    main(sys.argv)
