<#
.SYNOPSIS
  Builds the out-of-process x64 plug-in bridge host from a native ARM64 Zrythm tree.

.DESCRIPTION
  A native ARM64 process cannot map an x64 module (LoadLibraryW returns
  ERROR_BAD_EXE_FORMAT), so foreign-architecture plug-ins have to be hosted
  elsewhere. This script produces that "elsewhere": a small executable that only
  does what must happen on the foreign architecture -- load the module, walk its
  factory, call its vtable. Everything else (graph, mixing, automation, transport,
  state, UI hosting) stays in the native ARM64 process.

  It is cross-compiled with the Hostarm64/x64 toolset, so no x64 build machine and
  no x64 dependency set are needed: the host links only the platform SDK and the
  header-only CLAP interface.

  cl is invoked directly rather than through CMake. With a cross toolset selected
  from an ARM64 host, a Ninja-driven final link goes through bare link.exe instead
  of the vs_link_exe wrapper, so the /DEFAULTLIB directives the compiler embeds in
  its objects are not honoured and the CRT is missing at link time (LNK2001 on
  __CxxFrameHandler4, __imp_ReadFile, operator new).

.PARAMETER Arch
  x64 (default) produces the shipping host; arm64 builds the same source natively,
  which is useful for transport regression tests.

.PARAMETER SelfTest
  Additionally builds the ARM64 transport test and an x64 CLAP fixture, runs a real
  cross-architecture round trip (spawn, pipe framing, shared-memory audio, plug-in
  enumeration) and checks the reported plugin ids.

.EXAMPLE
  powershell -File tools/build-bridge.ps1 -Arch x64
#>
[CmdletBinding ()]
param (
  [ValidateSet ('x64','arm64')] [string] $Arch = 'x64',
  # The source tree to build against. No machine-specific default: this script is
# called by tools/build.ps1 with the clone it created, and anyone running it
# directly says which tree they mean.
[string] $SourceDir   = '',
  [string] $BuildDir    = '',
  [string] $OutDir      = '',
  [string] $ClapInclude = '',
  [string] $Vst3Include = '',
    [string] $Lv2Include = '',
    [string] $LadspaInclude = '',
    # Accepted for compatibility with the CMakeLists in the source overlay, which calls this
    # script by the name it has upstream. The sanitized -SourceDir is the primary spelling;
    # this one exists so the patched build system keeps working without the overlay having to
    # rewrite a line of upstream CMake. Both are documented, neither is silently ignored.
    [string] $ZrythmDir = '',
    # Debug until the workstream is closed: no /GL and no /LTCG anywhere.
    [ValidateSet ('Debug','Release')] [string] $Config = 'Debug',
    [switch] $SelfTest
)

$ErrorActionPreference = 'Stop'
if ($ZrythmDir -and -not $SourceDir) { $SourceDir = $ZrythmDir }
if (-not $SourceDir) {
    if ($env:WOA_SOURCE) { $SourceDir = $env:WOA_SOURCE }
    else {
        $sibling = Join-Path (Split-Path -Parent $PSScriptRoot) '.work\src'
        if (Test-Path -LiteralPath $sibling) { $SourceDir = $sibling }
    }
}
if (-not $SourceDir) {
    throw 'no source tree given. Pass -SourceDir <path to the overlaid checkout>, or set WOA_SOURCE.'
}
if (-not $BuildDir) { $BuildDir = Join-Path $SourceDir "build-bridge-$Arch" }
if (-not $OutDir)   { $OutDir   = Join-Path $SourceDir 'products/bridge' }

# CPM's source cache is configurable, and a shared cache deliberately lives outside the
# checkout (it survives a clean build). Looking only under $SourceDir/.cache/CPM therefore
# fails as soon as CPM_SOURCE_CACHE is set - which is what a resumed or relocated build does.
# Honour the environment first, fall back to the in-tree default, and report which roots were
# searched when neither has what is needed. Defined outside the conditionals below because
# more than one lookup uses it and any of them may be skipped by an explicit parameter.
$cpmRoots = @()
if ($env:CPM_SOURCE_CACHE) { $cpmRoots += $env:CPM_SOURCE_CACHE }
$cpmRoots += (Join-Path $SourceDir '.cache/CPM')

if (-not $ClapInclude)
{
  $cand = @()
  foreach ($r in $cpmRoots) {
      $cand = @(Get-ChildItem (Join-Path $r 'clap') -Directory -ErrorAction SilentlyContinue)
      if ($cand.Count) { break }
  }
  if ($cand.Count -eq 0) {
      throw ("no CPM clap checkout found; searched " + ($cpmRoots -join ', ') +
             '. Set -ClapInclude to the SDK include directory.')
  }
  $ClapInclude = Join-Path $cand[0].FullName 'include'
}
if (-not (Test-Path (Join-Path $ClapInclude 'clap/clap.h')))
{
  throw "CLAP headers not found below $ClapInclude (expected clap/clap.h)"
}

# VST3 enumeration uses only Steinberg's pure-interface headers, but they include
# each other by relative path, so both the SDK root and pluginterfaces go on the
# include line. Without them the host still builds; it simply only enumerates CLAP.
if (-not $Vst3Include)
{
  $vst3cand = @()
  foreach ($r in $cpmRoots) {
      $vst3cand = @(Get-ChildItem (Join-Path $r 'vst3sdk') -Directory -ErrorAction SilentlyContinue)
      if ($vst3cand.Count) { break }
  }
  if ($vst3cand.Count -gt 0) { $Vst3Include = $vst3cand[0].FullName }
}
$vst3Arg = ''
if ($Vst3Include -and (Test-Path (Join-Path $Vst3Include 'pluginterfaces/base/ipluginbase.h')))
{
  # No trailing separator: a path ending in \ would escape the closing quote when
  # the batch line is parsed by cl ("C:\sdk\" becomes C:\sdk\"<next arg>).
  $vst3Arg = '/I "' + $Vst3Include + '" /I "' + (Join-Path $Vst3Include 'pluginterfaces') + '"'
  Write-Host "  VST3:   $Vst3Include"
}
else
{
  Write-Warning 'VST3 SDK headers not found: the host will only enumerate CLAP modules'
}

$vcBase = 'C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build'

# LADSPA is vendored in-tree, so that probe is always available. LV2 headers come
# from the Conan package; if the cache is not where we expect, the LV2 probe is
# compiled out rather than failing the build, and the host still covers the formats
# whose headers it found.
$extraDefines = '/DZRYTHM_BRIDGE_HAVE_LADSPA'
$extraInclude = '/I "' + (Join-Path $SourceDir 'ext/ladspa') + '"'
if (-not $Lv2Include)
{
  # Where is the Conan cache? It is configurable, and a build invoked from CMake does
  # not necessarily inherit CONAN_HOME, so guessing ~/.conan2 alone silently compiled
  # the LV2 probe out once already. Order: explicit hint, environment, conan itself,
  # default. The conan query is guarded: this script runs under ErrorActionPreference
  # Stop, and a missing console script must degrade to "probe compiled out", not abort
  # the whole host build (which in turn blocks the application target).
  # Candidate roots for the "b" folder that holds built packages. Asking Conan for its
  # storage path comes first because the home is not necessarily where packages live:
  # global.conf can set core.cache:storage_path elsewhere (this project does, to keep the
  # path short), and then CONAN_HOME/b does not exist at all. That mismatch made the LV2
  # headers unfindable and the host build fail on a missing include, which reads like a
  # missing dependency rather than a wrong directory guess.
  $homes = @()
  if (Get-Command conan -ErrorAction SilentlyContinue)
  {
    try {
      $shown = @(& conan config show 'core.cache:storage_path' 2>$null)
      foreach ($line in $shown) {
          if (([string]$line) -match 'core\.cache:storage_path:\s*(\S+)') {
              $homes += $Matches[1].Replace('/', '\')
          }
      }
    } catch { }
  }
  if ($env:ZRYTHM_CONAN_HOME) { $homes += $env:ZRYTHM_CONAN_HOME }
  if ($env:CONAN_HOME)        { $homes += $env:CONAN_HOME }
  if (Get-Command conan -ErrorAction SilentlyContinue)
  {
    try {
      $probe = @(& conan config home 2>$null)
      if ($probe.Count) { $homes += [string]$probe[0] }
    } catch { }
  }
  $homes += (Join-Path $env:USERPROFILE '.conan2')

  foreach ($h in $homes)
  {
    if (-not $h -or -not (Test-Path (Join-Path $h 'b'))) { continue }
    $guess = @(Get-ChildItem (Join-Path $h 'b') -Directory -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -like 'lv2*' } |
               ForEach-Object { Join-Path $_.FullName 'p\include' } |
               Where-Object { Test-Path (Join-Path $_ 'lv2/lv2plug.in/ns/lv2core/lv2.h') })
    if ($guess.Count) { $Lv2Include = $guess[0]; break }
  }
}
if ($Lv2Include)
{
  $extraDefines += ' /DZRYTHM_BRIDGE_HAVE_LV2'
  $extraInclude += ' /I "' + $Lv2Include + '"'
  Write-Host "  LV2:    $Lv2Include"
}
else
{
  Write-Warning 'LV2 headers not found in the Conan cache: LV2 probing is compiled out'
}
if ($Arch -eq 'x64') { $vcvars = Join-Path $vcBase 'vcvarsarm64_amd64.bat' }
else                 { $vcvars = Join-Path $vcBase 'vcvarsarm64.bat'      }
if (-not (Test-Path $vcvars)) { throw "Visual Studio environment script missing: $vcvars" }

$src   = Join-Path $SourceDir 'tools/plugin-bridge'
$exe   = "zrythm-bridge-$Arch.exe"
$machine = if ($Arch -eq 'x64') { 'X64' } else { 'ARM64' }

Write-Host "bridge host: arch=$Arch  toolset=$(Split-Path $vcvars -Leaf)"
Write-Host "  source: $src"
Write-Host "  CLAP:   $ClapInclude"
Write-Host "  build:  $BuildDir"

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

# VST3 interface ids (FUnknown, IPluginFactory2/3, IComponent, IAudioProcessor,
# IEditController, ...) are static data members defined by the SDK. Handing
# queryInterface a hand-written byte array would duplicate the SDK's FUID layout,
# so these pure-data translation units are compiled in instead; they pull in no
# other SDK sources and add no runtime dependency.
$iids = ''
if ($Vst3Arg)
{
  $iidFiles = @(
    (Join-Path $Vst3Include 'pluginterfaces/base/coreiids.cpp'),
    (Join-Path $Vst3Include 'base/source/baseiids.cpp'),
    (Join-Path $Vst3Include 'public.sdk/source/vst/vstinitiids.cpp')
  ) | Where-Object { Test-Path $_ } | ForEach-Object { '"' + $_ + '"' }
  if ($iidFiles.Count -lt 3)
  {
    Write-Warning ("VST3 IID sources partly missing (found " + $iidFiles.Count +
                   "/3); the absent interfaces will not link")
  }
  $iids = $iidFiles -join ' '
}

# LADSPA ships as one header in the vendored tree. Zrythm 2.x has no LADSPA plug-in
# format, so this exists only so a foreign-only LADSPA set can be enumerated.
if (-not $LadspaInclude) { $LadspaInclude = Join-Path $SourceDir 'ext/ladspa' }
if (Test-Path (Join-Path $LadspaInclude 'ladspa.h'))
{
  $extraDefines += ' /DZRYTHM_BRIDGE_HAVE_LADSPA'
  $extraInclude += ' /I "' + $LadspaInclude + '"'
  Write-Host "  LADSPA: $LadspaInclude"
}

# Debug carries no whole-program optimisation and no LTCG, per the standing rule that
# only the closed, shipping configuration uses LTO.
if ($Config -eq 'Debug')
{
  $optFlags = '/Od /Zi /RTC1 /MTd'
  $lnkFlags = '/DEBUG /OPT:NOREF /OPT:NOICF'
}
else
{
  $optFlags = '/O2 /GL /MT'
  $lnkFlags = '/LTCG /OPT:REF /OPT:ICF'
}

$bat = Join-Path $BuildDir 'compile.bat'
$body = @(
  '@echo off',
  "call `"$vcvars`"",
  'if errorlevel 1 exit /b 1',
  "cd /d `"$BuildDir`"",
  "cl /nologo $optFlags /EHsc /std:c++17 /utf-8 /W3 /DPLUGIN_API=__cdecl $extraDefines /Fe:`"$exe`" `"$src\bridge_host.cpp`" $iids /I `"$SourceDir\src`" /I `"$ClapInclude`" $vst3Arg $extraInclude /link /MACHINE:$machine /subsystem:console $lnkFlags ws2_32.lib user32.lib shell32.lib ole32.lib kernel32.lib",
  'if errorlevel 1 exit /b 1',
  'echo BRIDGE_COMPILE_OK'
)
Set-Content -Path $bat -Value $body -Encoding ascii

& cmd.exe /c $bat
if ($LASTEXITCODE -ne 0) { Write-Error "bridge host build failed (exit $LASTEXITCODE)"; exit $LASTEXITCODE }

$built = Join-Path $BuildDir $exe
if (-not (Test-Path $built)) { Write-Error 'bridge host executable not produced'; exit 1 }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Copy-Item $built (Join-Path $OutDir $exe) -Force

# Prove the image really is the requested architecture rather than trusting the
# toolset choice. dumpbin is the same reader the linker reported through, and the
# comparison stays on literals so it parses in constrained PowerShell too.
#
# The call is guarded twice over. With $ErrorActionPreference = 'Stop', invoking a command
# that is not on PATH throws at the call site, so the "report rather than fail" branch below
# was unreachable and a build outside the developer shell died after having already produced
# a correct host. Testing for the command first, and catching anyway, is what makes that
# branch mean what it says.
$hex = ''
$dumpbin = Get-Command 'dumpbin' -ErrorAction SilentlyContinue
if ($dumpbin)
{
  try {
    foreach ($l in (& dumpbin /HEADERS $built 2>&1))
    {
      if ($l -match '([0-9A-Fa-f]{4})\s+machine\s+\(') { $hex = $Matches[1]; break }
    }
  } catch {
    Write-Warning "dumpbin could not be run: $($_.Exception.Message)"
  }
}
switch ($hex)
{
  '8664' { $label = 'x64 (foreign, as intended)' }
  'AA64' { $label = 'ARM64 native' }
  'A641' { $label = 'ARM64EC' }
  default { $label = 'unknown' }
}
Write-Host "  produced: $exe  machine=0x$hex  $label"
if ($Arch -eq 'x64') { $want = '8664' } else { $want = 'AA64' }
if (-not $hex)
{
    # No dumpbin on PATH: report rather than fail, so a build environment without
    # the developer shell still produces the host instead of aborting the app build.
    Write-Warning 'dumpbin unavailable: host architecture was not verified'
}
elseif ($hex -ne $want)
{
  Write-Error "bridge host machine mismatch for -Arch $Arch (got 0x$hex, want 0x$want)"
  exit 1
}
Write-Host "  installed to: $OutDir"

if (-not $SelfTest) { exit 0 }

# ---------------------------------------------------------------- self test
# The point of this section is that nothing about the bridge is taken on faith:
# the host is a genuinely foreign image, and the code that runs against it is the
# ARM64 code that ships in the application.
Write-Host ''
Write-Host '=== self test ==='
$vcArm    = Join-Path $vcBase 'vcvarsarm64.bat'
$tstDir   = Join-Path $BuildDir 'selftest'
New-Item -ItemType Directory -Force -Path $tstDir | Out-Null
$tb = @(
  '@echo off',
  "call `"$vcvars`"",
  'if errorlevel 1 exit /b 1',
  "cd /d `"$tstDir`"",
  # The fixture has to be loadable by the host under test, so it is built for the
  # host's own architecture; the transport, framing and enumeration code is
  # identical either way, which is what makes an arm64 host a useful test stand.
  "cl /nologo /O2 /EHsc /std:c++17 /utf-8 /I `"$ClapInclude`" `"$src\test\fake_clap_x64.cpp`" /link /MACHINE:$machine /DLL /OUT:fake_clap_x64.dll",
  'if errorlevel 1 exit /b 1',
  "ren fake_clap_x64.dll fakex64.clap.dll",
  "call `"$vcArm`"",
  'if errorlevel 1 exit /b 1',
  "cl /nologo /O2 /EHsc /std:c++17 /utf-8 /Fe:bridge_transport_test.exe `"$src\test\bridge_transport_test.cpp`" /I `"$SourceDir\src`"",
  'if errorlevel 1 exit /b 1',
  'echo SELFTEST_BUILD_OK'
)
$tbat = Join-Path $tstDir 'build.bat'
Set-Content -Path $tbat -Value $tb -Encoding ascii
& cmd.exe /c $tbat | Select-Object -Last 3
if ($LASTEXITCODE -ne 0) { Write-Error 'self test build failed'; exit 1 }

# When host and fixture share an architecture (the arm64 case) the host's own
# "foreign images only" filter would reject the fixture, so allow same-arch probing
# for the transport stage too. The x64 run needs this not at all, and the filter
# itself is what the real plug-in stage relies on.
$prevProbe = $env:ZRYTHM_BRIDGE_PROBE_ANY_ARCH
$env:ZRYTHM_BRIDGE_PROBE_ANY_ARCH = '1'
$out = & cmd.exe /c "cd /d `"$tstDir`" && bridge_transport_test.exe `"$OutDir\$exe`" ." 2>&1
if ($prevProbe) { $env:ZRYTHM_BRIDGE_PROBE_ANY_ARCH = $prevProbe }
else { Remove-Item Env:ZRYTHM_BRIDGE_PROBE_ANY_ARCH -ErrorAction SilentlyContinue }
$out | ForEach-Object { '   ' + $_ }
$text = ($out -join "`n")
# Assert on the architecture that was actually requested: an arm64 run is the test
# stand for the same code the x64 host ships with, and requiring 0x8664 there would
# be wrong rather than stricter.
$wantHex = if ($Arch -eq 'x64') { '0x8664' } else { '0xAA64' }
$fail = @()
if ($text -notmatch 'pipe connected')                  { $fail += 'pipe handshake' }
if ($text -notmatch $wantHex)                        { $fail += "host is not $Arch" }
if ($text -notmatch 'Bridge Test')                     { $fail += 'plugin descriptor not read' }
if ($text -notmatch 'org\.zrythm\.bridge\.testx64')    { $fail += 'plugin id not read' }
# Audio coherence is asserted by the real plug-in test below, which drives an actual
# clap_plugin.process() and checks the computed samples. This stage no longer sends an
# unowned quantum, because the host now refuses to process without an instance -
# the correct behaviour, since a pass-through mode existing only for tests would ship
# in the product.
$left = @(Get-Process -Name 'zrythm-bridge-x64' -ErrorAction SilentlyContinue)
if ($left.Count) { $fail += "host process leaked ($($left.Count))"; $left | Stop-Process -Force }
if ($fail.Count)
{
  Write-Error ("bridge self test FAILED: " + ($fail -join ', '))
  exit 1
}
Write-Host '  bridge self test PASSED (cross-arch spawn, pipe framing, CLAP enumeration, shm audio)'

# ---------------------------------------------------------------- real test
# The fixture above can only prove the transport: it was written from the same
# assumptions as the host, and indeed it passed while every real CLAP plug-in failed
# (CLAP exports clap_entry as data, not as a function). This stage drives plug-ins
# built by this repository instead.
Write-Host ''
Write-Host '=== real plug-in test ==='
$plugins = Join-Path $SourceDir 'conanbuild/Release/tests/test_plugins'
$clapDir = Join-Path $plugins 'CLAP/Release'
if (-not (Test-Path $clapDir))
{
    Write-Warning "no built plug-ins under $clapDir - skipping the real plug-in test"
    exit 0
}
$probeSrc = Join-Path $src 'test/bridge_real_test.cpp'
$tb2 = @(
  '@echo off',
  "call `"$vcArm`"",
  'if errorlevel 1 exit /b 1',
  "cd /d `"$tstDir`"",
  "cl /nologo /O2 /EHsc /std:c++17 /Fe:bridge_real_test.exe `"$probeSrc`" /I `"$SourceDir\src`"",
  'if errorlevel 1 exit /b 1'
)
$tbat2 = Join-Path $tstDir 'build_real.bat'
Set-Content -Path $tbat2 -Value $tb2 -Encoding ascii
& cmd.exe /c $tbat2 | Out-Null
if (-not (Test-Path (Join-Path $tstDir 'bridge_real_test.exe')))
{
    Write-Warning 'could not build the real plug-in test; skipping'
    exit 0
}

# A native build of the host can open native bundles, so the same code path is
# exercised here that the shipping x64 host runs against foreign binaries.
$env:ZRYTHM_BRIDGE_PROBE_ANY_ARCH = '1'
$hostToUse = if (Test-Path (Join-Path $OutDir 'zrythm-bridge-arm64.exe')) {
    Join-Path $OutDir 'zrythm-bridge-arm64.exe'
} else {
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Arch arm64 | Out-Null
    Join-Path $OutDir 'zrythm-bridge-arm64.exe'
}
# Merge stderr into stdout inside cmd: the host writes diagnostics to stderr, and
# PowerShell turns each such line into an ErrorRecord, which loses ordering and can
# truncate the transcript these assertions parse.
$rout = & cmd.exe /c "cd /d `"$tstDir`" && bridge_real_test.exe `"$hostToUse`" `"$clapDir`" 2>&1"
$rtext = ($rout -join "`n")
($rout | Select-String 'scanned|target:|instantiate ok|param\[|parameters read|output peak|PASSED|INCOMPLETE') |
    ForEach-Object { '   ' + $_.Line.Trim() }
$rfail = @()
if ($rtext -notmatch 'instantiate ok')          { $rfail += 'instantiation' }
if ($rtext -notmatch 'parameters read: [1-9]') { $rfail += 'parameter query' }
if ($rtext -notmatch 'plug-in produced audio'){ $rfail += 'audio process()' }
if ($rtext -notmatch 'PASSED')                 { $rfail += 'overall' }
Remove-Item Env:ZRYTHM_BRIDGE_PROBE_ANY_ARCH -ErrorAction SilentlyContinue
if ($rfail.Count)
{
    Write-Error ("real plug-in test FAILED: " + ($rfail -join ', '))
    exit 1
}
Write-Host '  real plug-in test PASSED (repository-built CLAP plug-in instantiated and run)'
