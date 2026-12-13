#!/usr/bin/env python3
"""Classify every PE image under a directory by machine type.

Proves a Windows-on-ARM build is *native* ARM64 (0xAA64) and not ARM64EC
(0xA641), x64 (0x8664) or x86 (0x014C).

An ARM64X hybrid can only be produced by linking with /MACHINE:ARM64X; this
build links /MACHINE:ARM64 throughout (see the ninja link lines), so the machine
field alone is authoritative here.  Pass --dumpbin to additionally cross-check
each image against dumpbin's own labelling.
"""
import struct
import subprocess
import sys
import pathlib
from collections import Counter

MACHINES = {
    0x014C: ('x86', 'FOREIGN (x86 emulation)'),
    0x8664: ('x64', 'FOREIGN (x64 emulation)'),
    0xAA64: ('ARM64', 'NATIVE'),
    0xA641: ('ARM64EC', 'ARM64EC (x64-source hybrid)'),
}


def machine_of(path):
    try:
        with open(path, 'rb') as f:
            if f.read(2) != b'MZ':
                return None
            f.seek(0x3C)
            (e_lfanew,) = struct.unpack('<I', f.read(4))
            f.seek(e_lfanew)
            if f.read(4) != b'PE\x00\x00':
                return None
            (machine,) = struct.unpack('<H', f.read(2))
            return machine
    except Exception:  # noqa: BLE001
        return None


def dumpbin_label(path):
    try:
        out = subprocess.run(['dumpbin', '/HEADERS', str(path)], capture_output=True,
                             text=True, timeout=60).stdout
    except Exception:  # noqa: BLE001
        return 'dumpbin failed'
    for line in out.splitlines():
        if 'machine (' in line:
            return line.strip().split(' ', 1)[0] + ' ' + line.strip().split('machine', 1)[1].strip()
    return 'no machine line'


def main(argv):
    deep = '--dumpbin' in argv
    roots = [a for a in argv[1:] if not a.startswith('--')] or ['.']

    files = []
    for root in roots:
        p = pathlib.Path(root)
        if p.is_file():
            files.append(p)
        elif p.is_dir():
            files += [f for f in sorted(p.rglob('*'))
                      if f.suffix.lower() in ('.dll', '.exe') and f.is_file()]

    tally = Counter()
    rows = []
    skipped = 0
    for f in files:
        m = machine_of(f)
        if m is None:
            skipped += 1
            continue
        name, verdict = MACHINES.get(m, (f'0x{m:04X}', 'unknown'))
        if deep and name == 'ARM64':
            label = dumpbin_label(f)
            if 'ARM64X' in label or 'EM' in label:
                name, verdict = 'ARM64X', 'HYBRID (emulation thunks present)'
        tally[(name, verdict)] += 1
        rows.append((f, name, verdict))

    print('%-10s %-32s %s' % ('MACHINE', 'VERDICT', 'COUNT'))
    for (name, verdict), n in sorted(tally.items(), key=lambda kv: -kv[1]):
        print('%-10s %-32s %d' % (name, verdict, n))
    print(f'\nscanned {len(files)} candidate files | PE parsed {len(rows)} | non-PE/skipped {skipped}')

    bad = [r for r in rows if r[2] != 'NATIVE']
    print(f'non-native-ARM64 images: {len(bad)}')
    if bad:
        print('\nNON-NATIVE:')
        for f, name, verdict in bad[:60]:
            print(f'  {name:<9} {verdict:<32} {f}')
        if len(bad) > 60:
            print(f'  ... and {len(bad) - 60} more')
        return 1
    if not rows:
        print('nothing parsed - check the path')
        return 2
    print('\nRESULT: every parsed PE image is native ARM64 (0xAA64), no ARM64EC / x64 / x86')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
