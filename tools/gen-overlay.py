import difflib
import hashlib
import json
import pathlib
import subprocess
import sys

REPO = pathlib.Path(__file__).resolve().parent.parent
OUT_DIR = REPO / 'overlay' / 'windows-arm64'
OUT_DIR.mkdir(parents=True, exist_ok=True)

PATCHED = [
    'ext/soxr/cmake/Modules/FindSIMD32.cmake',
    'ext/soxr/cmake/Modules/SetSystemProcessor.cmake',
    'ext/soxr/src/pffft.c',
    'ext/soxr/src/dev32s.h',
    'ext/soxr/src/cr-core.c',
    'ext/zita-resampler/resampler.cc',
    'ext/zita-resampler/resampler-table.cc',
    'ext/backward-cpp/backward.hpp',
    'ext/weakjack/weak_libjack.c',
]
ADDED = ['ext/zita-resampler/vec4alloc.h']

META = {
 'ext/soxr/cmake/Modules/FindSIMD32.cmake':
  "Probe AArch64 for single-precision SIMD. Upstream only matches '^arm' (32-bit) and otherwise "
  "compiles an <xmmintrin.h> test, which fails on MSVC/ARM64, so WITH_CR32S turns off and soxr "
  "silently loses its entire HQ SIMD resampling engine.",
 'ext/soxr/cmake/Modules/SetSystemProcessor.cmake':
  'Recognise AArch64 when cross-compiling so the probe above is selected.',
 'ext/soxr/src/pffft.c':
  'Enable the upstream NEON vector layer on AArch64 (gated on __arm__ only), keep it off for the '
  'double-precision build (NEON holds 2 doubles, this code hardcodes 4-wide), and stop truncating '
  '64-bit pointers through long.',
 'ext/soxr/src/dev32s.h':
  'Same __arm__-only gate: expose float32x4_t as v4_t on AArch64 so the poly-phase FIR is vectorised.',
 'ext/soxr/src/cr-core.c':
  'DEFINED_ARM must also hold on AArch64, otherwise SIMD_NEON stays 0 in poly-fir.h/poly-fir0.h.',
 'ext/zita-resampler/resampler.cc':
  "Route the aligned scratch buffer through the overlay allocator shim: the kernels pair "
  "posix_memalign() with free(), which the MSVC CRT does not provide, so the existing upstream "
  "ENABLE_NEON sinc kernel could not be switched on.",
 'ext/zita-resampler/resampler-table.cc':
  'Same allocator pairing for the coefficient table.',
 'ext/backward-cpp/backward.hpp':
  'AArch64 CONTEXT member names (Pc/Sp/Fp) and IMAGE_FILE_MACHINE_ARM64 - without this every '
  'translation unit including the header fails with C2039 on Eip, a hard build break. Also primes '
  'the DbgHelp module list, without which an ARM64 StackWalk64 yields a single frame.',
 'ext/weakjack/weak_libjack.c':
  'libjack64.dll is the name on 64-bit Windows whatever the instruction set; MSVC for ARM64 defines '
  'none of the x86 macros, so weakjack picked the 32-bit name and JACK became silently unavailable.',
}


def git_show(path):
    return subprocess.run(['git', 'show', f'HEAD:{path}'], cwd=REPO, capture_output=True).stdout


def replacements(orig_bytes, new_bytes):
    orig = orig_bytes.decode('utf-8').splitlines(keepends=True)
    new = new_bytes.decode('utf-8').splitlines(keepends=True)
    otext = ''.join(orig)
    sm = difflib.SequenceMatcher(None, orig, new, autojunk=False)
    out = []
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == 'equal':
            continue
        lead = 1 if i1 == i2 else 0
        tail = 1 if i1 == i2 else 0
        while True:
            lo, hi = max(0, i1 - lead), min(len(orig), i2 + tail)
            old = ''.join(orig[lo:hi])
            a, b = max(0, j1 - lead), min(len(new), j2 + tail)
            repl = ''.join(new[a:b])
            if old and otext.count(old) == 1 and orig[lo:hi] != new[a:b]:
                break
            lead += 1
            tail += 1
            if lead > 60:
                raise SystemExit(f'cannot build a unique anchor near line {i1}')
        out.append({'old': old, 'new': repl})
    return out


def main():
    manifest = {
        'name': 'windows-arm64',
        'description':
            'Windows-on-ARM (native ARM64) build overlay: NEON enablement, MSVC-specific '
            'corrections and the ASIO SDK adaptation, applied to third-party trees at configure.',
        'engine': 'tools/apply-overlay.py',
        'targets': [], 'added_files': [],
    }

    for rel in PATCHED:
        orig = git_show(rel)
        cur = (REPO / rel).read_bytes()
        manifest['targets'].append({
            'file': rel,
            'reason': META.get(rel, ''),
            'pristine_sha256': hashlib.sha256(orig).hexdigest(),
            'expected_sha256': hashlib.sha256(cur).hexdigest(),
            'rules': replacements(orig, cur),
        })
        print(f'  {rel}: {len(manifest["targets"][-1]["rules"])} rule(s)')

    for rel in ADDED:
        data = (REPO / rel).read_bytes()
        manifest['added_files'].append({
            'file': rel,
            'reason': 'Aligned allocation shim shared by the zita-resampler vector kernels.',
            'sha256': hashlib.sha256(data).hexdigest(),
        })
        dst = OUT_DIR / 'files' / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(data)

    out = OUT_DIR / 'overlay.json'
    out.write_text(json.dumps(manifest, indent=2, ensure_ascii=False), encoding='utf-8', newline='\n')
    print(f'\nwrote {out} ({out.stat().st_size} bytes)')


if __name__ == '__main__':
    sys.exit(main())
