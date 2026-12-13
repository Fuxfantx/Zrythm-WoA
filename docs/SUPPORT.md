# Support matrix

Every number here was measured on one machine with the repository's own test fixtures. The
fixtures are small and were written to exercise the bridge, so they say what the bridge does with
a plug-in that behaves, not what it does with every plug-in that exists.

## Machine and versions

Snapdragon X2 Elite Extreme (X2E94100, 18 logical CPUs), Windows 11 ARM64 (build 28000), Visual
Studio 2022 with MSVC 14.51, Conan 2.34, Inno Setup 6.7. Release configuration with
`/O2 /Ob3 /GL` and `/LTCG`.

## Plug-ins, by architecture of the module

Two different pairings are measured, and separating them is the point: a native ARM64 host loading
ARM64 modules proves nothing about the bridge, and a host loading modules it cannot map proves
nothing either.

**ARM64 host with ARM64 modules** — the direct path, no bridge involved:

| Format | Modules | Instantiated | Parameters | Audio | Crashes |
| --- | --- | --- | --- | --- | --- |
| VST3 | 9 | 9/9 | 8 | 6 | 0 |
| CLAP | 10 | 10/10 | 5 | 6 | 0 |
| LV2 | 11 | 11/11 | 9 | 5 | 0 |

**x64 host with genuine x64 modules** — the production bridged pairing, with no architecture
override in force:

| Format | Modules | Instantiated | Parameters | Audio | Crashes |
| --- | --- | --- | --- | --- | --- |
| VST3 | 4 | 4/4 | 3 | 3 | 0 |
| CLAP | 10 | 10/10 | 5 | 6 | 0 |
| LV2 | 10 | 9/10 | 8 | 5 | 0 |

The x64 VST3 count is 4 because that is how many x64 fixtures exist, not because four is a limit.

Negative controls were run alongside these: an x64 host against ARM64 bundles loads nothing, and
an ARM64 host against x64 bundles loads nothing. Without those, a positive result would be
consistent with the harness not filtering at all.

What each column counts:

- **Instantiated** — the plug-in was created and its extensions queried successfully.
- **Parameters** — the plug-in published a parameter that could be read *and written*, with the
  written value observed back.
- **Audio** — a block was processed and the output was non-silent. For instruments this required
  a note, because a synth that receives nothing correctly produces nothing.
- **Crashes** — host processes that died. Zero in every row above.

## Features exercised, not just loaded

| Capability | How it was checked |
| --- | --- |
| Parameter automation | a 6.02 dB gain write produced 0.5 from a 0.25 input, matching the plug-in's own dB law rather than merely changing |
| State save and restore | across destroy and re-instantiate: a CLAP blob grew 4 to 262 bytes and was preserved, a VST3 value returned 0.1055 = 0.25 x 0.4219, and an LV2 bundle round-tripped through `state:makePath` writing two files to disk |
| Note input through the bridge | a CLAP synth produced 0.2000, matching its documented amplitude for a velocity of 0.8 |
| Note input through the graph | a bridged instrument with a MIDI input port produced 0.198817 from a note at velocity 101, against 0.0 for the same block with no note |
| Reported events back to the graph | the plug-in's output list reached the client and was cleared per block, so events cannot replay into a later block |
| Latency reporting | `Test Latency` reported 256 frames through the bridge rather than the default zero |
| Oversized block handling | 10 CLAP, 4 VST3 and 11 LV2 modules were each sent a request four times the arena size; all 25 were refused with a status and none killed the host |

## Known gaps

Listed because a matrix without them invites the wrong conclusion.

* **No plug-in declares zero audio outputs** in the fixture set, so the refusal path for that case
  has never been executed by a real bundle. It is untested, not verified.
* **VST3 port geometry at scan time is a placeholder.** The authoritative counts are read after
  instantiation, because a VST3's bus layout cannot be obtained without creating the component and
  creating arbitrary components during a directory scan can take the whole scan down. Anything
  shown in a browser before the plug-in is loaded may therefore display an assumed width.
* **CLAP classes that publish no `CLAP_EXT_AUDIO_PORTS`** keep an assumed stereo geometry at scan
  time. Of the ten CLAP fixtures, one is in this situation, and it is a class that requires audio
  buffers while publishing no port extension — so the assumption happens to hold for it. That is a
  coincidence, not a guarantee.
* **`test_bad_ports` is refused** in the LV2 x64 row for the reason it exists: it declares ports
  that cannot be bound. This is correct behaviour and is counted as a non-instantiation rather
  than a failure.
* **No commercial plug-in was tested.** Everything above uses the fixtures in this repository.
* **No performance figure exists.** Nothing was benchmarked against an x64 build, against the
  upstream ARM64EC profile, or against a native build on the same machine.

## Reproducing the numbers

The harness ships inside `source.patch`, under `tools/plugin-bridge/test/`: `bridge_verify.cpp`
drives a host directly, and `bridge_parity.py` runs it across a directory and prints the table
above. Both are built against the tree after the overlay has been applied, and both take the host
executable and the plug-in directory as arguments rather than assuming a location.

```powershell
# after a build, from the overlaid checkout
python tools\plugin-bridge\test\bridge_parity.py <bridge-host.exe> <lv2 dir> <clap dir> <vst3 dir>
```

The ARM64 fixtures are built by the upstream project's own test targets, so they appear in a
normal build tree. **The x64 fixtures are not reproducible from this repository alone**: the
script that produced them was written against one machine's Conan cache and is not shipped here.
They were compiled with the x64 MSVC toolchain from the same test-plug-in sources in the pinned
upstream tree (`tests/test_plugins/`), using the VST3 SDK and CLAP headers that tree fetches, so
anyone can rebuild equivalents — but until that is scripted here, the x64 rows above should be
read as measurements from this machine rather than as something a reader can re-run verbatim.

The overlay rule state can be checked without building anything:

```powershell
python tools\apply-overlay.py --root <clone> --overlay overlay\windows-arm64\overlay.json --mode check
```
