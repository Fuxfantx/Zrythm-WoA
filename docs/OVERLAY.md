# The overlay

Two mechanisms, because the two kinds of change have different lifetimes.

`source.patch` changes **the program**: it is a diff against one pinned commit, applied with
`git apply`, and it moves whenever the pin moves. `overlay.json` changes **vendored third-party
trees**: it is a list of exact text replacements, each anchored on a string and each carrying the
SHA-256 of the file before and after, so a drifted upstream file is reported as a conflict instead
of being half-patched.

## What `source.patch` contains

36 files, against `9997895e4d5` (`v2.0.0-alpha.10`).

| Area | Files | Purpose |
| --- | --- | --- |
| Plug-in bridge, client side | `src/plugins/bridge/{bridge_protocol.h,bridge_client.h,bridge_client.cpp}` | the wire format, the named-pipe and shared-memory transport, the request/reply API the rest of the program uses |
| Plug-in bridge, app integration | `src/plugins/bridged_plugin{,_format}.{h,cpp}` | presents a remote plug-in as an ordinary processor: ports, buses, parameters, state, MIDI in and out |
| Routing and discovery | `src/plugins/plugin_factory.h`, `plugin_scan_format.cpp`, `plugin_library.{h,cpp}`, `plugin_all.h` | route by PE machine before protocol, register the bridged formats, and expose the image architecture to the scanner |
| LV2 metadata | `src/plugins/lv2_discovery.{h,cpp}` | port kinds, names, ranges and directions read from the bundle's ttl, which is where those facts actually live |
| Build system | `CMakeLists.txt`, `src/plugins/CMakeLists.txt`, `tests/unit/plugins/CMakeLists.txt`, `ext/CMakeLists.txt`, `package-lock.cmake` | the native ARM64 profile, the bridge host target, the `/arch` and LTO flags, the overlay hook, the tests; the ASIO external-SDK wiring, and a maintained mirror for `pffft` whose original home is gone |
| Bridge host | `tools/plugin-bridge/bridge_host.cpp` | the x64 side: loads the foreign module, instantiates, calls into its vtable, reports back |
| Bridge tooling | `tools/plugin-bridge/test/*`, `tools/plugin-bridge/README.md` | the parity harness, transport and fixture tests, and the development record of every defect found |
| Conan settings | `conan/settings_user.yml` | declares the `NEON` value for `compiler.march`, without which the native profile is rejected |
| Helper scripts | `scripts/{apply_build_overlay.py,gen_overlay_from_tree.py,probe_arm64_isa.cpp,verify_pe_arch.py,patch_juce_asio_sdk.py}` | the overlay engine, its generator, the CPU probe, the PE census, the ASIO width patch |

`ext/CMakeLists.txt` and `package-lock.cmake` are in the patch rather than in `overlay.json`
because they are this project's own build wiring, not vendored dependency code, even though one of
them sits under `ext/`.

The `pffft` entry matters more than it looks: the original home at
`bitbucket.org/jpommier/pffft` returns HTTP 410, so a fresh checkout used to stop inside CPM with a
git credentials prompt and no explanation. Without that entry this repository does not build from a
clean machine, which is the whole claim it makes.

Deliberately **not** in the patch: `README.md` and `scripts/create_github_release.py`. The first
would replace upstream's own project description with this overlay's notes, and the second adds an
S3 prefix that belongs to upstream's release infrastructure. Both were part of the development
branch and neither is needed to build.

The bridge exists for one reason: a native ARM64 image cannot map an x64 module, so
`LoadLibraryW` fails with `ERROR_BAD_EXE_FORMAT`. The host process therefore does only what
requires the foreign architecture — load, enumerate, instantiate, call, and copy back — while the
graph, mixing, automation, transport, state and UI all stay in the native process. Adding a
bridged plug-in does not move any other part of a session onto emulated code.

## What `overlay.json` contains

Ten targets and two added files. Every rule is a single exact replacement; the engine refuses to
guess when an anchor matches zero or more than one place.

`cmake/BuildOverlay.cmake` is one of the added files, and it is not optional decoration:
`CMakeLists.txt` grows an `include (BuildOverlay)` from this overlay's own patch, so a checkout that
has the patch but not the file fails at configure with `include could not be found`. That failure
lands at the `include`, before any option is read, so it cannot be disabled — an earlier revision of
this repository shipped the patch without the file and therefore could not configure at all from a
clean clone.

The hook re-runs the same engine at configure time, against paths supplied by the build driver as
`ZRYTHM_BUILD_OVERLAY_MANIFEST` and `ZRYTHM_BUILD_OVERLAY_ENGINE`, falling back to the in-tree
locations when they are absent. It is deliberately redundant with the driver's own overlay step:
configuring by hand, or re-syncing `ext/` in a configured build directory, otherwise produces a
build that compiles, passes its tests, and silently lacks the SIMD and stack-walking changes the
port exists to add. It skips cleanly when the target is not ARM64 or the option is off, and fails
loudly when it is on and the manifest cannot be found.

| File | Reason |
| --- | --- |
| `ext/soxr/cmake/Modules/FindSIMD32.cmake` | upstream matches only `^arm` (32-bit) and otherwise compiles an `<xmmintrin.h>` test that cannot work on MSVC ARM64, so `WITH_CR32S` turned off and soxr silently lost its entire single-precision SIMD engine |
| `ext/soxr/cmake/Modules/SetSystemProcessor.cmake` | recognise AArch64 so the probe above is selected at all |
| `ext/soxr/src/pffft.c` | enable the NEON vector layer on AArch64, keep it off for the double-precision build (the layout is hardcoded 4-wide, and a NEON vector holds two doubles), and stop truncating 64-bit pointers through `long` |
| `ext/soxr/src/dev32s.h` | the same `__arm__`-only gate hid `float32x4_t` from the poly-phase FIR |
| `ext/soxr/src/cr-core.c` | `DEFINED_ARM` has to hold on AArch64, otherwise `SIMD_NEON` stays 0 in the poly-fir headers |
| `ext/zita-resampler/resampler.cc` | route the aligned scratch buffer through a shim: the kernels pair `posix_memalign()` with `free()`, which the MSVC CRT does not provide, so the existing NEON sinc kernel could not be enabled |
| `ext/zita-resampler/resampler-table.cc` | the same allocator pairing for the coefficient table |
| `ext/backward-cpp/backward.hpp` | AArch64 names its context registers `Pc`/`Sp`/`Fp` and needs `IMAGE_FILE_MACHINE_ARM64`; without this every translation unit that includes the header fails with C2039, and with it a stack walk still returns one frame until the DbgHelp module list is primed |
| `ext/weakjack/weak_libjack.c` | `libjack64.dll` is the name on 64-bit Windows whichever instruction set it is; MSVC for ARM64 defines none of the x86 macros, so weakjack selected the 32-bit name and JACK became silently unavailable |
| `ext/zita-resampler/vec4alloc.h` (added) | the aligned-allocation shim the two resampler files above share |
| `ext/zita-resampler/CMakeLists.txt` | define `ENABLE_NEON` on AArch64. The allocator rules above only make the vector code compilable; the kernels themselves sit behind this macro, so without the rule the patched files still build the scalar path and the zita half of the overlay does nothing |
| `cmake/BuildOverlay.cmake` (added) | the configure-time hook; `CMakeLists.txt` includes it unconditionally, so this file is required for the tree to configure at all |
| `scripts/build_plugin_bridge.ps1` (added) | builds the two bridge hosts; the patched `CMakeLists.txt` invokes it by exactly this path as a custom target. It was untracked in the development checkout, which means it never entered the generated patch, and the omission surfaced as a ninja failure about a `-File` argument that does not exist — long after configure had succeeded |

A pattern worth naming: most of these are not build failures but **silent capability loss** — a
resampler that compiles and runs while quietly dropping its vectorised path, a macro that leaves
hand-written kernels out of the object file, or a JACK backend that reports no devices. Only
`backward.hpp` breaks the build outright. A build that succeeds is no evidence that it enabled
anything, which is why every rule carries the hash of the file it is meant to produce rather than a
count of edits.

Two mechanisms exist because that pattern showed up in the overlay machinery itself, not only in the
C code:

- The build driver's fingerprint for this stage now covers the **whole staged tree**, not just
  `source.patch` and `overlay.json`. Editing an added file used to leave the stage looking current, so
  the clone kept the previous copy and the change appeared to have no effect.
- After staging, the driver asserts that the files the build needs are actually present in the clone
  (`cmake/BuildOverlay.cmake`, `ext/zita-resampler/vec4alloc.h`,
  `scripts/build_plugin_bridge.ps1`). The staging engine reports a missing payload file as a *warning*
  and still exits 0, so a silently absent file used to reach configure and fail there, attributed to
  whatever the configure step happened to be doing.

## Profiles

| Profile | Purpose |
| --- | --- |
| `msvc_arm64_build` | the build-context profile used by both targets |
| `msvc_arm64_debug`, `msvc_arm64_release` | ordinary native ARM64 builds |
| `msvc_arm64_native` | the machine-tuned template: `/O2 /GL /arch:armv8.x` with `/LTCG /OPT:REF /OPT:ICF` at link |
| `_msvc_arm64` | the common include the above pull in |

The native template's `/arch` value is replaced at build time with what `tools/probe-isa.c`
measured, and the result is written into the clone as `msvc_arm64_woa`. The template keeps its
measured justification as a comment so the reasoning survives being copied.

`compiler.march=NEON` in those profiles requires the `NEON` value to be declared in
`conan/settings_user.yml`; that one-line addition is part of the source overlay, and omitting it
makes Conan reject the profile outright.

Dependencies are **not** rebuilt by the native profile. `/arch` changes only the code generated
from these sources, and Conan's package identifiers do not encode it, so the existing ARM64
packages are reused. That is intentional: the baseline that matters for a prebuilt Qt or codec is
the atomics extension, which those packages already carry.

## Regenerating the overlay

The patch is generated from a development checkout that sits on top of the pin:

```powershell
cmd /c "git diff --no-textconv --no-color <pin> HEAD -- . > overlay\windows-arm64\source.patch"
```

The `cmd` form matters. PowerShell 5.1's `>` redirection writes UTF-16LE, and `git apply` then
reports `No valid patches in input` — a message that describes the encoding, not the patch. The
third-party rules have a generator (`tools/gen-overlay.py`) that records the hashes from the
working tree.
