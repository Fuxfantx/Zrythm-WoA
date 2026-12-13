# Building

`tools\build.ps1` drives the whole flow. This page is the reference for what each stage does,
what each flag means, and what a failure usually indicates.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Check
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1
```

`-File` is not optional: dot-sourcing or piping the script into a shell changes how its
parameters are parsed, and `-Only clone,overlay` in particular arrives as a single string when
the file form is not used. The script splits those arguments itself, but only for the form it
documents.

## Flags

| Flag | Effect |
| --- | --- |
| `-Target native\|portable` | `native` substitutes the measured ISA level into the profile; `portable` keeps the armv8.0 baseline and is the only one suitable for handing to another machine |
| `-Only a,b` | run just those stages |
| `-Skip a` | omit a stage |
| `-List` | print the stage names and stop |
| `-Check` | preflight only, plus an overlay report if a clone already exists; writes nothing |
| `-DryRun` | print what each stage would run; no network, no writes |
| `-Fresh` | ignore the state journal and redo every selected stage |
| `-Yes` | accept confirmations. It never stands in for licence consent |
| `-AcceptAsioLicense` | the only thing that allows the ASIO SDK to be fetched |
| `-AsioSdk <path\|zip>` | use an SDK you already have |
| `-Jobs N` | override the compile parallelism (default: all logical CPUs) |
| `-Pin <sha>` | override the pinned upstream commit |
| `-WorkRoot`, `-OutDir` | relocate the working tree and the delivery directory |
| `-KeepWork` | deliver but do not delete the working tree |
| `-KeepCache` | leave the dependency caches in place: the cache root and the short-path package storage directory. They are downloads this run made, so cleanup removes them by default |
| `-Purge` | accepted for compatibility and now a no-op: cache removal is the default |
| `-Install` | after `deliver`, run the installer silently into its default location and assert the result. Needs one UAC approval |
| `-FreshInstall` | with `-Install`: uninstall whatever is registered first. Costs a second elevation prompt, so it is not the default |
| `-Eco` | route `cl`/`link` through the core-affinity shim. **Off by default** — the `build` stage explains what it broke here |

## Stages

### 1. `preflight`

Confirms this is a Windows-on-ARM machine. On x64 it stops with exit code 3 rather than
producing a package whose ISA tuning cannot be checked locally — a cross-compiled ARM64 build
would still say `/arch:armv8.6` in its flags while nothing on the machine could run it.

Then locates the toolchain and reports what is missing: Visual Studio through `vswhere`
(importing `vcvarsarm64.bat` by capturing `set`, because `Enter-VsDevShell` throws when the
environment already holds case-differing duplicates such as `NO_PROXY` and `no_proxy`), `git`,
`curl`, `tar`, Python, Conan, CMake, Ninja, Inno Setup 6.7+, and free disk space. Missing tools
exit with code 4 and the command that fixes them. It never installs anything.

CMake is resolved by version rather than by `PATH` order. The tree requires `cmake/[>=4.3]`, and an
older bundled CMake found first will configure, generate build files, and then fail in ninja over a
Qt file that was never written. `Get-CMakeExe` prefers `WOA_CMAKE`, then the CMake shipped with the
selected Visual Studio, then `PATH`, and prints the version it chose.

The work root is chosen to be short and **free of spaces** (first qualifying candidate:
`<drive>\woa-work`, then `%LOCALAPPDATA%\woa-work`, then the repository's own `.work`). That is not
tidiness. `ext/soxr/CMakeLists.txt` builds a `cmake_dependent_option` condition by substituting its
source directory into a string, and CMake evaluates the result *after* substitution, so a space in
the path splits the condition and configure dies with `if given arguments: "EXISTS" "C:/.../A-Works"
"DSH Works/..."`. Measured here: the same tree configures fine under a space-free root. Preflight
refuses a spaced work root with exit code 5 rather than letting it surface as an unrelated error
from a subproject.

Environment details that are set here and matter later:

- The MSVC `bin` directory is placed **first** on `PATH`. Git for Windows ships its own
  `link.exe`, and if that resolves first the link fails with options MSVC never sees.
- Proxies are cleared and `NO_PROXY` set to `*`.
- `VSLANG=1033` so diagnostics arrive in English and stay parseable.
- `CL=/MP` is deliberately **not** set: Ninja already runs one compiler per job, so `/MP`
  multiplies runnable threads and pushes work onto the efficiency cores.

### 2. `clone`

Fetches the pinned object and checks out a detached HEAD at it, then verifies `git rev-parse HEAD`
equals the pin and aborts if it does not. A shallow single-object fetch is tried first because it
is much smaller, and a branchless fetch follows when the server refuses it. Submodules are updated
because `ext/conan-center-index` is part of the pinned state rather than an extra.

### 3. `overlay`

Two different mechanisms, and the difference matters:

- **`source.patch`** is applied with `git apply`. Before applying, `git apply --check` runs; if
  that fails, `git apply --reverse --check` runs, and a clean reverse means the tree already
  carries the overlay. Without the reverse check, losing the marker file turned an intact tree
  into an error, because git reports `already exists in working directory` for every file the
  patch adds.
- **`overlay.json`** is staged into the clone at `build-overlays/windows-arm64/` so the patched
  build system applies it at configure time. The same rules are also checked here in `check`
  mode, which turns a mismatch into a message that arrives in seconds instead of after an hour of
  dependency building. A conflict is a warning at this point, not a failure, because the vendored
  trees may legitimately be absent until dependencies are fetched.

  The engine's added files include `cmake/BuildOverlay.cmake`, the configure-time hook that the
  source patch makes `CMakeLists.txt` include. Staging happens here rather than through the patch
  because the hook is a rule payload, not a source change; the consequence is that a clone which
  has the patch but never ran this step cannot configure at all, so the step is not optional.

  `build` then passes `-DZRYTHM_BUILD_OVERLAY_MANIFEST` and `-DZRYTHM_BUILD_OVERLAY_ENGINE`
  pointing at this repository's own copies, so the configure-time check reads the same manifest
  the driver staged rather than relying on the mirrored path being current. Both values contain
  spaces when the checkout sits under a path like `A-Works\DSH Works`, and the command runner
  quotes any argument containing whitespace; that tokenization was verified rather than assumed,
  because a split path reads to CMake as a missing file and the hook aborts configure.

The Conan profiles are copied into `conan/profiles/` here, so the tree is complete after this
stage even if the run stops.

### 4. `asio`

Search order: `-AsioSdk`, then `ASIO_SDK_DIR`, then `C:\ASIOSDK\2.3.5`, then a Downloads
location, then the working tree. A candidate counts as an SDK only when it contains
`common\asiosys.h`.

If nothing is found and `-AcceptAsioLicense` was not given, the stage **does not fail**: it
reports that no external SDK is in use and continues, and the configure step is told to use
JUCE's bundled headers instead. The consequence is narrower ASIO device support, which is
printed as a note rather than hidden. Downloading is attempted only with explicit consent, and
if the vendor's URLs have moved the stage says so and points at the page to download from.

The JUCE audio device source is then patched for the ASIO SDK 2.3.5 integer widths. That patch
requires exactly one occurrence of each anchor and fails otherwise, because a partially adapted
file compiles and then passes a different type width to the driver.

### 5. `deps`

```
conan install . -pr:h <profile> -pr:b msvc_arm64_build --build=missing --lockfile=conan.lock
```

The profile for a native build is **generated**, not used as shipped: `probe-isa` runs first and
the measured level replaces the template's `/arch` value in a profile written into the clone. The
template stays as reviewed source; the machine-specific number exists in exactly one file.

Two Conan registrations must happen before that command, and neither is optional:

- `conan config install conan` — profiles resolve against `CONAN_HOME/profiles`, not against the
  repository, and `settings_user.yml` (which carries the `compiler.march` value the native profiles
  depend on) only reaches Conan through this command. Without it the run stops with
  `Profile not found: msvc_arm64_build`. The stage then verifies the names with
  `conan profile list` rather than trusting that the copy worked.
- `conan remote add conan-local-index ext/conan-center-index` — Qt and several other recipes are
  this project's own fork, not conancenter's. Without the remote the graph stops with
  `Package 'qt/6.12.0' not resolved`, which looks like a network fault. Removed and re-added each
  run, because Conan records the remote path absolutely.

**The cache location is probed, not assumed.** Upstream's `conan/global.conf` sets
`core.cache:storage_path` to a short path on the system drive — deliberately, to stay under
`MAX_PATH` — so Conan has to be able to create `C:\conan_<hash>`. An interpreter confined to a
sandboxed working directory cannot, and finds out part-way through a dependency build. Each
candidate root is therefore tested by having the Conan interpreter itself create a directory and
write a file in it, and the first root that passes is used. Set `WOA_VENV` to an environment
outside the restricted area when the repository lives inside one.

**The release lockfile is stale, and that is measured rather than inferred.** Against the pinned
commit it requests `qt/6.12.0#59bac82a…`, which conancenter does not carry and a local recipes
index cannot serve at all ("*The local-recipes-index can't provide a specific revision*"). Twelve
references were in that state. A developer cache created before the recipe index moved hides the
problem completely; a pristine clone meets it immediately. The stage works on a **copy** of the
lockfile in the work directory and, for each reference neither remote can serve, re-pins it to the
revision the vendored index does offer (`conan lock remove` followed by `conan lock add`), leaving
every other pin intact. Both take `--lockfile-out` explicitly: without it they write next to the
current directory and the file used for the install never changes, which presents as a recovery
that drops the same pin forever. The dropped names go to `stale-pins-dropped.txt`.

Re-pinning by version alone does not work, and establishing that took two wrong guesses. Leaving
the revision open lets conancenter win, and conancenter's `qt/6.12.0` is a **different recipe**
from the fork's: it configures cleanly and then ninja fails on
`src/frontends/gui/.qt/qml_imports/<target>_build.cmake`, a file the fork's package produces and
conancenter's does not. Allowing the version to drift (to 6.12.1) fails identically. So the
index's own revision is preferred, and the resolved lock kept in the work directory makes the
result reproducible from then on.

Source downloads that stall in transit are retried up to four times, because Conan keeps what it
already fetched and a re-run resumes rather than restarting. `requirements.txt` is **not**
installed wholesale — it pulls packages needing a Rust toolchain (`cryptography`) that the build
itself never imports; only the pinned Conan version is installed.

The scheduler wrapper is on `PATH` for this stage only, and only with `-Eco`. Dependency recipes
invoke `cl` by bare name and cannot be given a launcher, so wrapping by name is the only way to
reach them — but if CMake records the wrapper as the project's compiler, the Conan-generated
package configuration stops matching. Hence never on for `build`.

### 6. `build`

Configures with `cmake --preset conan-release` and builds with `--parallel`. Then it reads
`build.ninja` and **fails the build** when any of these is true:

- no rule carries `/GL`, so whole-program optimisation is off;
- any rule carries `/Od`, so a debug setting leaked in;
- no rule carries `/arch`, so the ISA baseline never reached the compiler;
- no rule and no toolchain entry carries `/LTCG`.

A profile that silently fails to apply produces a build that compiles, installs and runs — and is
wrong. Checking the generated rules costs a second and catches all four. The same reasoning applies
to a feature switch, which is why the build also refuses to pass when an ASIO SDK was supplied but
the cache does not record `ZRYTHM_WITH_ASIO=ON`, or the produced `zrythm.exe` holds no `ASIO` string.

**Three ASIO variables are involved, and the one that matters is easy to miss.**
`ZRYTHM_ASIO_SDK_PATH` and `ZRYTHM_ASIO_USE_EXTERNAL_SDK` decide which *headers* the build reads.
`ZRYTHM_WITH_ASIO` is the upstream option, default `OFF`, that defines `JUCE_ASIO=1` on the JUCE
target — the only thing that compiles ASIO support in at all. With the first two set and this one
off, the build configures, compiles, packages, installs and offers no ASIO devices, while every
configure-time statement about ASIO stays true. That is what happened here, and reading the finished
binary for `ASIO` is what showed it: the cache described a feature the shipped image does not have.

The core-affinity shim is **off by default** because of what it did on this machine: with the shim
on `PATH`, CMake's own compiler check failed on the try-compile with
`cl: command line error D8050: cannot execute "…\c1.dll"`, while the identical configure — same
toolchain, same flags — succeeded as soon as the shim was removed. Run twice in each direction. A
project placed under a path containing spaces builds through that same shim without trouble, so the
path is not the cause. `-Eco` still enables it on a machine where the try-compile survives; it is
an optimisation, not a requirement.

There is one **documented retry** of the build, for one specific ordering artefact. Qt writes
`.qt/qml_imports/<target>_build.cmake` while ninja is re-checking its `CONFIGURE_DEPENDS` globs,
but the rule that consumes the file is already in the graph, and ninja validates its inputs before
it starts. Measured here: `build.ninja` written at 05:50:44, the generated file at 05:51:22 —
created during the very run that reported it missing. A second invocation finds it present. The
retry triggers only on that exact message, only once, and announces itself.

The patched CMakeLists builds the bridge hosts by invoking
`<clone>\scripts\build_plugin_bridge.ps1`. That script was untracked in the development checkout, so
it never reached the generated patch, and the target failed with `The argument … to the -File
parameter does not exist` long after configure had succeeded — a packaging omission that looked
like a compile failure. It now ships as an overlay added-file, and the overlay stage asserts it is
present in the clone alongside the configure hook and `vec4alloc.h`.

That script locates CLAP and VST3 headers through CPM and LV2 through Conan, and both lookups now
honour relocated caches: `CPM_SOURCE_CACHE` may live outside the checkout, and this project's
package directory is `core.cache:storage_path` rather than `CONAN_HOME`, so it asks
`conan config show` where packages really are. A missing `dumpbin` is reported rather than fatal —
the architecture of the host is checked, but an absent tool must not abort the application build.

### 7. `package`

`cmake --install` into a staging directory, then `cpack -G INNOSETUP`. Both are checked: an empty
staging tree and a CPack run that produces no `.exe` are treated as failures rather than reported
as success.

Two packaging defects were found this way during development, and both would otherwise have
produced an installer that installed successfully and did not work:

- The bridge host was absent from the package. `CPACK_COMPONENTS_ALL` selects components, and the
  install rule for the host named none, so CPack dropped it silently. `cmake --install` puts the
  file in the staging tree regardless of component filtering, so the stage looked correct every
  time; only the packaged tree showed the omission.
- The host was built in Debug inside a Release build, because a custom target did not forward the
  configuration. It showed up as an implausible file size, not as an error.

### 8. `verify`

Every PE image in the staging tree is read and classified. The expectation is exact: all ARM64
except the x64 bridge host, and **no ARM64EC at all**. Anything else fails with the list. The
packaged `--verify-installation` self-check is then run from inside the staged tree.

### 9. `deliver`

Copies the installer into `dist\` and writes `build-report.json` in the work directory: the pin,
target, size, SHA-256 and MD5, the ASIO SDK used, the Conan home, and the log directory.

### 10. `install` (only with `-Install`)

Runs the delivered installer silently with **no `/DIR`**, so it picks its own default location — and
choosing that location is the entire purpose of the stage. It was established by installing the
official `Zrythm-2.0.0-alpha.10-win-arm64-ec…` package on this machine and reading back what it
registered: `InstallLocation = C:\Program Files\Zrythm 2.0\`, display name `Zrythm`, key
`Zrythm 2.0_is1`. Our packaging configuration lands in the same directory, so no override is
needed; the `C:\Program Files\Zrythm` path in the upstream manual belongs to the 1.x series and is
not what current installers do.

The installer it runs is the one `deliver` recorded, not whatever `dist\` happens to contain.
Selecting it by size descending picked an older package that was 1,094 bytes larger, and because that
package installs into the same directory under the same file names, every location and file assertion
below still passed — against the wrong build.

Once the installer exits, the stage reads the registry back and asserts:

- `InstallLocation` equals the expected path;
- `bin\zrythm.exe` exists there;
- `--verify-installation` passes from the installed location;
- the build cache reports `ZRYTHM_WITH_ASIO=ON` and `ZRYTHM_ASIO_USE_EXTERNAL_SDK=ON`, and the
  installed binary contains the ASIO backend — checked by reading the image for `ASIO`, which in a
  real build yields the device-type names (`ASIO Multimedia Driver`, `ASIO DirectX Full Duplex`) and
  the JUCE class names. A package that quietly lost ASIO support fails here;
- the registered `DisplayVersion` **changed** from what was there before.

The architecture check runs against the **staged tree** (96 images: 95 ARM64, 1 x64) rather than the
installed directory, and that is deliberate. Re-scanning an installed tree finds 97: the extra image is
`unins000.exe`, the uninstaller Inno Setup generates for itself, which is a 32-bit stub it writes
regardless of the target architecture. It is not something this build produces, so including it would
make an honest scan of a correct installation report a foreign x86 binary.

The last one matters more than it looks. An elevation prompt that nobody answered left the
previously installed copy untouched, and every file assertion above still passed, because the old
installation already had those files. The stage reported success against the wrong binary. With the
version check it now reports `the new package was not installed`.

The installer needs administrator rights, so expect one UAC prompt. `-FreshInstall` unregisters the
existing installation first and needs a second elevation; stacked prompts are presented one at a
time on the secure desktop and a queued prompt is invisible, which is exactly why this is opt-in
rather than the default. Uninstalls are reached through `Start-Process -Verb RunAs`, not a shell
redirection: an elevated child cannot raise its prompt when launched that way, and simply waits.
Both waits are bounded (2 minutes for an uninstall, 15 for the installer), so an unanswered prompt
ends the stage with a stated reason instead of hanging the run.

### 11. `cleanup`

Removes **what this run created, and only that** — which the earlier implementation did not do. It
used to delete the whole work-root directory, and to print "work tree removed" without re-testing,
while never seeing anything created outside that directory at all.

Three rules, each verified by running the stage against a tree with deliberate decoys planted in it:

1. **Inside the work root, only entries this pipeline makes are removed** (`src`, `stage`, `pkg`,
   `shim`, `asio-sdk`, `logs`, `probe`, the journal, the report, `conan.lock`, `run-paths.json`, and
   the two scratch files). The list is derived from the same variables that create those paths,
   because a hand-copied list omitted `probe` — found by testing, not by reading. Any other entry
   survives and is named in the output: `-WorkRoot` is an ordinary directory, and `-Only cleanup`
   on a work root holding someone's other files must not take them.
 2. **The dependency caches go too, by default.** They are downloads this run made: the cache root
    (Conan home plus the CPM source cache) and the short-path package storage directory this project's
    `global.conf` puts on the system drive, such as `C:\conan_a1b2c3`. `-KeepCache` preserves them when
    an incremental rebuild follows, because refetching and compiling Qt costs hours — but that is the
    caller's decision to make, not the script's. Two earlier versions got this wrong in opposite
    directions: `-Purge` deleted the cache root and never saw the storage directory, leaving 42.8 GB
    behind on a machine the stage claimed to have cleaned, and the disk pressure that produced then
    forced a manual deletion that broke a configured build tree.

    Attribution is by derivation, not only by record. `deps` writes the paths it populated into
    `run-paths.json`, but a missing or stale ledger no longer means nothing can be cleaned: the storage
    directory's name is the first six hex digits of `sha256` over the Conan home with forward slashes,
    exactly as the upstream config computes it, so the stage recomputes it. Verified on this machine —
    the home under `%LOCALAPPDATA%` hashes to `aa81b2`, matching the directory that existed, and the
    abandoned in-repo cache hashes to `0299b6`, which accounted for the other one. Even so, deletion
    requires the name to identify this pipeline: a cache root that is neither `woa-cache` nor the
    `WOA_CACHE_ROOT` you set is refused, and a `conan_<6 hex>` directory that is not empty and not
    attributable is left alone with a note, because this script cannot prove who filled it.

    Empty stubs left by abandoned attempts (a relocated cache root, an interrupted probe) are removed,
    since an empty directory matching the generated form can only have come from this pipeline.
3. **The delivery directory is pruned only when this run delivered.** Superseded installers are
   files this pipeline created, and leaving them beside the current one is what let an install stage
   select a stale package by size. An early version guessed "the newest matching file" when
   `deliver` had not run — and that guess **deleted the real deliverable** during a `-Only cleanup`
   test, because the older file had been copied and so carried an identical timestamp. Guessing is
   not acceptable where the operation is irreversible: with no delivery in this invocation the
   stage now leaves `dist\` entirely alone and says how many installers it found there. With a
   delivery, it removes only files matching this project's installer naming, only ones older than
   what was just delivered, and never the delivered file.

Each removal is re-tested rather than assumed. Windows leaves a directory behind in delete-pending
state after `Remove-Item` reports success, so the stage retries and then fails the run with the
paths that survived, instead of claiming a cleanup that did not happen.

The stage then checks the other half of its own claim: **is anything this run created still on disk?**
It looks for the work-root entries it recognises as its own, the cache root, and the storage directory —
from the ledger or from the derivation — and fails the run naming every path that remains. "Deleted only
what this run created" and "deleted everything this run created" are different promises, and verifying
only the first is what let 42.8 GB survive a stage that reported success.

After a real run on this machine, what remains from the build is: `dist\` with the installer, its
`.md5`, and the build report, plus the installed program under `Program Files`. The cleanup released
42.8 GB of package storage and 1.1 GB of cache root, each path re-tested after deletion.

`-KeepWork` skips the stage entirely. The build report is written next to the installer as well as
into the work directory, because the work directory is exactly what this stage deletes — the
summary used to print a report path that the same run then removed.

## Resuming

The journal is `state.json` inside the work directory (which defaults to `<drive>\woa-work`, not to
the repository — see `preflight`). It records, per stage: status, a fingerprint of its inputs,
evidence, and elapsed time. A stage is reused only while its fingerprint matches, so editing the
overlay re-runs the overlay and everything after it, while a move of `-Pin` re-runs from `clone`.

Two fingerprint and journal gaps were found by being bitten by them, and both are now closed:

- The overlay fingerprint covered only the patch, the manifest and the pin — so **editing a staged
  file** left the step marked current and the clone kept the old copy. Fingerprints now include a
  digest of the whole staged tree.
- A reused `preflight` skipped the steps that export environment, which left `CONAN_HOME` unset and
  Conan quietly using `%USERPROFILE%\.conan2`, and left the ASIO directory unset so a resumed build
  configured without external ASIO. Environment that later stages need is now established on every
  path, and the ASIO directory is additionally recovered from the `asio` stage's recorded evidence.
- The overlay step trusted its own "applied" marker. A marker copied to a different checkout claimed
  success for a tree that had never been patched; the step now verifies a file the patch creates
  before believing its marker.
- **The driver's own content is part of most fingerprints.** A run reused
  `build`/`package`/`verify`/`deliver` after `build.ps1` had been edited to pass a new configure
  flag, so the flag silently did nothing — every recorded input was still perfectly accurate. A
  stage whose behaviour is decided inside this script is now invalidated when this script changes.
  `clone` is excluded: what a pinned commit contains is not affected by editing the driver.
- Environment that later stages need is arranged on **every** path through the script, not only in
  preflight. Two instances: `CONAN_HOME` (a resumed run was silently using
  `%USERPROFILE%\.conan2`) and `ISCC.exe` on `PATH`, where `-Only package,verify,…` skipped
  preflight and CPack reported *"Cannot find Inno Setup compiler ISCC: likely it is not installed"*
  on a machine that has it.

When a stage fails it prints the log path and the exact command that resumes it:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Only build
```

Nothing is deleted on failure. The tree is left as it was so the failure can be inspected.

## Failures worth recognising

| Symptom | Usual cause |
| --- | --- |
| `error C1020` / unexpected `#endif` after editing the overlay | a guard was removed but its closer was not |
| `LNK1103 debugging information corrupt` | disk filled during a link; free space and re-run the stage |
| `patch does not apply` | the pin moved, or the tree is partially patched; `-Fresh` re-clones and re-applies |
| `error: RPC failed; curl 56` | transient network failure against GitHub; the stage retries on resume |
| Conan rejects `compiler.march` | `conan/settings_user.yml` did not declare `NEON`; that file is part of the overlay |
| A test binary exists but behaves oddly | the build exit code was not checked; a failed build leaves the previous binary in place |
| `undeclared identifier` for something that is declared | a stale precompiled header; delete `cmake_pch.cxx.pch` and `.obj` older than the header |
| `Profile not found: msvc_arm64_build` | `conan config install conan` did not run, or `CONAN_HOME` is not the home the profiles were installed into |
| `Package 'qt/6.12.0' not resolved` | the vendored index is not registered as a remote, or the stale-pin recovery was skipped |
| `Requirement 'qt/[>=6.12.0]' not in lockfile 'requires'` | a pin was removed without `--lockfile-partial`, which is required *with* the removal |
| `PermissionError` creating `C:\conan_<hash>` | the interpreter is confined to its working directory; see the cache probe under `deps` and `WOA_VENV` |
| `cl: error D8050: cannot execute "…\c1.dll"` during the compiler check | the affinity shim is active; build without `-Eco` |
| `if given arguments: "EXISTS" …` from soxr | the work root contains a space; move it, or pass `-WorkRoot` without one |
| `ninja: error: '…qml_imports/…_build.cmake' … missing and no known rule` | Qt's first-pass ordering; the stage retries once and says so. If it persists, the Qt recipe in use is not the vendored fork's |
| `The argument … to the -File parameter does not exist` for the bridge host | `scripts/build_plugin_bridge.ps1` is missing from the overlay |
| Installer reports success but the version did not change | the UAC prompt was declined or never answered; the install stage now fails on that instead of passing |

The last two are not hypothetical. Both were hit repeatedly during development, and both produce
output that looks like a source problem when the binary being run is not the binary that was
compiled.
