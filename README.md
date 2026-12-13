<h3 align="center">WoA Overlay for Zrythm</h3>
<p align="center">Build <a href="https://github.com/zrythm/zrythm">Zrythm</a> natively for Windows on ARM, with a plug-in bridge for the x64 modules an ARM64 image cannot load.</p>

<p align="center">
  <a href="#what-this-repo-is">What it is</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#requirements">Requirements</a> ·
  <a href="#what-the-build-produces">Output</a> ·
  <a href="#measured-on-this-machine">Measured</a> ·
  <a href="#status-and-limits">Status</a> ·
  <a href="#docs">Docs</a> ·
  <a href="#license-and-trademarks">License</a>
</p>

<p align="center"><sub><b>English</b> · <a href="README.zh-CN.md">简体中文</a></sub></p>

---

This repository does **not** contain a copy of the Zrythm source tree. It contains two
things that sit alongside it:

1. **`overlay/`** — the changes a Windows-on-ARM build needs, pinned to one upstream commit
   (`9997895e4d5`, tag `v2.0.0-alpha.10`). A patch against the application source, a
   hash-checked rule set for the vendored third-party trees, and the Conan profiles that
   describe both a portable and a machine-tuned ARM64 build.
2. **`tools/build.ps1`** — one script that checks the machine, fetches the pinned source,
   applies the overlay, resolves dependencies, probes the CPU for its real instruction-set
   baseline, compiles with full link-time optimisation, packages an installer, verifies every
   binary in it, and then removes everything it created except the installer.

Upstream stays upstream: nothing here is a fork, and the build never depends on a checkout
of this repository being present inside the source tree.

## What this repo is

| Part | Where | What it does |
| --- | --- | --- |
| The source overlay | `overlay/windows-arm64/source.patch` | 36 files against the pinned commit: an out-of-process plug-in bridge (client in `src/plugins/`, host in `tools/plugin-bridge/`), ARM64/MSVC corrections, the ASIO and dependency-source wiring a clean checkout needs, and the unit tests for them |
| The third-party overlay | `overlay/windows-arm64/overlay.json` | ordered, hash-checked text rules for `ext/soxr`, `ext/zita-resampler`, `ext/backward-cpp` and `ext/weakjack`, so NEON is actually enabled and the MSVC-specific breakages are fixed |
| Conan profiles | `overlay/windows-arm64/files/conan/profiles/` | portable ARM64, ARM64EC, and a machine-tuned native profile whose `/arch` value is replaced with the measured one at build time |
| The build driver | `tools/build.ps1` | the eleven-step pipeline described below, with a state journal so an interrupted run resumes instead of restarting |
| Small tools | `tools/` | `probe-isa.c` (feature evidence for `/arch`), `probe-cpu.cpp` (core topology and per-CPU speed, which is what the scheduler-relief numbers were measured with), `verify-pe-arch.py` (checks every PE image in the package), `apply-overlay.py`, `patch-asio-sdk.py`, `build-bridge.ps1`, `check-encoding.py` |
| The scheduler relief | `tools/eco-launch/eco_launch.c` | starts each compiler process outside Windows' background execution-speed policy, which on a heterogeneous ARM64 part costs roughly two thirds of throughput. **Opt-in (`-Eco`)**: on this machine it broke CMake's compiler check (`D8050` on `c1.dll`) while the same configure without it succeeded, so the plain toolchain is the default |
| Docs | `docs/` | building, the overlay's contents and rationale, the measured support matrix, and the trademark position |

## Quick start

```powershell
# report what this machine can do, change nothing
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Check

# full native run: fetch, overlay, dependencies, build, package, verify, clean up
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1

# a portable build instead of one tuned to this machine
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Target portable

# resume one stage after fixing its cause
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Only build,package

# and install it where the official installer puts it, then check that it really landed
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Install
```

The installer lands in `dist\`, together with `build-report.json` (path, size, SHA-256, pin, ISA level,
ASIO SDK used). The run then deletes **what it created, and all of it**: inside the work root only the
entries this pipeline makes (anything else it finds there is left and named), plus the dependency
caches — the cache root and the short-path package-storage directory this project's Conan configuration
places on the system drive. `-KeepCache` preserves the caches when an incremental rebuild is planned;
`-KeepWork` leaves the whole tree alone. Every deletion is verified rather than trusted, because Windows
reports success for a directory still sitting in delete-pending, and the stage then checks whether
anything it created survives and fails the run if so. A real run here released 42.8 GB of packages and
1.1 GB of cache root and left nothing else from the build.

That completeness was the missing half. An earlier version treated the caches as untouchable by default
and could not even see the storage directory, so 42.8 GB stayed on a drive the cleanup stage had
reported clean; the disk pressure that followed caused a manual deletion that broke a configured build
tree. The storage directory's name is now derived from the Conan home — the same hash the upstream
config computes — so it can be attributed even with no record of the run.

The working tree does **not** default to `.work` inside this repository. CMake 4.x cannot configure
this project under a path containing a space (a `cmake_dependent_option` in `ext/soxr` is evaluated
after the source directory is substituted into it, so the space splits the condition), so the script
picks the first short, space-free location it can write — `<drive>\woa-work` on this machine — and
prints which one it chose. `-WorkRoot` overrides it. `-Install` runs the installer without `/DIR` so
it uses its own default, `C:\Program Files\Zrythm 2.0\`, verified against what the official ARM64
package registers on this machine; it needs one elevation prompt.

Every stage is idempotent and every stage names its log file when it fails. Nothing is
deleted after a failure.

## Requirements

| Requirement | Why | Notes |
| --- | --- | --- |
| Windows on ARM | the build is native ARM64 | the script stops on an x64 host rather than producing a package whose tuning claims cannot be checked on that machine |
| Visual Studio 2022+ with the ARM64 C++ toolset | native `cl`/`link` | located through `vswhere`; `Enter-VsDevShell` is avoided because it throws on case-duplicated environment variables |
| Python 3 | to create the Conan environment | the script looks for `conan` on `PATH` or in a virtualenv first; if absent it creates one and installs **only the pinned Conan version** from the source tree's `requirements.txt`. It does not install that file wholesale: several of its packages need a Rust toolchain and the build never imports them |
| CMake 4.3 or newer | the toolchain this tree declares | resolved by version, not `PATH` order. An older CMake found first configures and generates, then fails in ninja over a Qt file it never wrote |
| Network access to GitHub and conancenter | sources and recipes | the build needs both: Qt and friends come from this project's own recipe fork, tarballs from GitHub releases, which intermittently stall; stalled fetches are retried |
| Inno Setup 6.7 or newer | CPack's `INNOSETUP` generator | older versions do not understand ARM64 targets |
| ~40 GB free | Release tree plus link-time-optimisation intermediates | running out mid-link fails as a corrupt-debug-info error on later targets, not as a space error. The dependency cache alone reached 119 GB on this machine |
| The ASIO SDK | full ASIO support in the audio backend | optional; see [docs/BUILDING.md](docs/BUILDING.md). It is downloaded only with `-AcceptAsioLicense`, because accepting a licence is not this script's decision to make |

## What the build produces

For `-Target native`:

| Aspect | Value |
| --- | --- |
| Architecture | native ARM64 throughout |
| ISA baseline | measured by `tools/probe-isa.c`, then substituted into the profile; the portable default is the ARM64 baseline with LSE |
| Optimisation | `/O2 /Ob3 /GL` with `/LTCG /OPT:REF /OPT:ICF` at link |
| Verification | the script reads `build.ninja` and **fails the build** if `/GL` is absent, if any rule carries `/Od`, or if `/arch` was not applied |
| x64 plug-ins | supported through the out-of-process bridge host, the one x64 binary in the package |
| ARM64EC | none; the shipped images are pure ARM64 |

The ISA level is deliberately not taken from a table of CPUs. The probe reports which
`IsProcessorFeaturePresent` queries the OS answers positively, and the baseline is the
highest level whose gating features are all present. On the machine this was developed on that
comes out as `/arch:armv8.6` (BF16 present; EBF16 reported absent and treated as advisory).

Two things are excluded on purpose, and both are recorded rather than left to chance:
**SVE/SVE2**, because the MSVC ARM64 backend does not auto-vectorise to them, so raising the
baseline for them would buy nothing; and **SME**, because the OS has been observed to report
SME as available while every feature it mandates reports absent, and code compiled for SME
then faults at runtime.

## Measured on this machine

One laptop, one measurement window: Snapdragon X2 Elite Extreme (18 logical CPUs), Windows 11
ARM64, Visual Studio 2022 (MSVC 14.51), Conan 2.34, Inno Setup 6.7. Treat these as that
machine's numbers, not as a specification.

| Check | Result |
| --- | --- |
| Installer | 47.0 MB, 96 PE images: **95 ARM64 native**, 1 x64 (the bridge host), 0 ARM64EC |
| `zrythm.exe --verify-installation` | passes |
| Install, run on this machine | installer exit 0; 1,573 files, 0.17 GB; registry `[Zrythm] 2.0.0-alpha.10` at `InstallLocation = C:\Program Files\Zrythm 2.0\` — the same default the official alpha.10 ARM64 package writes here, established by installing it and reading it back. The installed copy passes `--verify-installation` |
| ASIO in the installed binary | `ZRYTHM_WITH_ASIO=ON`, `ZRYTHM_ASIO_USE_EXTERNAL_SDK=ON` against SDK 2.3.5, and the shipped image really carries the backend: `ASIO Multimedia Driver`, `ASIO DirectX Full Duplex`, `juce::ASIOAudioIODevice(Type)` |
| Unit tests, Release with full LTO | **395/395**, none skipped or disabled |
| VST3 plug-ins (arm64 fixtures) | 9 modules, 9 instantiated, 8 parameters, 6 with audio, 0 crashes |
| CLAP plug-ins | 10 modules, 10 instantiated, 5 parameters, 6 with audio, 0 crashes |
| LV2 plug-ins | 11 modules, 11 instantiated, 9 parameters, 5 with audio, 0 crashes |
| x64 fixtures through the bridge | VST3 4/4, CLAP 10/10, LV2 9/10 — with no architecture override in force |
| A bridged instrument played through the graph | note on the MIDI input port produces 0.25 x (101/127) = 0.198817, against 0.0 for the same block with no note |

The plug-in numbers are from this repository's own test fixtures, which exercise loading,
parameters, state, audio and MIDI — not from a catalogue of commercial plug-ins.

## Status and limits

Stated plainly, because a support list that omits its gaps is not a support list:

* **One `state-files.lv2` bundle is the reason LV2 measured 9/10 through the x64 bridge** in
  earlier runs; with the `state:makePath`/`state:freePath` work it instantiates and
  round-trips, and the arm64 matrix now reads 11/11. The bridge path is exercised by
  `bridge_verify.cpp`, and the fixture set is small.
* **A plug-in that declares no audio outputs is refused**, but nothing in the test set
  exercises that refusal with a real bundle: no fixture declares zero outputs. The branch is
  untested rather than broken.
* **VST3 port geometry at scan time is a placeholder.** A VST3's bus layout needs an instance,
  and creating arbitrary components during a directory scan can take the whole scan down, so
  the authoritative count is read after instantiation instead. A plug-in shown in the browser
  before it is loaded may display a guessed width.
* **CLAP classes that publish no `CLAP_EXT_AUDIO_PORTS`** keep an assumed stereo geometry at
  scan time. This is an assumption, and it is labelled as one in the code.
* **The machine-tuned build is not a distribution target.** `/arch:armv8.6` requires the
  features the probe found *here*; another ARM64 PC may lack them and then the binary faults.
  Ship `-Target portable` to anyone else.
* **No performance benchmarking was done**, and no claim is made about throughput relative to
  an x64 build or to the upstream ARM64EC profile.

## Docs

| Document | Contents |
| --- | --- |
| [docs/BUILDING.md](docs/BUILDING.md) | the pipeline step by step, every flag, what each failure means and how to resume |
| [docs/OVERLAY.md](docs/OVERLAY.md) | what each patch and rule changes, and the reason it exists |
| [docs/SUPPORT.md](docs/SUPPORT.md) | the measured plug-in matrix, what each column counts, and the known gaps |
| [docs/TRADEMARKS.md](docs/TRADEMARKS.md) | how this repository treats the upstream trademarks, and where it does not |

## Gates

```powershell
python tools\check-encoding.py    # UTF-8 only, no BOM, no mojibake, no unresolved placeholders
python tools\apply-overlay.py --root <clone> --overlay overlay\windows-arm64\overlay.json --mode check
```

`check-encoding.py` exists because a build log redirected with PowerShell's `>` becomes UTF-16,
and a table copied from a console becomes mojibake on the next machine. The first version of it
flagged its own pattern list, which is the point: a gate that cannot be run on the repository
that contains it is not a gate.

## License and trademarks

Source is **AGPL-3.0-or-later**, the same licence the upstream program uses; files intended to
be submitted upstream additionally carry that project's Section 7 additional terms. See
[NOTICE.md](NOTICE.md), [LICENSE](LICENSE) and [LICENSES/](LICENSES/).

This repository is **not affiliated with or endorsed by** Alexandros Theodotou or the Zrythm
project. "Zrythm" is a registered trademark of Alexandros Theodotou in the United Kingdom. It
is used here only to identify the upstream program this overlay targets, and its own
[trademark policy](https://github.com/zrythm/zrythm/blob/master/TRADEMARKS.md) is followed:
no logo, no suggestion of endorsement, and no claim of permission. Where the policy limits what
may be *distributed* under the mark — a modified build may not be released as "Zrythm" without
prior written consent — the consequence is stated in [docs/TRADEMARKS.md](docs/TRADEMARKS.md),
along with the one thing this repository cannot fix from inside it, namely its own GitHub
repository name.

Original source: <https://www.zrythm.org/>, repository <https://github.com/zrythm/zrythm>.
