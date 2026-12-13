<#
.SYNOPSIS
    Build a native ARM64 (Windows on ARM) package from the pinned upstream source plus
    this repository's overlay.

.DESCRIPTION
    One entry point for the whole flow:

      preflight  confirm this is Windows on ARM, and that the toolchain is present
      clone      fetch upstream at the pinned commit and verify the object id
      overlay    apply the source overlay, stage the third-party patch set and profiles
      asio       find or fetch the ASIO SDK, adapt the audio backend to it
      deps       resolve and build the dependency graph with Conan
      build      configure and compile, then assert the intended compiler flags were used
      package    install into a staging tree and produce the Inno Setup installer
      verify     check every PE image in the package and run the packaged self-check
      deliver    copy the installer and a build report into dist
      cleanup    remove everything the run created, except what it delivered

    Resume: each step records a fingerprint of its inputs in .work\state.json. A step is
    skipped only while its inputs are unchanged; if you edit the overlay or move the pin,
    that step and everything after it re-runs. Nothing is deleted on failure, and
    -Only / -Skip let you re-run a single stage after fixing a cause.

    Nothing outside the work directory is modified without asking. The cleanup stage removes what
    this run created - the work tree, the Conan home and CPM cache, and the short-path package
    storage directory - and verifies each removal; -KeepCache preserves the caches when an
    incremental rebuild is planned, and -KeepWork leaves the whole tree in place.

.PARAMETER Target
    native   the machine-tuned build: ISA baseline from probe-isa, full LTO, /O2 /Ob3
    portable armv8.0+lse baseline, suitable for distributing to any ARM64 PC

.PARAMETER Only
    Run just these steps, e.g. -Only build,package. Prerequisites are still checked.

.PARAMETER Skip
    Omit these steps.

.PARAMETER Check
    Preflight plus an overlay dry-run report. Changes nothing.

.PARAMETER Fresh
    Ignore the state journal and redo every selected step.

.PARAMETER Yes
    Non-interactive: accept confirmations, but never implies consent to the ASIO SDK
    licence, which still needs -AcceptAsioLicense.

.PARAMETER AsioSdk
    Path to an extracted ASIO SDK, or to its zip. Skips the download entirely.

.PARAMETER AcceptAsioLicense
    States that you have read the ASIO SDK licence at
    https://www.steinberg.net/developers/asiosdk-open/ and accept it. Required before
    this script will fetch the SDK.

  .PARAMETER KeepWork
      Deliver the installer but leave the build tree in place.
  
  .PARAMETER Eco
      Route the compiler and linker through the core-affinity shim for faster builds on a
      big.LITTLE ARM64 CPU. Off by default because on the machine this was developed on it
      breaks CMake's compiler check for this project (cl dies with D8050 while resolving the
      shim); the plain toolchain builds correctly. WOA_ECO=1 does the same without the flag.

  .PARAMETER Install
      After delivering, install the package on this machine at the location the official
      installer uses, then check the installed copy: its registered location, its own
      --verify-installation self-check, and that ASIO is present in the binary. Off by
      default, because installing writes to Program Files and prompts for elevation.
      Any Zrythm already installed is removed first, so the two builds cannot be mixed in
      one directory.

.PARAMETER Purge
    Also delete the Conan and CPM caches under %LOCALAPPDATA%. Irreversible and slow to
    rebuild; off by default.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1
    Full run, prompting where consent or a choice is needed.

.EXAMPLE
    ... -File tools\build.ps1 -Check
    Report what this machine and toolchain can do, changing nothing.

.EXAMPLE
    ... -File tools\build.ps1 -Only build,package -Yes
    Resume straight into the compile and repackage.

.NOTES
    Exit codes: 0 success, 1 a step failed, 2 bad usage, 3 this machine is not Windows
    on ARM, 4 a required tool is missing, 5 the delivered artifact failed verification.
#>

[CmdletBinding()]
param(
    [ValidateSet('native', 'portable')] [string] $Target = 'native',
    [string[]] $Only = @(),
    [string[]] $Skip = @(),
    [string] $Pin = '',
    [string] $WorkRoot = '',
    [string] $OutDir = '',
    [string] $AsioSdk = '',
    [switch] $AcceptAsioLicense,
    [switch] $Check,
    [switch] $Fresh,
    [switch] $Yes,
    [switch] $DryRun,
    # Deliver, but leave the working tree in place.
    [switch] $KeepWork,
    # Kept for compatibility: removing the dependency caches is the default now, so this does
    # nothing on its own. See -KeepCache.
    [switch] $Purge,
    # Leave the dependency caches in place. Deleting them is the default because they are files
    # this pipeline downloaded, and the stage is meant to remove what a run created. Pass this
    # when an incremental rebuild is planned: it costs hours to fetch and build them again.
    [switch] $KeepCache,
    [switch] $List,
    [switch] $Install,
    # With -Install: uninstall whatever is registered first, so the install is proven from an
    # empty state rather than as an upgrade over an existing copy. Costs a second elevation
    # prompt, which is why it is not the default.
    [switch] $FreshInstall,
    # Route cl/link/rc through the affinity shim. Off by default: see Install-EcoShim for the
    # measured reason.
    [switch] $Eco,
    [int] $Jobs = 0
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# With -File, PowerShell hands over each argument as a literal string, so -Only clone,overlay
# arrives as the single value "clone,overlay" rather than two steps. Splitting here means the
# natural spelling works from a shell, from a shortcut and from CI alike.
$Only = @($Only | ForEach-Object { "$_" -split '[,; ]+' } | Where-Object { $_ })
$Skip = @($Skip | ForEach-Object { "$_" -split '[,; ]+' } | Where-Object { $_ })
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------------------
# Constants and layout
# ---------------------------------------------------------------------------

# Upstream is pinned by full object id, not by branch name: a branch moves, and a build
# that silently followed a move could not be reproduced after the fact.
$DefaultPin      = '9997895e4d5acf551e7b29d17cec6e893f5156aa'   # v2.0.0-alpha.10
$UpstreamUrl     = 'https://github.com/zrythm/zrythm.git'
$AsioPage        = 'https://www.steinberg.net/asiosdk'
$AsioLicencePage = 'https://www.steinberg.net/developers/asiosdk-open/'
$AsioVersion     = '2.3.5'
# Direct download offered by the page above. Kept as a candidate rather than a certainty:
# vendor download URLs move, and a stale one is reported as a failure with the page to
# fetch from manually instead of being retried blindly.
$AsioCandidates  = @(
    "https://static.steinberg.net/download/AsioSdk$($AsioVersion -replace '\.','').zip",
    'https://www.steinberg.net/wp-content/uploads/2024/01/AsioSdk235.zip'
)

$RepoRoot = Split-Path -Parent $PSScriptRoot
if (-not $WorkRoot) {
    # The build tree must not sit under a path containing spaces. This is not a stylistic
    # preference: ext/soxr/CMakeLists.txt passes an "EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/lsr-tests"
    # condition through cmake_dependent_option, and CMake 4.x evaluates that string after
    # substituting the path, so a space splits it into extra arguments and configure dies with
    # 'if given arguments: "EXISTS" "C:/.../A-Works" "DSH Works/..."'. Measured here: configuring
    # under this repository (which is inside a folder with a space in its name) fails that way,
    # while the same tree under a space-free root configures fine.
    #
    # So the default work root is the first candidate without a space, preferring locations close
    # to the repository, and the choice is stated rather than kept quiet - it also keeps the tree
    # short, which matters against MAX_PATH in a Qt build.
    $candidates = @(
        (Join-Path $RepoRoot '.work'),
        (Join-Path $env:LOCALAPPDATA 'woa-work'),
        # Plain concatenation rather than Join-Path: Windows PowerShell 5.1 makes ChildPath a
        # mandatory parameter, so a single-argument Join-Path fails at parse time.
        ($env:SystemDrive + '\woa-work')
    )
    $WorkRoot = @($candidates | Where-Object { $_ -and $_.IndexOf(' ') -lt 0 }) | Select-Object -First 1
    if (-not $WorkRoot) {
        # Nothing sane was space-free; keep the repository default and let preflight report it.
        $WorkRoot = Join-Path $RepoRoot '.work'
    }
}
$script:WorkRootHasSpace = ($WorkRoot.IndexOf(' ') -ge 0)
# Recorded before any stage runs, because preflight, Write-State and Main each create the directory
# on demand: by the time cleanup executes, Test-Path can no longer say whether the root was here
# first or was made by this run.
$script:WorkRootPreexisted = Test-Path -LiteralPath $WorkRoot
if (-not $OutDir)   { $OutDir   = Join-Path $RepoRoot 'dist' }
if (-not $Pin)      { $Pin = $DefaultPin }

$CloneDir   = Join-Path $WorkRoot 'src'
$BuildDir   = Join-Path $WorkRoot 'src\conanbuild\Release'
$StageDir   = Join-Path $WorkRoot 'stage'
$PkgDir     = Join-Path $WorkRoot 'pkg'
$ShimDir    = Join-Path $WorkRoot 'shim'
$AsioDir    = Join-Path $WorkRoot 'asio-sdk'
$LogDir     = Join-Path $WorkRoot 'logs'
$StateFile  = Join-Path $WorkRoot 'state.json'
$ReportJson = Join-Path $WorkRoot 'build-report.json'

# Script-scope state that other steps read. These must be initialised here rather than inside
# a step: with the resume journal, a step can be skipped entirely, and Set-StrictMode makes a
# later read of an unset variable fatal. The first run of -Only deps hit exactly this.
$script:NeedConanBootstrap = $false
$script:CMakeExe = $null
$script:CacheRootPreexisted = $false
$script:DeliveredInstaller = ''
$script:ReportDelivered = ''
# Set once this run's cleanup stage has deleted its tree, so the closing journal save does not put
# the directory back.
$script:WorkRootRemoved = $false

# The dependency caches live outside the repository deliberately: rebuilding them costs hours,
# so the cleanup step must not be able to remove them by accident. WOA_CACHE_ROOT relocates
# them on a machine where %LOCALAPPDATA% is small, slow, or - as happened on this one - briefly
# stuck in delete-pending after an interrupted run.
$CacheRoot  = if ($env:WOA_CACHE_ROOT) { $env:WOA_CACHE_ROOT }
              else { Join-Path $env:LOCALAPPDATA 'woa-cache' }
$ConanHome  = Join-Path $CacheRoot 'conan2'
$CpmCache   = Join-Path $CacheRoot 'cpm'

$OverlayDir = Join-Path $RepoRoot 'overlay\windows-arm64'
$PatchFile  = Join-Path $OverlayDir 'source.patch'
$Manifest   = Join-Path $OverlayDir 'overlay.json'
$StagedFiles= Join-Path $OverlayDir 'files'

# 'install' is opt-in (-Install) because it writes to Program Files and needs elevation; the
# documented pipeline itself stops at delivering the package.
$AllSteps = @('preflight','clone','overlay','asio','deps','build','package','verify','deliver')
if ($Install) { $AllSteps += 'install' }
$AllSteps += 'cleanup'
$PortableProfiles = @{ h = 'msvc_arm64_release'; b = 'msvc_arm64_build' }
$NativeProfileBase = 'msvc_arm64_native'

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

$script:StepFailures = @()
$script:Warnings = @()

function Write-Line([string] $Text) { [Console]::Out.WriteLine($Text) }

function Write-Info([string] $Text) {
    Write-Host "        $Text" -ForegroundColor Gray
}
function Write-Good([string] $Text) {
    Write-Host "        $Text" -ForegroundColor Green
}
function Write-Bad([string] $Text) {
    Write-Host "        $Text" -ForegroundColor Red
}
function Write-Note([string] $Text) {
    $script:Warnings += $Text
    Write-Host "  [note] $Text" -ForegroundColor DarkYellow
}

function Write-Head([string] $Text) {
    Write-Host ''
    Write-Host "  == $Text ==" -ForegroundColor Cyan
}

function Test-Cmd([string] $Name) {
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Get-RegValue($Object, [string] $Name) {
    <#
    .SYNOPSIS
        Read an optional registry value as a string, or ''.
    .DESCRIPTION
        Uninstall subkeys are inconsistent: plenty have no DisplayName, and under
        Set-StrictMode touching a property that is absent throws rather than returning
        $null. Every registry walk here goes through this so one sparse key cannot abort
        a scan that is only looking for a match.
    #>
    if ($null -eq $Object) { return '' }
    if (-not $Object.PSObject.Properties[$Name]) { return '' }
    $v = $Object.$Name
    if ($null -eq $v) { return '' }
    return [string]$v
}

function Get-CMakeExe {
    <#
    .SYNOPSIS
        Find a CMake that satisfies the version this tree requires.
    .DESCRIPTION
        Whatever happens to be first on PATH is not good enough. This machine had two: a 4.1.2
        bundle shipped with an IDE and a 4.3.1 with Visual Studio. Upstream's toolchain requires
        cmake/[>=4.3], and the difference is not cosmetic - Qt's CMake functions generate
        src/frontends/gui/.qt/qml_imports/<name>_build.cmake during configure, and under 4.1.2
        that file was simply never written, so ninja failed with a missing dependency whose name
        does not mention CMake at all.

        Order: WOA_CMAKE, then the CMake bundled with the selected Visual Studio, then PATH.
    #>
    $required = [version]'4.3'

    $candidates = @()
    if ($env:WOA_CMAKE) { $candidates += $env:WOA_CMAKE }
    foreach ($vs in @(
            (Join-Path ${env:ProgramFiles} 'Microsoft Visual Studio'),
            (Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio'))) {
        if (Test-Path -LiteralPath $vs) {
            $candidates += @(Get-ChildItem -Path $vs -Recurse -Filter 'cmake.exe' -EA SilentlyContinue |
                             Where-Object { $_.FullName -like '*CommonExtensions*CMake*bin*' } |
                             Select-Object -First 1 -ExpandProperty FullName)
        }
    }
    $onPath = Get-Command 'cmake.exe' -ErrorAction SilentlyContinue
    if ($onPath) { $candidates += $onPath.Source }

    foreach ($c in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        $verLine = @(& $c --version 2>&1 | Select-Object -First 1)
        $ver = $null
        if ($verLine -and (([string]$verLine[0]) -match '(\d+)\.(\d+)')) {
            $ver = [version]::new([int]$Matches[1], [int]$Matches[2])
        }
        if ($ver -and $ver -ge $required) {
            Write-Info "cmake: $ver ($c)"
            return $c
        }
        Write-Info "cmake $ver at $c is older than $required; skipping"
    }
    return $null
}

function Get-RevisionKeys {
    # Walk the conan list JSON until a "revisions" object is found and return its keys.
    # Written as a recursive walk because the nesting under the remote name is not stable
    # across Conan versions.
    param($Node)
    if ($null -eq $Node) { return @() }
    if ($Node.PSObject.Properties['revisions']) {
        return @($Node.revisions.PSObject.Properties.Name)
    }
    foreach ($p in $Node.PSObject.Properties) {
        $r = @(Get-RevisionKeys -Node $p.Value)
        if ($r.Count) { return $r }
    }
    return @()
}

function Get-LocalIndexRevision {
    <#
    .SYNOPSIS
        The revision the vendored recipe index can serve for a reference, or $null.
    .DESCRIPTION
        The vendored index holds this project's own fork of the recipes. When the release
        lockfile pins a revision nothing can serve, that fork is a better substitute than
        conancenter's package of the same version: measured here, qt/6.12.0 exists in the
        index as one revision (56593b62...) while conancenter offers four different ones, and
        building against a conancenter qt produced a Qt-side generated file this project does
        not expect. Same version, different recipe - the difference matters.
    #>
    param([string] $Ref)
    $json = & conan.exe list "$Ref#*" -r conan-local-index --format=json 2>$null | Out-String
    if (-not $json.Trim()) { return $null }
    try {
        $parsed = $json | ConvertFrom-Json
    } catch {
        return $null
    }
    $revs = @(Get-RevisionKeys -Node $parsed)
    if ($revs.Count) { return $revs[0] }
    return $null
}

function Get-Sha256([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Invoke-NativeText {
    <#
    .SYNOPSIS
        Run a native command and return its exit code plus its output lines.
    .DESCRIPTION
        The script sets $ErrorActionPreference = 'Stop', which is right for cmdlets but wrong
        for external tools: git, cargo and python write progress and diagnostics to stderr on
        success, and with redirection plus Stop PowerShell turns each such line into a
        terminating error whose message is the tool's own text. That is how a working network
        check and a cache probe both failed with someone else's traceback as the reason.

        Everything that reads a native command's output goes through here so the behaviour is
        stated once instead of being remembered at each call site.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $File,
        [string[]] $CmdArgs = @()
    )
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = @(& $File @CmdArgs 2>&1)
        $code = $LASTEXITCODE
        return @{
            code  = [int]$code
            lines = @($raw | ForEach-Object { [string]$_ })
        }
    } finally {
        $ErrorActionPreference = $previous
    }
}

# Combine a few short hashes into one fingerprint. Comparing fingerprints, rather than
# trusting that a step "probably" still applies, is what makes resume safe: an edited
# overlay or a moved pin invalidates exactly the steps that depend on it.
function Get-TreeDigest([string] $Path) {
    <#
    .SYNOPSIS
        One hash covering every file under a directory, by relative path and content.
    .DESCRIPTION
        Fingerprints that only cover the manifest miss the payload it points at: the staged
        files were edited, the step was judged unchanged, and the clone kept the old copy. Any
        directory whose contents change what the build does has to be part of the fingerprint,
        which is what this provides.
    #>
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return 'none' }
    $items = @(Get-ChildItem -LiteralPath $Path -Recurse -File -EA SilentlyContinue |
               Sort-Object FullName |
               ForEach-Object { $_.FullName.Substring($Path.Length) + '=' + (Get-Sha256 $_.FullName) })
    if (-not $items.Count) { return 'empty' }
    return (Get-Fingerprint -Parts $items)
}

function Get-Fingerprint([string[]] $Parts) {
    $joined = ($Parts | Where-Object { $_ }) -join '|'
    if (-not $joined) { return 'none' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($joined)
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = $hash.ComputeHash($bytes)
    } finally {
        $hash.Dispose()
    }
    return ([System.BitConverter]::ToString($digest) -replace '-', '').Substring(0, 16).ToLowerInvariant()
}

function Invoke-Captured {
    <#
    .SYNOPSIS
        Run a native command, tee its output to a log, and return the exit code.
    .DESCRIPTION
        Every external tool here can fail in a way that only the log explains (a linker
        error, a Conan recipe failure, a compiler that did not find the ARM64 toolset), so
        output is always captured to a file as well as shown. Returning the code rather
        than throwing lets each step decide what a nonzero status means.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $File,
        # Named CmdArgs rather than Args: $Args is an PowerShell automatic variable, and
        # shadowing it inside a function invites a very confusing bug.
        [string[]] $CmdArgs = @(),
        [Parameter(Mandatory = $true)][string] $Log,
        [string] $WorkingDir = '',
        [switch] $Quiet
    )
    if ($WorkingDir) { Push-Location -LiteralPath $WorkingDir }
    try {
        $quoted = ''
        foreach ($a in $CmdArgs) {
            if ($a -match '[\s"]') {
                $quoted += ' "' + ($a -replace '"', '\"') + '"'
            } else {
                $quoted += ' ' + $a
            }
        }
        $cmdLine = ('"{0}"{1}' -f $File, $quoted)
        # The output must not reach this function's success stream. An earlier version piped
        # it through Tee-Object, so the caller received an array of log lines with the exit
        # code appended, and a plain '$code -ne 0' test was true for every successful
        # command -- a tool that always reports failure is worse than one that crashes.
        # Output now goes to Write-Host, which writes to the host rather than the pipeline.
        if ($Quiet) {
            & cmd.exe /c "$cmdLine > `"$Log`" 2>&1" | Out-Null
            return [int]$LASTEXITCODE
        }
        $lines = @(& cmd.exe /c "$cmdLine 2>&1")
        foreach ($l in $lines) { Write-Host "          $l" }
        $code = $LASTEXITCODE
        if ($lines.Count) {
            $lines | Add-Content -LiteralPath $Log -Encoding UTF8 -ErrorAction SilentlyContinue
        }
        return [int]$code
    } finally {
        if ($WorkingDir) { Pop-Location }
    }
}

function Request-Confirm {
    <#
    .SYNOPSIS
        Ask before an action the user cannot easily undo.
    .DESCRIPTION
        -Yes answers yes; a non-interactive session (no console window to answer in) also
        proceeds, because otherwise CI would hang forever waiting on a prompt it can never
        see. Destructive steps print exactly what they will remove first.
    #>
    param([Parameter(Mandatory = $true)][string] $Question)
    if ($Yes) { return $true }
    if ([Console]::IsInputRedirected) { return $true }
    $answer = Read-Host "$Question [y/N]"
    return ($answer -match '^\s*y')
}

# ---------------------------------------------------------------------------
# Environment setup
# ---------------------------------------------------------------------------

function Set-BuildEnvironment {
    <#
    .DESCRIPTION
        Import the ARM64 developer environment and clear the things that break this build.

        Must be called once before any step that runs a compiler or Conan, and not only from
        preflight: the resume journal can skip preflight entirely, and a build that then runs
        with no ARM64 toolchain and no CONAN_HOME fails far later with misleading symptoms (an
        earlier run silently used the default cache because of exactly this). The work is cheap
        and idempotent, so calling it twice costs nothing.

        Enter-VsDevShell cannot be used here: it keeps a case-insensitive environment
        dictionary and throws "Item has already been added" when the process already
        holds entries such as NO_PROXY and no_proxy, which Windows does treat as distinct
        variables. Capturing `set` from a cmd that has called vcvarsarm64.bat avoids it
        and is also what gives native ARM64 cl.exe and link.exe (host arm64, target
        arm64) rather than an emulated cross tool.

        The MSVC bin directory is then placed first on PATH. Without that, Git for
        Windows ships /usr/bin/link.exe -- a GNU linker -- which shadows MSVC's link and
        fails the build with an option it does not understand.
    #>
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    # Already applied in this process? vcvarsarm64 sets VSCMD_ARG_TGT_ARCH, so its presence
    # with the right value means the import happened and repeating it buys nothing.
    if ($env:VSCMD_ARG_TGT_ARCH -eq 'arm64' -and $env:CONAN_HOME -eq $ConanHome) {
        return
    }
    if (-not (Test-Path -LiteralPath $vswhere)) {
        throw 'vswhere.exe not found. Install Visual Studio 2022 or later with the ' +
              '"Desktop development with C++" workload and the ARM64 toolchain.'
    }
    $installPath = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.ARM64 -property installationPath 2>$null |
                    Select-Object -First 1)
    if (-not $installPath) {
        $installPath = (& $vswhere -latest -products * -property installationPath 2>$null | Select-Object -First 1)
    }
    if (-not $installPath) { throw 'No Visual Studio installation found.' }

    $vcvars = Join-Path $installPath 'VC\Auxiliary\Build\vcvarsarm64.bat'
    if (-not (Test-Path -LiteralPath $vcvars)) {
        throw "vcvarsarm64.bat not found under $installPath. Install the 'MSVC ARM64 build tools' component."
    }

    $dump = Join-Path $env:TEMP ("woa-vcvars-{0}.txt" -f $PID)
    & cmd.exe /c "call `"$vcvars`" >NUL 2>&1 && set > `"$dump`"" | Out-Null
    if (-not (Test-Path -LiteralPath $dump)) { throw 'Importing the ARM64 toolchain environment failed.' }
    try {
        foreach ($line in (Get-Content -LiteralPath $dump)) {
            $i = $line.IndexOf('=')
            if ($i -lt 1) { continue }
            $name = $line.Substring(0, $i)
            $value = $line.Substring($i + 1)
            Set-Item -LiteralPath "Env:$name" -Value $value -ErrorAction SilentlyContinue
        }
    } finally {
        Remove-Item -LiteralPath $dump -Force -ErrorAction SilentlyContinue
    }

    if ($env:VCToolsInstallDir) {
        $bin = Join-Path $env:VCToolsInstallDir 'bin\Hostarm64\arm64'
        if (Test-Path -LiteralPath $bin) { $env:Path = $bin + ';' + $env:Path }
    }

    # A proxy from another tool breaks git and Conan against GitHub and ConanCenter.
    foreach ($v in 'HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','http_proxy','https_proxy','all_proxy') {
        Remove-Item -LiteralPath "Env:$v" -ErrorAction SilentlyContinue
    }
    $env:NO_PROXY = '*'
    $env:GIT_TERMINAL_PROMPT = '0'
    # Python tools here write diagnostics that end up in the logs (pip, conan, the overlay
    # engine). On a Chinese Windows the console default is CP936, so any non-ASCII text a
    # subprocess emits arrives as mojibake once captured. Forcing UTF-8 keeps the logs
    # readable, which matters because these logs are the only explanation a failure gets.
    $env:PYTHONUTF8 = '1'
    $env:PYTHONIOENCODING = 'utf-8'
    $env:VSLANG = '1033'                  # English diagnostics, so failures parse consistently
    $env:PYTHONUTF8 = '1'
    $env:QT_QPA_PLATFORM = 'offscreen'    # no window system is attached during a build
    # CONAN_HOME is the variable Conan 2 reads. An earlier version set a
    # prefixed name that nothing consumed, so the cache silently landed in the
    # user profile instead of the location the cleanup step documents.
    $env:CONAN_HOME = $ConanHome
    if (-not $env:CPM_SOURCE_CACHE) { $env:CPM_SOURCE_CACHE = $CpmCache }

    # Deliberately NOT setting CL=/MP: ninja already runs one compiler per job, so /MP
    # would multiply threads by the job count and push work onto the efficiency cores.
    # Parallelism belongs in --parallel. See tools/eco-launch/eco_launch.c.
    $env:_CL_ = ''
    $env:_LINK_ = ''

    Write-Info "toolchain: $installPath"
    Write-Info "conan home: $ConanHome"

    # The cache root is only reported here, not validated. Validating it needs the interpreter
    # that will actually write to it, and that is Conan's own python inside the clone's
    # virtualenv, which does not exist until the dependencies stage creates it. Testing with
    # the system python gives a false pass: on the machine this was developed on, the system
    # interpreter could write to %LOCALAPPDATA% while the virtualenv interpreter could not, so
    # a probe here would have said "writable" and the build would still have died. Select-WritableCacheRoot
    # runs there, with the right interpreter.
    Write-Info "cache root (intent): $CacheRoot"

    # Checked here rather than left to CMake, because the failure surfaces deep inside a
    # subproject's option handling with a message that names neither spaces nor this script.
    if ($script:WorkRootHasSpace) {
        Write-Bad "the work directory contains a space: $WorkRoot"
        Write-Info 'CMake 4.x cannot configure this project under such a path (soxr builds an'
        Write-Info 'EXISTS(...) condition from the source dir and the space splits it).'
        Write-Info 'Re-run with -WorkRoot pointing somewhere without spaces, e.g.'
        Write-Info ('    -WorkRoot "' + ($env:SystemDrive + '\woa-work') + '"')
        return @{ status = 'abort'; code = 5; evidence = 'work path contains a space' }
    }
    Write-Info "work root: $WorkRoot"
}

function Select-WritableCacheRoot {
    <#
    .SYNOPSIS
        Pick a dependency cache location the given interpreter can actually write.
    .DESCRIPTION
        Two separate traps made this necessary, both hit during real runs on this machine.

        Write permission is per process image, not per user. A sandbox or an AppData
        redirection can let the system python write into %LOCALAPPDATA% while denying the
        interpreter living in a virtualenv, so the only meaningful probe is one run by the
        executable that Conan will run.

        Deleting a directory does not always free the name: if a handle still referenced it,
        the path sits in delete-pending, where writing a file inside still appears to work but
        creating a child fails with ERROR_ACCESS_DENIED. Hence creating the real child
        directories is part of the test, with a short retry so a transient state is not
        reported as a permanent one.
    #>
    param([string] $PythonExe)

    $candidates = @()
    if ($env:WOA_CACHE_ROOT) { $candidates += $env:WOA_CACHE_ROOT }
    $candidates += (Join-Path $env:LOCALAPPDATA 'woa-cache')
    $candidates += (Join-Path $RepoRoot '.cache')

    foreach ($c in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
        $probeDir = Join-Path $c 'conan2'
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $ok = $false
            if ($PythonExe -and (Test-Path -LiteralPath $PythonExe)) {
                # The probe is a real file rather than -c with an embedded script: nesting
                # PowerShell quoting inside Python quoting inside a variable produced a script
                # that would not parse, and the failure looked like a permissions problem.
                $probeFile = Join-Path $WorkRoot 'cache_probe.py'
                @(
                    'import os, sys',
                    'root = sys.argv[1]',
                    'for sub in ("conan2", "cpm"):',
                    '    d = os.path.join(root, sub)',
                    '    os.makedirs(d, exist_ok=True)',
                    'f = os.path.join(root, "conan2", ".write-probe")',
                    'open(f, "w").write("ok")',
                    'assert open(f).read() == "ok"',
                    'os.remove(f)',
                    'print("writable")',
                    ''
                ) | Set-Content -LiteralPath $probeFile -Encoding ASCII
                $r = Invoke-NativeText -File $PythonExe -CmdArgs @($probeFile, $c)
                $ok = (($r.lines) -contains 'writable')
                if (-not $ok -and $attempt -eq 3) {
                    Write-Info ("probe said: " + (($r.lines | Select-Object -Last 2) -join ' | '))
                }
            }
            if ($ok) {
                if ($c -ne $CacheRoot) {
                    Write-Note "the cache root $CacheRoot is not writable by the build interpreter; using $c instead"
                }
                Write-Info "cache root (verified with $([IO.Path]::GetFileName($PythonExe))): $c"
                return $c
            }
            Start-Sleep -Seconds 2
        }
        Write-Info "cache root not usable by the build interpreter: $c"
    }
    throw ("none of these cache locations can be written by $PythonExe : " +
           ($candidates -join ', ') + '. Set WOA_CACHE_ROOT to a writable directory and re-run.')
}
function Install-EcoShim {
    # Opt-in, and off by default, because of what was measured on this machine.
    #
    # The shim exists to keep compiles off the "efficient" cores of a big.LITTLE ARM64 CPU, which
    # is a real throughput win. But with it on PATH, CMake's own compiler check for this project
    # fails: cl.exe is invoked through the shim and dies with
    #
    #   cl: command line error D8050: cannot execute "...\c1.dll"
    #
    # on the try-compile, while the same configure with the identical toolchain and flags succeeds
    # as soon as the shim is removed. That comparison was run twice in each direction, so it is
    # the shim and not the toolchain, the flags, or the spaces in the workspace path (a project
    # placed under a path with spaces builds fine through the same shim). The dependency builds
    # driven by Conan were also unaffected, so this is narrow - but it blocks the build of the
    # application itself, which is the point of the whole script.
    #
    # So the default is the plain toolchain. Set -Eco or WOA_ECO=1 to try the affinity shim, for
    # example on a machine where the try-compile does survive it; it is an optimisation, not a
    # requirement, and a build that cannot configure is worth less than a fast one that does not
    # exist.
    if (-not ($Eco -or $env:WOA_ECO)) {
        return $null
    }

    <#
    .SYNOPSIS
        Build the launch wrapper and place it on PATH under the compiler tool names.
    .DESCRIPTION
        Windows applies a background execution-speed policy to processes started from a
        detached console. On a heterogeneous ARM64 part that confines a compiler to the
        slow cluster: the measured difference is roughly a third of the throughput, and
        the setting is per-process and not expressible through a job object, so a wrapper
        has to be applied to each compiler process itself.

        The wrapper detects that it was invoked as cl, link or rc, finds the real tool
        further along PATH and starts it with the policy cleared. Putting it on PATH also
        covers dependency builds, which Conan starts by bare name and cannot be given a
        launcher for at all.

        It is enabled only around steps that spawn compilers, and removed afterwards: if
        CMake recorded the shimmed cl.exe as CMAKE_CXX_COMPILER for the whole tree, the
        Conan-generated package configuration stops matching.
    #>
    $src = Join-Path $RepoRoot 'tools\eco-launch\eco_launch.c'
    if (-not (Test-Path -LiteralPath $src)) {
        Write-Note 'eco_launch.c is missing; dependency builds will run at reduced throughput.'
        return $false
    }
    if (-not (Test-Path -LiteralPath $ShimDir)) {
        New-Item -ItemType Directory -Force -Path $ShimDir | Out-Null
    }
    $eco = Join-Path $ShimDir 'eco.exe'
    if (-not (Test-Path -LiteralPath $eco)) {
        Push-Location -LiteralPath $ShimDir
        try {
            $code = Invoke-Captured -File 'cl.exe' -CmdArgs @(
                '/nologo','/O2','/W3','/D_CRT_SECURE_NO_WARNINGS', $src, '/Fe:eco.exe'
            ) -Log (Join-Path $LogDir 'eco-launch.log') -Quiet
        } finally {
            Pop-Location
        }
        if ($code -ne 0 -or -not (Test-Path -LiteralPath $eco)) {
            Write-Note 'the eco launcher failed to build; see logs\eco-launch.log. Expect a slower dependency build.'
            return $false
        }
    }
    foreach ($t in 'cl.exe','link.exe','rc.exe') {
        Copy-Item -LiteralPath $eco -Destination (Join-Path $ShimDir $t) -Force
    }
    return $true
}

# ---------------------------------------------------------------------------
# State journal
# ---------------------------------------------------------------------------

function Read-State {
    if ((Test-Path -LiteralPath $StateFile) -and (-not $Fresh)) {
        try {
            $raw = Get-Content -LiteralPath $StateFile -Raw
            if ($raw) {
                # ConvertFrom-Json yields a PSCustomObject; a plain table is easier to
                # update and to write back without type surprises.
                $obj = $raw | ConvertFrom-Json
                $tbl = @{}
                foreach ($p in $obj.PSObject.Properties) { $tbl[$p.Name] = $p.Value }
                return $tbl
            }
        } catch {
            Write-Note 'state journal unreadable; this run treats every step as pending.'
        }
    }
    return @{}
}

function Write-State($State) {
    # Two cases where writing the journal would contradict what was promised.
    #
    # -Check is documented as writing nothing, yet it created the work directory in order to store
    # the preflight result - which is how a repository ended up with a .work tree that no build had
    # asked for.
    #
    # After this run's cleanup stage removed the tree, saving the journal would recreate it: the
    # machine was left holding a state.json produced by a run that had just reported "nothing this
    # run created remains on disk". The journal describes stages that no longer exist, so it is
    # dropped with them.
    if ($Check -or $DryRun) { return }
    if ($script:WorkRootRemoved) { return }
    # Not for -Check or -DryRun: both are advertised as writing nothing, and creating the work tree
    # first contradicts that - it left a directory on a machine whose cleanup stage had just reported
    # everything removed. Steps that genuinely need it create their own subdirectory.
    if (-not $Check -and -not $DryRun -and -not (Test-Path -LiteralPath $WorkRoot)) {
        New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null
    }
    ($State | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $StateFile -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

function Resolve-InnoSetup {
    <#
    .SYNOPSIS
        Locate ISCC.exe and put it on PATH.
    .DESCRIPTION
        Called from Main as well as from preflight. CPack's INNOSETUP generator looks for ISCC on
        PATH, so a run that selects only the later stages (-Only package,verify) and therefore never
        executes preflight reaches cpack without it and fails with "Cannot find Inno Setup compiler
        ISCC: likely it is not installed" on a machine where it plainly is. Environment that a
        later stage needs is established on every path through the script, for the same reason
        Set-BuildEnvironment is.

        Discovery order: explicit variable, PATH, the registry entry Inno's own installer writes,
        then the default directories. A portable install outside Program Files is common on build
        machines, and the registry is where that still leaves a trace.
    #>
    param([switch] $QuietWhenFound)
    $iscc = $env:DSH_ISCC
    if (-not $iscc) { $iscc = $env:WOA_ISCC }
    if ($iscc -and -not (Test-Path -LiteralPath $iscc)) { $iscc = $null }
    if (-not $iscc) {
        $onPath = Get-Command 'ISCC.exe' -ErrorAction SilentlyContinue
        if ($onPath) { $iscc = $onPath.Source }
    }
    if (-not $iscc) {
        foreach ($sub in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                                         'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -EA SilentlyContinue)) {
            $d = Get-ItemProperty $sub.PSPath -EA SilentlyContinue
            $name = Get-RegValue $d 'DisplayName'
            $loc  = Get-RegValue $d 'InstallLocation'
            if ($name -like '*Inno Setup*' -and $loc) {
                $cand = Join-Path $loc 'ISCC.exe'
                if (Test-Path -LiteralPath $cand) { $iscc = $cand; break }
            }
        }
    }
    if (-not $iscc) {
        foreach ($root in @(
                (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6'),
                (Join-Path $env:ProgramFiles 'Inno Setup 6'))) {
            if (Test-Path -LiteralPath (Join-Path $root 'ISCC.exe')) { $iscc = (Join-Path $root 'ISCC.exe'); break }
        }
    }
    if ($iscc) {
        $env:DSH_ISCC = $iscc
        $env:Path = (Split-Path -Parent $iscc) + ';' + $env:Path
        $script:IsccExe = $iscc
        return $iscc
    }
    return $null
}

function Step-Preflight {
    Write-Head 'preflight: machine and toolchain'

    # --- this must be a real Windows-on-ARM machine -------------------------------
    $arch = $env:PROCESSOR_ARCHITECTURE
    $native = $env:PROCESSOR_ARCHITEW6432
    $isArm = ($arch -eq 'ARM64') -or ($native -eq 'ARM64')
    if (-not $isArm) {
        Write-Bad "this machine reports processor architecture '$arch', not ARM64."
        Write-Info 'The overlay targets a native ARM64 build. On an x64 host the toolchain'
        Write-Info 'can cross-compile, but the ISA probe and the installer would describe a'
        Write-Info 'different machine, so the script stops rather than producing a package'
        Write-Info 'whose tuning claims cannot be checked here.'
        return @{ status = 'abort'; code = 3; evidence = 'not Windows on ARM' }
    }

    $os = [Environment]::OSVersion.Version
    Write-Good ("Windows on ARM: build {0}.{1}, {2}, {3} logical CPUs" -f $os.Major, $os.Build, $arch, [Environment]::ProcessorCount)
    if ($os.Build -lt 19041) {
        Write-Note 'Windows 10 2004 or later is expected; older builds have partial ARM64 tooling.'
    }

    # --- toolchain presence -------------------------------------------------------
    $missing = @()
    foreach ($t in 'git','curl','tar') {
        if (-not (Test-Cmd $t)) { $missing += $t }
    }
    if ($missing.Count) {
        Write-Bad "missing commands: $($missing -join ', ')"
        Write-Info 'Install Git for Windows (git) and curl (bundled with Windows 11; otherwise'
        Write-Info 'add "Git LFS" / curlOptionalFeature). See docs/BUILDING.md.'
        return @{ status = 'abort'; code = 4; evidence = 'missing required tool' }
    }

    $python = $null
    foreach ($c in 'python','py') {
        if (Test-Cmd $c) { $python = $c; break }
    }
    if (-not $python) {
        Write-Bad 'no python on PATH; Conan and the overlay tools need it.'
        return @{ status = 'abort'; code = 4; evidence = 'missing required tool' }
    }

    Set-BuildEnvironment

    # CMake gets its own resolver: the version on PATH may be too old for this tree, which
    # fails much later and much more obscurely than a "not found" would.
    $script:CMakeExe = Get-CMakeExe
    if (-not $script:CMakeExe) {
        Write-Bad ("no CMake 4.3 or newer was found. This tree's toolchain requires cmake/[>=4.3]; " +
                   'the one bundled with Visual Studio usually qualifies. Set WOA_CMAKE to name one.')
        return @{ status = 'abort'; code = 4; evidence = 'no CMake >= 4.3' }
    }

    foreach ($t in 'cl','ninja') {
        if (-not (Test-Cmd "$t.exe") -and -not (Test-Cmd $t)) {
            Write-Bad "$t not usable after importing the ARM64 toolchain."
            Write-Info 'Check that the Visual Studio C++ ARM64 workload is installed and that'
            Write-Info 'this is the correct edition (2022 or newer).'
            return @{ status = 'abort'; code = 4; evidence = 'missing required tool' }
        }
    }

    # Conan normally lives in the project virtualenv. Look for one rather than making the
    # user activate it first, but do not create or install into anyone's Python unprompted.
    if (-not (Test-Cmd 'conan')) {
        foreach ($venv in @($env:WOA_VENV,
                            (Join-Path $RepoRoot '.venv'),
                            (Join-Path $RepoRoot 'venv'),
                            (Join-Path $CloneDir 'venv'),
                            (Join-Path $CloneDir '.venv'))) {
            if (-not $venv) { continue }
            $scripts = Join-Path $venv 'Scripts'
            if (Test-Path -LiteralPath (Join-Path $scripts 'conan.exe')) {
                $env:Path = $scripts + ';' + $env:Path
                Write-Info "using conan from $scripts"
                break
            }
        }
    }
    # Conan is not treated as a missing prerequisite, because it is not: the clone carries a
    # requirements.txt that pins it, so the dependencies stage builds the environment itself.
    # Aborting here would make "works out of the box" mean "set up a virtualenv by hand
    # first". Python is the genuine prerequisite and is checked above.
    if (-not (Test-Cmd 'conan')) {
        $script:NeedConanBootstrap = $true
        Write-Note 'conan is not on PATH; the dependencies stage will create a virtualenv from'
        Write-Note 'the clone and install its pinned requirements into it.'
    } else {
        $script:NeedConanBootstrap = $false
        # Invoke-Captured returns an exit code, not output, so reading the version through it
        # would print a number. Captured directly instead.
        $r = Invoke-NativeText -File 'conan.exe' -CmdArgs @('--version')
        $conanVer = if ($r.code -eq 0 -and $r.lines.Count) { $r.lines[0] } else { 'unknown' }
        Write-Info "conan: $conanVer"
    }

    # Inno Setup is required by CPack's INNOSETUP generator; 6.7 or newer understands ARM64. The
    # resolver also runs from Main, so preflight only reports the outcome rather than repeating the
    # lookup that produced it.
    $iscc = Resolve-InnoSetup
    if ($iscc) {
        Write-Info "Inno Setup: $iscc"
    } else {
        Write-Note ('Inno Setup was not found. Install 6.7 or newer (winget install JRSoftware.InnoSetup)' +
                    ' before the package step; an ARM64-capable version is required.')
    }

    # --- disk space ---------------------------------------------------------------
    # The drive letter comes from the path text, not from creating the directory. The previous code
    # made the work root just to ask which drive it was on, which contradicted -Check's promise that
    # it writes nothing - and it left a directory behind on a machine the cleanup stage had just
    # emptied.
    $drive = 'C'
    if ($WorkRoot -match '^([A-Za-z]):') { $drive = $Matches[1].ToUpperInvariant() }
    $freeGB = (Get-PSDrive -Name $drive).Free / 1GB
    # A Release tree with full-LTO objects plus a staged install and the installer.
    $neededGB = if ($Target -eq 'native') { 40 } else { 35 }
    if ($freeGB -lt $neededGB) {
        Write-Note ("only {0:N1} GB free on {1}:; about {2} GB is comfortable for a Release build" -f $freeGB, $drive, $neededGB + ' with LTO intermediates')
        Write-Info 'Running out of space mid-link fails with a corrupt-debug-info error on'
        Write-Info 'later targets, which does not look like a disk problem at all.'
    } else {
        Write-Info ("disk: {0:N1} GB free on {1}:" -f $freeGB, $drive)
    }

    # --- network ------------------------------------------------------------------
    # The reachability note has to say what actually happened: an earlier version tested
    # $LASTEXITCODE after a pipeline that left it unset, so a working network was reported
    # as unreachable and the real cause was invisible. Success is now the only thing that
    # clears the flag, and the tool's own output is kept for the failure message.
    # Three states, not two. With a boolean, the skipped probe under -DryRun reported "upstream not
    # reachable over HTTPS ()" on a network that was tested reachable seconds earlier: the message
    # described a machine state that had never been measured, only a choice this run made.
    $probe = $null
    $probeOut = ''
    if (-not $DryRun) {
        try {
              # Both traps here were hit: piping into Select-Object -First leaves $LASTEXITCODE
              # at -1 for a command that succeeded, and a bare 2>&1 under Stop turns git's
              # ordinary stderr into a terminating error. Invoke-NativeText avoids both.
              $r = Invoke-NativeText -File 'git' -CmdArgs @('ls-remote', '--exit-code', $UpstreamUrl, 'HEAD')
              $probe = ($r.code -eq 0)
              $probeOut = if ($r.lines.Count) { $r.lines[0] } else { '' }
        } catch {
            $probeOut = $_.Exception.Message
        }
    }
    if ($probe) {
        Write-Good 'upstream reachable; toolchain ready'
    } else {
        if ($null -eq $probe) {
            Write-Note 'upstream reachability was not probed (dry run makes no network calls)'
        } else {
            $why = if ($probeOut) { $probeOut } else { 'no reason returned by git' }
            Write-Note ("upstream not reachable over HTTPS ({0}); fetch steps will retry." -f $why)
        }
    }

    return @{ status = 'ok' }
}

function Step-Clone {
    Write-Head "clone: upstream at $Pin"
    # Guarded first: this stage created the work root and its logs directory even under -DryRun, so
    # a run that promises to write nothing left a directory tree on disk.
    if ($DryRun) {
        Write-Info "DRY RUN: would fetch $UpstreamUrl and check out $Pin into $CloneDir"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }
    if (-not (Test-Path -LiteralPath $LogDir)) {
        New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    }

    if ((Test-Path -LiteralPath (Join-Path $CloneDir '.git')) -and (-not $Fresh)) {
          $headLines = @(git -C $CloneDir rev-parse HEAD 2>$null)
          $head = if ($headLines.Count) { [string]$headLines[0] } else { '' }
          if ($head -eq $Pin) {
            Write-Good "already at the pinned commit ($head)"
            return @{ status = 'ok'; evidence = $head }
        }
        Write-Info "existing clone is at '$head'; checking out the pinned commit."
    } elseif (-not (Test-Path -LiteralPath $CloneDir)) {
        New-Item -ItemType Directory -Force -Path $CloneDir | Out-Null
    }

    if ($DryRun) {
        Write-Info "would fetch $UpstreamUrl and check out $Pin into $CloneDir"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $CloneDir '.git'))) {
        $ri = Invoke-NativeText -File 'git' -CmdArgs @('init', $CloneDir)
        if ($ri.code -ne 0) { throw ("git init failed (exit {0}): {1}" -f $ri.code, (($ri.lines | Select-Object -Last 2) -join ' | ')) }
        $rr = Invoke-NativeText -File 'git' -CmdArgs @('-C', $CloneDir, 'remote', 'add', 'origin', $UpstreamUrl)
        if ($rr.code -ne 0) { throw ("git remote add failed (exit {0}): {1}" -f $rr.code, (($rr.lines | Select-Object -Last 2) -join ' | ')) }
    }

    # Fetching a specific object avoids downloading the whole branch history, but some
    # hosts refuse it; falling back to a normal fetch keeps this working either way.
    $code = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'fetch', '--depth', '1', 'origin', $Pin) `
                            -Log (Join-Path $LogDir 'clone.log')
    if ($code -ne 0) {
        Write-Info 'a shallow single-object fetch was refused; falling back to a branchless fetch.'
        $code = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'fetch', '--no-tags', 'origin', $Pin) `
                                -Log (Join-Path $LogDir 'clone.log')
        if ($code -ne 0) { throw "git fetch failed (see $LogDir\clone.log)" }
    }
    $code = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'checkout', '--detach', 'FETCH_HEAD') `
                            -Log (Join-Path $LogDir 'clone.log')
    if ($code -ne 0) { throw 'git checkout of the pinned commit failed' }

      $headLines = @(git -C $CloneDir rev-parse HEAD)
      $head = if ($headLines.Count) { [string]$headLines[0] } else { '' }
      if ($head -ne $Pin) {
        throw "checked out $head but the pin is $Pin; refusing to build the wrong tree."
    }

    # Submodules are part of the pinned state, not an optional extra.
    $code = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'submodule', 'update', '--init', '--recursive') `
                            -Log (Join-Path $LogDir 'submodules.log')
    if ($code -ne 0) {
        Write-Note 'a submodule update failed; some vendored trees may be empty. See logs\submodules.log'
    }

    Write-Good "clone verified at $head"
    return @{ status = 'ok'; evidence = $head }
}

function Invoke-OverlayApply {
    <#
    .SYNOPSIS
        Run the overlay engine in apply mode so the added files land in the clone.
    .DESCRIPTION
        This has to happen here rather than at configure time. The patched CMakeLists runs
        `include (BuildOverlay)`, and CMake resolves that against the clone's cmake/
        directory before anything else executes - but cmake/BuildOverlay.cmake is itself an
        overlay added file, so waiting for the configure-time hook to place it is circular:
        the hook cannot run because it is not there yet. The first full run on this machine
        reached configure and died exactly there.

        Applying early also means a rule that no longer matches is reported in seconds, in
        the overlay step, instead of after a dependency build that takes hours. The engine is
        idempotent (rules are decided by content hash, files by checksum), so the configure
        time hook that runs later simply finds everything clean.
    #>
    param(
        [string] $CloneDir,
        [string] $Dest,
        [string] $PythonExe
    )
    $manifest = Join-Path $Dest 'overlay.json'
    if (-not (Test-Path -LiteralPath $manifest)) {
        throw "no overlay manifest at $manifest; cannot stage the overlay's own added files."
    }
    if (-not $PythonExe) {
        throw 'python is unavailable, so the overlay engine cannot run.'
    }
    $code = Invoke-Captured -File $PythonExe -CmdArgs @(
        (Join-Path $RepoRoot 'tools\apply-overlay.py'),
        '--root', $CloneDir, '--overlay', $manifest, '--mode', 'apply'
    ) -Log (Join-Path $LogDir 'overlay-apply.log') -Quiet
    if ($code -ne 0) {
        throw "the overlay engine reported problems (exit $code); see $LogDir\overlay-apply.log"
    }

    # Asserting presence, not just a zero exit: a manifest entry whose staged file is missing
    # makes the engine print a warning and still succeed, which would leave the tree looking
    # overlaid while the build system silently lacks the hook it includes.
    # Asserted, not assumed. The bridge script was missing from the overlay for a whole run
    # because it was untracked in the development checkout: the patched CMakeLists invokes it as
    # a custom target, and the failure surfaced as a ninja error about a missing -File argument
    # long after configure succeeded. Listing it here turns that into an overlay-step failure.
    $required = @('cmake\BuildOverlay.cmake',
                  'ext\zita-resampler\vec4alloc.h',
                  'scripts\build_plugin_bridge.ps1')
    $missing = @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $CloneDir $_)) })
    if ($missing.Count) {
        throw ("the overlay reported success but these files it declares are missing from the clone: " +
               ($missing -join ', '))
    }
    Write-Good 'overlay added files staged in the clone (configure hook present)'
}

function Step-Overlay {
    Write-Head 'overlay: source patch, third-party rules, profiles'

    if ($DryRun) {
        # Checked before anything is written, not after: the banner states that a dry run writes
        # nothing, and this stage previously staged the overlay tree and created directories before
        # reaching its own dry-run branch, leaving a full work tree behind on a machine that had just
        # been cleaned.
        Write-Info "DRY RUN: would apply the source overlay into $CloneDir (see the fingerprinted inputs below)"
        Write-Info ("DRY RUN: inputs: patch " + (Split-Path -Leaf $PatchFile) +
                    ' sha256 ' + (Get-Sha256 $PatchFile).Substring(0, 12) + ', manifest ' +
                    (Split-Path -Leaf $Manifest) + ' sha256 ' + (Get-Sha256 $Manifest).Substring(0, 12))
        return @{ status = 'ok'; evidence = 'dry-run' }
    }
    # Resolve here as well as in preflight: -Only overlay must work on its own.
    # Get-Variable rather than a bare test, because StrictMode refuses to read a name
    # that has not been assigned yet.
    if (-not (Get-Variable -Name python -ErrorAction SilentlyContinue)) { $python = $null }
    if (-not $python) {
        foreach ($c in 'python', 'py') {
            if (Test-Cmd $c) { $python = $c; break }
        }
    }
    if (-not $python) { throw 'python is required to check the overlay rules; install Python 3.' }
    foreach ($f in @($PatchFile, $Manifest)) {
        if (-not (Test-Path -LiteralPath $f)) { throw "overlay input missing: $f" }
    }

    # The patched CMake applies overlay.json itself at configure time, so the manifest is
    # staged where it looks for it and the same rules are also checked here. Doing both is
    # deliberate: an early, loud report beats discovering a conflict after an hour of build.
    $dest = Join-Path $CloneDir 'build-overlays\windows-arm64'
    if (-not (Test-Path -LiteralPath $dest)) {
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
    }
      Copy-Item -LiteralPath $Manifest -Destination (Join-Path $dest 'overlay.json') -Force
      # The engine resolves added files as <overlay dir>/files/<path>, which is also the layout
      # the fork's own hook expects. Copying the *contents* of the staged directory here would
      # drop that 'files' level, and the engine only prints a warning per missing file and still
      # exits 0 - so the tree looks overlaid while cmake/BuildOverlay.cmake was never placed.
      # Copy the directory itself, then assert the result below.
      if (Test-Path -LiteralPath $StagedFiles) {
          $filesDest = Join-Path $dest 'files'
          if (-not (Test-Path -LiteralPath $filesDest)) {
              New-Item -ItemType Directory -Force -Path $filesDest | Out-Null
          }
          Copy-Item -Path (Join-Path $StagedFiles '*') -Destination $filesDest -Recurse -Force
      }

    # The profile lives outside the patch so its measured justification stays editable here.
    $profileDest = Join-Path $CloneDir 'conan\profiles'
    if (-not (Test-Path -LiteralPath $profileDest)) {
        New-Item -ItemType Directory -Force -Path $profileDest | Out-Null
    }
    $srcProfiles = Join-Path $StagedFiles 'conan\profiles'
    if (Test-Path -LiteralPath $srcProfiles) {
        Copy-Item -Path (Join-Path $srcProfiles '*') -Destination $profileDest -Force
        Write-Info ("staged {0} Conan profile(s)" -f @(Get-ChildItem -LiteralPath $srcProfiles -File).Count)
    }

    $appliedMarker = Join-Path $WorkRoot 'overlay-applied'
    if ((Test-Path -LiteralPath $appliedMarker) -and (-not $Fresh)) {
        $prev = Get-Content -LiteralPath $appliedMarker -Raw
        if ($prev.Trim() -eq (Get-Sha256 $PatchFile)) {
            # The marker only says the patch hash matched when it was written. A marker carried
            # or copied to a different checkout - or left behind after the clone was recreated
            # - describes a tree this run never touched, so it is evidence of nothing. Verify a
            # file that only the patch creates before believing it; otherwise fall through and
            # apply, which is idempotent either way.
            $witness = Join-Path $CloneDir 'src\plugins\bridged_plugin.cpp'
            if (Test-Path -LiteralPath $witness) {
                Write-Good 'source overlay already applied (patch hash and a patched file both present)'
                Invoke-OverlayApply -CloneDir $CloneDir -Dest $dest -PythonExe $python
                return @{ status = 'ok'; evidence = 'cached' }
            }
            Write-Info 'the marker claims the overlay is applied but no file it adds is present; re-applying'
        }
        Write-Info 'the patch changed; re-applying onto a clean tree.'
          # reset/clean print progress to stderr on a normal run; with Stop that would throw.
          Invoke-NativeText -File 'git' -CmdArgs @('-C', $CloneDir, 'reset', '--hard', $Pin) | Out-Null
          Invoke-NativeText -File 'git' -CmdArgs @('-C', $CloneDir, 'clean', '-fd') | Out-Null
    }

    if ($DryRun) {
        Write-Info "would run: git apply --check then git apply $PatchFile"
    } else {
        $code = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'apply', '--check', '-p1', $PatchFile) `
                                -Log (Join-Path $LogDir 'overlay-check.log')
        if ($code -ne 0) {
            # A tree that already carries the overlay is not a failure: it is the state this
            # step produces. Without this check, losing the marker file (or editing it by
            # hand) turned an intact, correctly patched tree into an error, because git
            # reports 'already exists in working directory' for every added file. Testing
            # whether the patch reverses cleanly distinguishes the two cases honestly.
            $rev = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'apply', '--reverse', '--check', '-p1', $PatchFile) `
                                   -Log (Join-Path $LogDir 'overlay-check.log') -Quiet
            if ($rev -eq 0) {
                Set-Content -LiteralPath $appliedMarker -Value (Get-Sha256 $PatchFile) -Encoding ASCII
                Write-Good 'source overlay already present in the tree (it reverses cleanly); nothing to do'
                Invoke-OverlayApply -CloneDir $CloneDir -Dest $dest -PythonExe $python
                $changed = (& git -C $CloneDir status --porcelain | Measure-Object).Count
                return @{ status = 'ok'; evidence = "$changed paths" }
            }
            throw ('the source overlay neither applies nor is already present. Check that the pin still matches ' +
                   "$DefaultPin, and see $LogDir\overlay-check.log; 'git -C $CloneDir status' shows the current tree.")
        }
        $code = Invoke-Captured -File 'git' -CmdArgs @('-C', $CloneDir, 'apply', '-p1', $PatchFile) `
                                -Log (Join-Path $LogDir 'overlay-apply.log')
        if ($code -ne 0) { throw 'git apply failed; see logs\overlay-apply.log' }
        Set-Content -LiteralPath $appliedMarker -Value (Get-Sha256 $PatchFile) -Encoding ASCII

        Invoke-OverlayApply -CloneDir $CloneDir -Dest $dest -PythonExe $python
    }

    $changed = (& git -C $CloneDir status --porcelain | Measure-Object).Count
    Write-Good "source overlay applied; $changed paths now differ from the pristine commit"
    return @{ status = 'ok'; evidence = "$changed paths" }
}

function Step-Asio {
    Write-Head "ASIO SDK ($AsioVersion)"

    if ($DryRun) {
        # Guarded before any directory is created or archive extracted: the stage otherwise made
        # $WorkRoot\asio-sdk during a dry run.
        Write-Info "DRY RUN: would locate or fetch the ASIO SDK ($AsioVersion); nothing will be written"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    # Order of search: an explicit path, the environment, then a few conventional
    # locations. Reusing an existing SDK is preferred over downloading, because the vendor
    # distribution requires accepting a licence and may not be fetchable headlessly at all.
    $candidates = @()
    if ($AsioSdk) { $candidates += $AsioSdk }
    if ($env:ASIO_SDK_DIR) { $candidates += $env:ASIO_SDK_DIR }
    $candidates += @(
        'C:\ASIOSDK\2.3.5',
        (Join-Path $env:USERPROFILE 'Downloads\AsioSdk235'),
        (Join-Path $WorkRoot 'asio-sdk')
    )

    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'common\asiosys.h'))) {
            $env:WOA_ASIO_DIR = $c
            Write-Good "using an existing SDK: $c"
            return @{ status = 'ok'; evidence = $c }
        }
        if ($c -and ($c -match '\.zip$') -and (Test-Path -LiteralPath $c)) {
        $nested = ''   # referenced below; StrictMode rejects an unset variable
            Write-Info "extracting $c"
            if (-not (Test-Path -LiteralPath (Join-Path $AsioDir 'common\asiosys.h'))) {
                if (-not (Test-Path -LiteralPath $AsioDir)) {
                    New-Item -ItemType Directory -Force -Path $AsioDir | Out-Null
                }
                Expand-Archive -LiteralPath $c -DestinationPath $AsioDir -Force
                # Zips often wrap the payload in one folder; look for the real root.
                if (-not (Test-Path -LiteralPath (Join-Path $AsioDir 'common\asiosys.h'))) {
                    $inner = Get-ChildItem -LiteralPath $AsioDir -Directory |
                             Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'common\asiosys.h') } |
                             Select-Object -First 1
                    if ($inner) { $nested = $inner.FullName }
                }
            }
            $root = $AsioDir
            if (-not (Test-Path -LiteralPath (Join-Path $root 'common\asiosys.h'))) {
                if ($nested -and (Test-Path -LiteralPath $nested)) { $root = $nested }
                else {
                    $inner = Get-ChildItem -LiteralPath $AsioDir -Directory -Recurse -Depth 2 |
                             Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'common\asiosys.h') } |
                             Select-Object -First 1
                    if ($inner) { $root = $inner.FullName }
                }
            }
            if (Test-Path -LiteralPath (Join-Path $root 'common\asiosys.h')) {
                $env:WOA_ASIO_DIR = $root
                Write-Good "extracted SDK: $root"
                return @{ status = 'ok'; evidence = $root }
            }
            Write-Note "the archive did not contain common\asiosys.h; not treated as an ASIO SDK."
        }
    }

    if ($Check) {
        Write-Note 'no ASIO SDK found locally. The audio backend falls back to JUCE headers, which limits ASIO device support.'
        return @{ status = 'ok'; evidence = 'absent' }
    }

    if (-not $AcceptAsioLicense) {
        Write-Info 'The ASIO SDK is distributed by Steinberg under its own licence, which must'
        Write-Info 'be accepted before downloading it. This script will not accept it for you.'
        Write-Info ''
        Write-Info "  licence and page : $AsioLicencePage"
        Write-Info "  download page    : $AsioPage"
        Write-Info ''
        Write-Info 'Either place an existing SDK under one of the searched paths, download it'
        Write-Info 'yourself and pass -AsioSdk <path>, or re-run with -AcceptAsioLicense.'
        Write-Note 'ASIO SDK not obtained; continuing without an external SDK.'
        return @{ status = 'ok'; evidence = 'declined' }
    }

    if (-not (Test-Path -LiteralPath $AsioDir)) {
        New-Item -ItemType Directory -Force -Path $AsioDir | Out-Null
    }
    $zip = Join-Path $AsioDir 'AsioSdk.zip'
    $downloaded = $false
    foreach ($url in $AsioCandidates) {
        Write-Info "trying $url"
        # curl.exe rather than Invoke-WebRequest: PowerShell 5.1's cmdlet has failed on this
        # vendor's CDN where curl succeeds, and curl is present on current Windows.
        $code = Invoke-Captured -File 'curl.exe' -CmdArgs @('-fL', '--retry', '2', '--connect-timeout', '20',
                                                         '-o', $zip, $url) `
                                -Log (Join-Path $LogDir 'asio-download.log') -Quiet
        if ($code -eq 0 -and (Test-Path -LiteralPath $zip) -and ((Get-Item $zip).Length -gt 10000)) {
            $downloaded = $true
            break
        }
    }
    if (-not $downloaded) {
        Write-Bad "the SDK could not be fetched automatically from either candidate URL."
        Write-Info "Download it from $AsioPage and re-run with -AsioSdk <path or zip>."
        Write-Info "Vendor URLS move; this is not a licence to skip the check, so the build stops here"
        Write-Info 'rather than continuing with a partial audio backend.'
        throw 'ASIO SDK unavailable'
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $expand = Join-Path $AsioDir 'extracted'
    if (Test-Path -LiteralPath $expand) { Remove-Item -LiteralPath $expand -Recurse -Force }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $expand)

    $root = $expand
    if (-not (Test-Path -LiteralPath (Join-Path $root 'common\asiosys.h'))) {
        $inner = Get-ChildItem -LiteralPath $expand -Directory -Recurse -Depth 3 |
                 Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'common\asiosys.h') } |
                 Select-Object -First 1
        if ($inner) { $root = $inner.FullName }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $root 'common\asiosys.h'))) {
        throw 'the downloaded archive does not look like the ASIO SDK (no common\asiosys.h)'
    }
    $env:WOA_ASIO_DIR = $root
    Write-Good "ASIO SDK ready: $root"
    return @{ status = 'ok'; evidence = $root }
}

function Get-ArchFromProbe {
    <#
    .SYNOPSIS
        Compile and run the ISA probe, then read the baseline it supports.
    .RETURNS
        A string such as 'armv8.6', or 'armv8.0' when nothing better is evidenced.
    #>
    $src = Join-Path $RepoRoot 'tools\probe-isa.c'
    if (-not (Test-Path -LiteralPath $src)) {
        Write-Note 'probe-isa.c is missing; using the portable baseline.'
        return 'armv8.0'
    }
    $dir = Join-Path $WorkRoot 'probe'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $exe = Join-Path $dir 'probe-isa.exe'
    Push-Location -LiteralPath $dir
    try {
        $code = Invoke-Captured -File 'cl.exe' -CmdArgs @(
            '/nologo','/O1','/W3','/D_CRT_SECURE_NO_WARNINGS', $src, '/Fe:probe-isa.exe'
        ) -Log (Join-Path $LogDir 'probe-isa-build.log') -Quiet
        if ($code -ne 0 -or -not (Test-Path -LiteralPath $exe)) {
            Write-Note 'the ISA probe did not build; falling back to the portable baseline.'
            return 'armv8.0'
        }
    } finally {
        Pop-Location
    }

    $out = & cmd.exe /c "`"$exe`" 2>&1"
    $out | Set-Content -LiteralPath (Join-Path $LogDir 'probe-isa.log') -Encoding UTF8
    $line = $out | Where-Object { $_ -match '^ISA_LEVEL=' } | Select-Object -First 1
    if (-not $line) {
        Write-Note 'the probe produced no ISA_LEVEL line; falling back to the portable baseline.'
        return 'armv8.0'
    }
    $level = ($line -split '=', 2)[1].Trim()

    foreach ($l in $out) {
        if ($l -match '^(ISA_|  )') { Write-Info $l.TrimEnd() }
    }
    if ($level -notmatch '^armv(8|9)\.\d$') {
        Write-Note "probe returned an unexpected level '$level'; using armv8.0."
        return 'armv8.0'
    }
    Write-Good "measured ISA baseline: $level"
    return $level
}

function Write-DerivedProfile([string] $Level) {
    <#
    .DESCRIPTION
        Produce the profile the build will use, from the shipped template with the measured
        baseline substituted. Writing it into the clone rather than editing the template
        keeps the repository's file as the reviewed source of truth and makes the machine
        specific value visible in one place.
    #>
    $template = Join-Path $StagedFiles 'conan\profiles\msvc_arm64_native'
    if (-not (Test-Path -LiteralPath $template)) {
        throw "profile template missing: $template"
    }
    $text = Get-Content -LiteralPath $template -Raw

    $token = 'armv8.0'
    if ($Level -match '^armv(8|9)\.(\d)$') {
        $token = "armv$($Matches[1]).$($Matches[2])"
    }

    # LSE is kept explicit at the 8.0 baseline; at higher levels the compiler already
    # assumes atomics, and the option is harmless but recorded for clarity.
    $archFlag = "/arch:$token"
    $before = $text
    $text = $text -replace '/arch:armv8\.6', $archFlag
    $text = $text -replace 'This profile produces a binary for THIS MACHINE',
                           "This profile was generated by tools/build.ps1 with the measured baseline $token"

    if ($before -eq $text) {
        Write-Note 'the profile template contains no /arch token; the measured level was not applied.'
    }

    $destDir = Join-Path $CloneDir 'conan\profiles'
    if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
    $profileName = 'msvc_arm64_woa'
    Set-Content -LiteralPath (Join-Path $destDir $profileName) -Value $text -Encoding UTF8

    # Copy the remaining profiles so the build/profile set is complete in the clone.
    foreach ($p in (Get-ChildItem -LiteralPath (Join-Path $StagedFiles 'conan\profiles') -File)) {
        Copy-Item -LiteralPath $p.FullName -Destination (Join-Path $destDir $p.Name) -Force
    }
    return $profileName
}

function Step-Deps {
    Write-Head "dependencies: Conan ($Target)"

    if ($DryRun) {
        # Before any side effect: this stage otherwise creates the working directories, probes which
        # cache root is writable (which writes into it), and may bootstrap a virtualenv - all of it
        # contradicting the promise that a dry run writes nothing.
        Write-Info "DRY RUN: would resolve dependencies with Conan into $BuildDir"
        Write-Info "DRY RUN: would use CONAN_HOME=$ConanHome and CPM_SOURCE_CACHE=$CpmCache"
        Write-Info 'DRY RUN: no probe, no virtualenv, no download'
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    # An environment the caller already has wins, and it is checked here as well as in
    # preflight because a resumed run can skip preflight entirely. This also matters on a
    # machine where a confined interpreter is not allowed outside its working directory:
    # upstream's global.conf puts Conan's package storage at a short path on the system
    # drive (to stay under MAX_PATH), so a virtualenv living inside the build tree cannot
    # always reach it, and pointing WOA_VENV at an environment elsewhere fixes that.
    if ((-not (Test-Cmd 'conan')) -and $env:WOA_VENV) {
        $outerScripts = Join-Path $env:WOA_VENV 'Scripts'
        if (Test-Path -LiteralPath (Join-Path $outerScripts 'conan.exe')) {
            $env:Path = $outerScripts + ';' + $env:Path
            Write-Info "using the existing environment at $outerScripts"
            $script:NeedConanBootstrap = $false
        }
    }

    # Bootstrap the toolchain from the clone when it is not already installed. The
    # requirements file is upstream's own and pins the Conan version, so this installs what
    # this tree was built against rather than whatever is newest on PyPI.
    if ($script:NeedConanBootstrap -or -not (Test-Cmd 'conan')) {
        $venvDir = if ($env:WOA_VENV) { $env:WOA_VENV } else { Join-Path $CloneDir 'venv' }
        $venvPy  = Join-Path $venvDir 'Scripts\python.exe'
        if (-not (Test-Path -LiteralPath $venvPy)) {
            $py = if (Test-Cmd 'python') { 'python' } else { 'py' }
            Write-Info "creating a virtualenv at $venvDir"
            if ($DryRun) {
                Write-Info 'dry-run: would create the virtualenv and install requirements.txt'
            } else {
                $code = Invoke-Captured -File $py -CmdArgs @('-m','venv', $venvDir) `
                                        -Log (Join-Path $LogDir 'venv.log')
                if ($code -ne 0) {
                    throw "could not create the virtualenv (exit $code). See $LogDir\venv.log"
                }
            }
        }
        if (-not $DryRun) {
            $req = Join-Path $CloneDir 'requirements.txt'
            if (-not (Test-Path -LiteralPath $req)) {
                throw "expected $req in the clone; the pinned commit may have moved it."
            }
            # Only what compiling needs. requirements.txt is upstream's combined development
            # environment: Sphinx, boto3, reuse, pytest and cryptography among ~85 packages, and
            # the recipe itself imports nothing but conan.* and the standard library. Installing
            # all of it broke the first full run on this machine, because on this very new ARM64
            # Python there is no cryptography wheel yet, so pip tried to build it from source,
            # which needs Rust, which then failed inside cargo for reasons that had nothing to do
            # with Zrythm. A build driver should not depend on the docs toolchain.
            $pins = @(Select-String -Path $req -Pattern '^conan==' |
                      ForEach-Object { ($_.Line -replace '\s+#.*$', '').Trim() } |
                      Where-Object { $_ })
            if (-not $pins.Count) {
                Write-Note "no conan pin found in $req; falling back to the latest Conan 2.x."
                $pins = @('conan<3')
            }
            Write-Info ("installing {0} into the virtualenv" -f ($pins -join ', '))
            $code = Invoke-Captured -File $venvPy `
                                    -CmdArgs (@('-m','pip','install','--disable-pip-version-check') + $pins) `
                                    -Log (Join-Path $LogDir 'pip.log') -WorkingDir $CloneDir
            if ($code -ne 0) {
                throw "pip install failed (exit $code). See $LogDir\pip.log"
            }
            $env:Path = (Join-Path $venvDir 'Scripts') + ';' + $env:Path
            $script:NeedConanBootstrap = $false
            Write-Good "conan bootstrapped into $venvDir"
        }
    }

    # Choose the cache with the interpreter that will write it. Doing this here rather than in
    # preflight is deliberate: the virtualenv python is what runs Conan, and its permissions are
    # not the same as the system python's.
    if (-not $DryRun) {
        # The interpreter that matters is the one Conan runs under, so resolve it from the
        # conan.exe that will actually be used rather than from wherever a python happens to be.
        $conanCmd = Get-Command 'conan.exe' -ErrorAction SilentlyContinue
        $probePy = $null
        if ($conanCmd) {
            $sibling = Join-Path (Split-Path -Parent $conanCmd.Source) 'python.exe'
            if (Test-Path -LiteralPath $sibling) { $probePy = $sibling }
        }
        if (-not $probePy) {
            $venvPy2 = Join-Path $CloneDir 'venv\Scripts\python.exe'
            $probePy = if (Test-Path -LiteralPath $venvPy2) { $venvPy2 }
                       elseif (Test-Cmd 'python') { (Get-Command python).Source }
                       elseif (Test-Cmd 'py') { (Get-Command py).Source }
                       else { $null }
        }
        if ($probePy) {
            # Captured before the probe runs. Select-WritableCacheRoot creates directories as part of
            # testing them, so once it returns it is too late to tell a cache root this run made from
            # one that was already on the machine - and cleanup must be able to make that
            # distinction to honour "remove what this run created".
            $rootWasThere = Test-Path -LiteralPath $CacheRoot
            $chosen = Select-WritableCacheRoot -PythonExe $probePy
            $script:CacheRoot = $chosen
            $script:ConanHome = Join-Path $chosen 'conan2'
            $script:CpmCache  = Join-Path $chosen 'cpm'
            $env:CONAN_HOME = $script:ConanHome
            $env:CPM_SOURCE_CACHE = $script:CpmCache
            $script:CacheRootPreexisted = ($rootWasThere -or ($chosen -ne $CacheRoot))
            $CacheRoot = $chosen
        } else {
            Write-Note 'no interpreter found to verify the cache location; continuing with the default'
        }
    }

    if (-not (Test-Path -LiteralPath $BuildDir)) {
        Write-Info 'no previous dependency graph found; this run will build what is missing.'
    }

    $shim = Install-EcoShim
    $profile = if ($Target -eq 'portable') { $PortableProfiles.h } else { Write-DerivedProfile (Get-ArchFromProbe) }

    # Register the clone's Conan configuration with the home before using it. Conan resolves
    # profile names against CONAN_HOME/profiles, not against the repository, so copying the
    # profile files into the tree is not enough - and settings_user.yml, which carries the
    # compiler.march value the native profiles set, only reaches Conan through this command.
    # This mirrors what upstream's own CI and README do (`conan config install conan`).
    if (-not $DryRun) {
        $cfgSrc = Join-Path $CloneDir 'conan'
        if (-not (Test-Path -LiteralPath $cfgSrc)) {
            throw "expected $cfgSrc in the clone; cannot register the Conan profiles."
        }
        $code = Invoke-Captured -File 'conan.exe' -CmdArgs @('config', 'install', $cfgSrc) `
                                -Log (Join-Path $LogDir 'conan-config.log') -WorkingDir $CloneDir
        if ($code -ne 0) {
            throw "conan config install failed (exit $code). See $LogDir\conan-config.log"
        }
        # Verify by name rather than assuming the copy worked: a silently missing profile turns
        # into "Profile not found" deep inside a dependency build.
        $known = Invoke-NativeText -File 'conan.exe' -CmdArgs @('profile', 'list')
        if ($known.code -ne 0) {
            Write-Note 'conan profile list failed; the profiles will be exercised by the install itself.'
        } else {
            # Tolerant of surrounding whitespace and of the heading line the command prints.
            $joined = ($known.lines) -join "`n"
            foreach ($needed in @($profile, $PortableProfiles.b)) {
                if ($joined -notmatch "(?m)^\s*$([regex]::Escape($needed))\s*$") {
                    throw ("profile '$needed' is not registered after conan config install; " +
                           "check $LogDir\conan-config.log")
                }
            }
        }
        Write-Good "conan profiles registered in $env:CONAN_HOME"

        # Record what this run creates or populates OUTSIDE the work directory. Upstream's
        # global.conf puts Conan's package storage at a short path on the system drive, so a build
        # can leave tens of gigabytes in C:\conan_<hash> that no stage could previously see:
        # -Purge removed the cache root and missed the storage directory entirely, and the resulting
        # disk pressure is what forced a manual deletion that broke a configured build tree. The
        # ledger also survives the case where Conan is no longer reachable when cleanup runs.
        $storage = ''
        $shown = Invoke-NativeText -File 'conan.exe' -CmdArgs @('config', 'show', 'core.cache:storage_path')
        foreach ($line in $shown.lines) {
            if ($line -match 'core\.cache:storage_path:\s*(\S+)') { $storage = $Matches[1].Replace('/', '\'); break }
        }
        $storageWasThere = $false
        if ($storage) {
            $storageWasThere = Test-Path -LiteralPath $storage
            Write-Info ("conan package storage: $storage" +
                        $(if ($storageWasThere) { ' (already present)' } else { ' (created by this run)' }))
        }
        $ledger = [ordered]@{
            work_root             = $WorkRoot
            cache_root            = $script:CacheRoot
            cache_root_preexisted = [bool]$script:CacheRootPreexisted
            conan_home            = $script:ConanHome
            cpm_cache             = $script:CpmCache
            storage_path          = $storage
            storage_preexisted    = [bool]$storageWasThere
        }
        $ledger | ConvertTo-Json -Depth 3 |
            Set-Content -LiteralPath (Join-Path $WorkRoot 'run-paths.json') -Encoding ASCII

        # Register the vendored recipe index as a remote. Qt 6.12 and several other recipes the
        # build needs are not on conancenter in the form this project uses; upstream keeps them
        # in the ext/conan-center-index submodule and its CI and README both do exactly this.
        # Without it the graph computation dies with "Package 'qt/6.12.0' not resolved", which
        # reads like a network problem but is a missing remote.
        #
        # Remove-then-add rather than add-if-absent: Conan stores the remote URL as an absolute
        # path at the time it is added, so a checkout that moved (or a different clone of the
        # same repo) would otherwise keep pointing at the old location.
        $indexDir = Join-Path $CloneDir 'ext\conan-center-index'
        if (-not (Test-Path -LiteralPath (Join-Path $indexDir 'recipes'))) {
            throw "the recipe index is missing at $indexDir; the clone step initialises submodules, so re-run -Only clone if this persists."
        }
        $existingRemotes = Invoke-NativeText -File 'conan.exe' -CmdArgs @('remote', 'list')
        if (($existingRemotes.lines) -match 'conan-local-index') {
            Invoke-NativeText -File 'conan.exe' -CmdArgs @('remote', 'remove', 'conan-local-index') | Out-Null
        }
        $code = Invoke-Captured -File 'conan.exe' -CmdArgs @('remote', 'add', 'conan-local-index', ($indexDir -replace '\\','/')) `
                                -Log (Join-Path $LogDir 'conan-remote.log') -WorkingDir $CloneDir
        if ($code -ne 0) {
            throw "could not register the recipe index as a Conan remote; see $LogDir\conan-remote.log"
        }
        Write-Good 'vendored recipe index registered as conan-local-index'
    }

    if ($DryRun) {
        Write-Info "would run: conan install . -pr:h $profile -pr:b $($PortableProfiles.b) --build=missing --lockfile=conan.lock"
        return @{ status = 'ok'; evidence = "dry-run:$profile" }
    }

    $prevPath = $env:Path
    if ($shim) { $env:Path = $ShimDir + ';' + $env:Path }
    try {
        # Work on a copy of the release lockfile rather than the tracked one: Conan updates a
        # lockfile in place, and mutating the checkout would make the tree look dirty and make
        # the overlay step's idea of an applied patch harder to reason about. The copy is kept
        # in the work directory, so a later run reuses the revisions actually resolved here.
        $lockWork = Join-Path $WorkRoot 'conan.lock'
        $lockSrc = Join-Path $CloneDir 'conan.lock'
        if (-not (Test-Path -LiteralPath $lockWork)) {
            if (-not (Test-Path -LiteralPath $lockSrc)) {
                throw "no conan.lock in the clone; the pinned commit may have removed it."
            }
            Copy-Item -LiteralPath $lockSrc -Destination $lockWork -Force
            Write-Info "using a working copy of the release lockfile: $lockWork"
        } else {
            Write-Info "reusing the resolved lockfile from a previous run: $lockWork"
        }

        $code = Invoke-Captured -File 'conan.exe' -CmdArgs @(
            'install', '.', '-pr:h', $profile, '-pr:b', $PortableProfiles.b,
            '--build=missing', "--lockfile=$lockWork", "--lockfile-out=$lockWork"
        ) -Log (Join-Path $LogDir 'deps.log') -WorkingDir $CloneDir

        if ($code -ne 0) {
            # A specific, verified failure gets a specific recovery.
            #
            # The lockfile committed at release time pins recipe revisions that no remote can
            # serve to a pristine clone: measured here against the pinned commit,
            # qt/6.12.0#59bac82a... is absent from conancenter, and a local recipes index cannot
            # reproduce historical revisions at all (Conan says so in the warning). A developer
            # machine whose cache predates the index moving never notices.
            #
            # --lockfile-partial was tried first and does not help: it tolerates absent nodes but
            # still honours a pinned revision. The recovery that works is to drop the unsatisfiable
            # pin from the working lock so Conan resolves that recipe from what is published now,
            # leaving every other pin intact. Conan reports one offending reference per run, so
            # this loops. Each dropped reference is stated aloud, and the resulting lock is kept in
            # the work directory, so the build stays reproducible and the deviation is auditable.
            $dropped = @()
            # Each round only costs a graph computation, no compilation, so the cap is generous.
            # Release-time locks can be stale for several recipes at once; the guard below is what
            # stops a pointless loop, by refusing to retry a reference it already removed.
            $alreadyDropped = @{}
            for ($round = 1; $round -le 60; $round++) {
                if ($code -eq 0) { break }
                $logText = if (Test-Path -LiteralPath (Join-Path $LogDir 'deps.log')) {
                    Get-Content -LiteralPath (Join-Path $LogDir 'deps.log') -Raw
                } else { '' }
                # Note the character class: a reference contains a slash (qt/6.12.0), so a class
                # that excludes it silently matches nothing and the recovery never runs.
                $stale = @([regex]::Matches($logText, "Unable to find '([^ ']+)#") |
                           ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
                if (-not $stale.Count) { break }   # some other failure; let the caller report it
                # If the only complaints are about references already removed from the lock, the
                # recovery is not making progress and repeating it cannot help.
                $fresh = @($stale | Where-Object { -not $alreadyDropped.ContainsKey($_) })
                if (-not $fresh.Count) {
                    Write-Note ("recovery stopped: the lockfile no longer pins these, yet they are " +
                                'still reported: ' + ($stale -join ', '))
                    break
                }
                foreach ($s in $fresh) {
                    Write-Note ("re-pinning $s by version only: the release revision is served by " +
                                'neither remote, but the version itself must not drift')
                    $rc = Invoke-Captured -File 'conan.exe' -CmdArgs @(
                        # --lockfile-out is essential. Without it the command writes its result to
                    # conan.lock in the current directory and leaves the file the install actually
                    # uses untouched; that showed up as a loop that "removed" the same pin eight
                    # times while changing nothing at all.
                    'lock', 'remove', "--lockfile=$lockWork", "--lockfile-out=$lockWork",
                    "--requires=$s"
                    ) -Log (Join-Path $LogDir 'deps-lock-remove.log') -WorkingDir $CloneDir -Quiet
                    if ($rc -ne 0) {
                        Write-Note "conan lock remove failed for $s (exit $rc); giving up on recovery"
                        break
                    }
                    # Re-add the reference so the version cannot drift. Removing the pin alone
                    # lets the range run free: qt/[>=6.12.0] then resolved to 6.12.1 instead of
                    # the 6.12.0 upstream released against.
                    #
                    # Prefer the vendored index's revision over a bare version, because leaving
                    # the revision open lets conancenter win - and conancenter's qt/6.12.0 is a
                    # different recipe from this project's fork of it. Building against that one
                    # configured fine but then failed in ninja on a Qt-side generated file
                    # (src/frontends/gui/.qt/qml_imports/<target>_build.cmake) that the fork's
                    # package produces and conancenter's does not. Two wrong theories (Qt
                    # version drift, then a too-old CMake) were ruled out by measurement before
                    # this one was.
                    $want = $s
                    $idxRev = Get-LocalIndexRevision -Ref $s
                    if ($idxRev) {
                        $want = "$s#$idxRev"
                        Write-Info "  $s pinned to the vendored index revision $idxRev"
                    } else {
                        Write-Note "the vendored index has no revision for $s; pinning by version only"
                    }
                    $ac = Invoke-Captured -File 'conan.exe' -CmdArgs @(
                        'lock', 'add', "--lockfile=$lockWork", "--lockfile-out=$lockWork",
                        "--requires=$want"
                    ) -Log (Join-Path $LogDir 'deps-lock-add.log') -WorkingDir $CloneDir -Quiet
                    if ($ac -ne 0) {
                        Write-Note "conan lock add failed for $s (exit $ac); that version may drift"
                    }
                    $dropped += $s
                    $alreadyDropped[$s] = $true
                }
                $code = Invoke-Captured -File 'conan.exe' -CmdArgs @(
                    'install', '.', '-pr:h', $profile, '-pr:b', $PortableProfiles.b,
                    '--build=missing', "--lockfile=$lockWork", "--lockfile-out=$lockWork",
                    # Partial locking goes *with* the removal, not instead of it. The recipe asks
                    # for a range (qt/[>=6.12.0]), and once the pinned node is deleted a strict lock
                    # rejects any requirement it does not already list - removing the stale revision
                    # alone produced "Requirement 'qt/[>=6.12.0]' not in lockfile 'requires'".
                    # Partial mode keeps every remaining pin and lets only the freed requirement
                    # resolve from what the remotes publish now.
                    '--lockfile-partial'
                ) -Log (Join-Path $LogDir 'deps.log') -WorkingDir $CloneDir
            }
            if ($dropped.Count) {
                $unique = @($dropped | Select-Object -Unique)
                Write-Info ("working lockfile freed of $($unique.Count) stale recipe pin(s): " + ($unique -join ', '))
                $unique | Set-Content -LiteralPath (Join-Path $WorkRoot 'stale-pins-dropped.txt') -Encoding ASCII
            }
        }

        # Transient source-download failures get their own retry. Fetching dozens of tarballs in
        # parallel intermittently trips GitHub's CDN; the error reads like a hard failure, but
        # Conan keeps everything it already downloaded, so re-running resumes instead of starting
        # over. Only that specific error is retried, and a limit stops a real outage from turning
        # into a long hang.
        $netRetry = 0
        while ($code -ne 0 -and $netRetry -lt 4) {
            $lt = if (Test-Path -LiteralPath (Join-Path $LogDir 'deps.log')) {
                Get-Content -LiteralPath (Join-Path $LogDir 'deps.log') -Raw
            } else { '' }
            if ($lt -notmatch 'Error downloading file') { break }
            $netRetry++
            Write-Note "a source download stalled; retrying ($netRetry of 4) - already-fetched sources are reused"
            Start-Sleep -Seconds 20
            $code = Invoke-Captured -File 'conan.exe' -CmdArgs @(
                'install', '.', '-pr:h', $profile, '-pr:b', $PortableProfiles.b,
                '--build=missing', "--lockfile=$lockWork", "--lockfile-out=$lockWork",
                '--lockfile-partial'
            ) -Log (Join-Path $LogDir 'deps.log') -WorkingDir $CloneDir
        }
    } finally {
        $env:Path = $prevPath
    }
    if ($code -ne 0) {
        throw "conan install failed (exit $code). See $LogDir\deps.log and $LogDir\deps-retry.log; the tail usually names the recipe."
    }

    $toolchain = Join-Path $BuildDir 'generators\conan_toolchain.cmake'
    if (-not (Test-Path -LiteralPath $toolchain)) {
        throw "expected $toolchain was not generated; the layout may differ from what this script assumes."
    }
    Write-Good 'dependency graph resolved; toolchain file generated'
    return @{ status = 'ok'; evidence = $profile }
}

function Step-Build {
    Write-Head 'build: configure, compile, then verify the flags that were used'

    # Resolved here as well as in preflight, because a resumed run can skip preflight and PATH
    # order is not a guarantee that the first cmake found is one this tree can configure with.
    $cm = if ($script:CMakeExe) { $script:CMakeExe } else { Get-CMakeExe }
    if (-not $cm) { throw 'no CMake 4.3 or newer found; set WOA_CMAKE to name one.' }

    $profile = if ($Target -eq 'portable') { $PortableProfiles.h } else { 'msvc_arm64_woa' }
    if ($Jobs -le 0) { $Jobs = [Environment]::ProcessorCount }

  $configureArgs = @(
    '--preset', 'conan-release',
    "-DZRYTHM_ARM64_SYSTEM_NAME=$(if ($Target -eq 'native') { 'win-arm64-native' } else { 'win-arm64' })"
  )
  # Tell the configure-time hook where the manifest and engine are. The overlay step also
  # mirrors them into the clone, so the hook would find them without this; passing them
  # explicitly means the repository's own copies are the source of truth and a missing or
  # stale mirror cannot quietly change what gets verified.
  $configureArgs += "-DZRYTHM_BUILD_OVERLAY_MANIFEST=$($Manifest -replace '\\','/')"
  $configureArgs += ("-DZRYTHM_BUILD_OVERLAY_ENGINE=" +
    ((Join-Path $RepoRoot 'tools\apply-overlay.py') -replace '\\','/'))
  # WOA_ASIO_DIR is an environment variable, so it is empty in a resumed run that skipped the
  # asio step; the journal records the directory that step found, which is what lets -Only build
  # still configure against a real SDK instead of quietly falling back to JUCE's bundled headers.
  if (-not $env:WOA_ASIO_DIR) {
      $prior = Read-State
      $ev = $prior['asio']
      if ($ev -and $ev.evidence -and (Test-Path -LiteralPath $ev.evidence)) {
          $env:WOA_ASIO_DIR = $ev.evidence
          Write-Info "ASIO SDK taken from the recorded asio step: $env:WOA_ASIO_DIR"
      }
  }
  if ($env:WOA_ASIO_DIR) {
      # Three variables, not two. ZRYTHM_ASIO_SDK_PATH and ZRYTHM_ASIO_USE_EXTERNAL_SDK decide
      # *which headers* the build reads; they do not turn ASIO on. That is ZRYTHM_WITH_ASIO, an
      # upstream option that defaults to OFF and is the only thing that defines JUCE_ASIO=1 on the
      # juce library (ext/CMakeLists.txt). A build with the first two set and this one off
      # compiles, packages, installs, and has no ASIO device support at all - which is precisely
      # what happened here, and what the installed binary then revealed: it contains the lowercase
      # "asio" of unrelated identifiers but no "ASIO" anywhere.
      #
      # USE_EXTERNAL_SDK is ON rather than AUTO for the usual reason: AUTO prints a status line and
      # quietly falls back to JUCE's bundled headers, while ON asserts the header exists and fails
      # the configure if it does not. A capability this build exists to provide must not be
      # losable without an error.
      $configureArgs += "-DZRYTHM_ASIO_SDK_PATH=$($env:WOA_ASIO_DIR -replace '\\','/')"
      $configureArgs += '-DZRYTHM_ASIO_USE_EXTERNAL_SDK=ON'
      $configureArgs += '-DZRYTHM_WITH_ASIO=ON'
  } else {
      $configureArgs += '-DZRYTHM_ASIO_USE_EXTERNAL_SDK=OFF'
      $configureArgs += '-DZRYTHM_WITH_ASIO=OFF'
      Write-Note 'without an ASIO SDK the audio backend uses JUCE bundled headers; ASIO devices are limited.'
  }

    $shim = Install-EcoShim
    if ($DryRun) {
        Write-Info "would run: cmake $($configureArgs -join ' ')"
        Write-Info "would run: cmake --build conanbuild/Release --config Release --parallel $Jobs"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    $prevPath = $env:Path
    if ($shim) { $env:Path = $ShimDir + ';' + $env:Path }
    try {
        $code = Invoke-Captured -File $cm -CmdArgs $configureArgs `
                                -Log (Join-Path $LogDir 'configure.log') -WorkingDir $CloneDir
        if ($code -ne 0) { throw "cmake configure failed (exit $code). See $LogDir\configure.log" }

        # One documented retry, for one specific first-pass ordering problem.
        #
        # Qt's CMake integration writes src/frontends/gui/.qt/qml_imports/<target>_build.cmake
        # while ninja is re-checking its CONFIGURE_DEPENDS globs, but the qtconf rule that
        # consumes it is already in the dependency graph. ninja validates inputs before it
        # starts, so a clean tree fails with "missing and no known rule to make it"; measured
        # here, the file appears ~40 s after build.ninja is written, i.e. during that same run.
        # A second invocation finds it present and proceeds. This is a retry of a known
        # generator-ordering artefact, not a general "try again and hope": it only triggers on
        # that exact message, only once, and says so.
        $buildLog = Join-Path $LogDir 'build.log'
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $code = Invoke-Captured -File $cm -CmdArgs @(
                '--build', 'conanbuild/Release', '--config', 'Release', '--parallel', "$Jobs"
            ) -Log $buildLog -WorkingDir $CloneDir
            if ($code -eq 0) { break }
            $bl = if (Test-Path -LiteralPath $buildLog) { Get-Content -LiteralPath $buildLog -Raw } else { '' }
            $qmlOrdering = $bl -match 'qml_imports' -and $bl -match 'missing and no known rule'
            if (-not $qmlOrdering -or $attempt -eq 2) { break }
            Write-Note 'Qt wrote its qml_imports file after ninja had already validated inputs; re-running the build'
        }
    } finally {
        $env:Path = $prevPath
    }
    if ($code -ne 0) { throw "build failed (exit $code). See $LogDir\build.log" }

    # Asserting the flags, rather than trusting that a profile applied them, is what keeps
    # an unoptimised or wrong-baseline build from being shipped by accident: a toolchain
    # file that silently loses /arch still compiles and still installs.
    $ninja = Join-Path $BuildDir 'build.ninja'
    if (Test-Path -LiteralPath $ninja) {
        $text = Get-Content -LiteralPath $ninja -Raw
        $flags = [regex]::Matches($text, '(?m)^  FLAGS = (.+)$') | ForEach-Object { $_.Groups[1].Value }
        if ($flags.Count -eq 0) {
            Write-Note 'no FLAGS rules found in build.ninja; cannot confirm compiler options.'
        } else {
            $withArch = @($flags | Where-Object { $_ -match '/arch:arm' }).Count
            $withGl   = @($flags | Where-Object { $_ -match '/GL' }).Count
            $withO2   = @($flags | Where-Object { $_ -match '/O2' }).Count
            $withOd   = @($flags | Where-Object { $_ -match '/Od' }).Count
            Write-Info ("compiler rules: {0} total, {1} with /arch, {2} with /GL, {3} with /O2, {4} with /Od" `
                        -f $flags.Count, $withArch, $withGl, $withO2, $withOd)
            if ($withGl -eq 0) { throw 'no rule carries /GL: whole-program optimisation is off, which contradicts the requested build.' }
            if ($withOd -gt 0) { throw "$withOd rule(s) carry /Od: a debug-optimisation flag leaked into the Release rules." }
            if ($withArch -eq 0) { throw 'no rule carries /arch: the ISA baseline was not applied.' }

            $link = @($flags | Where-Object { $_ -match '/LTCG' }).Count
            $toolchainText = if (Test-Path -LiteralPath (Join-Path $BuildDir 'generators\conan_toolchain.cmake')) {
                Get-Content -LiteralPath (Join-Path $BuildDir 'generators\conan_toolchain.cmake') -Raw
            } else { '' }
            if ($link -eq 0 -and $toolchainText -notmatch '/LTCG') {
                throw 'no /LTCG anywhere: full link-time optimisation is off.'
            }
            Write-Good 'compiler and linker flags match the requested configuration'
        }
    } else {
        Write-Note "$ninja not found; the generator may not be Ninja, so flags were not verified."
    }

    $exe = Join-Path $BuildDir 'products\bin\zrythm.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        $found = @(Get-ChildItem -LiteralPath (Split-Path -Parent $BuildDir) -Filter 'zrythm.exe' -Recurse -ErrorAction SilentlyContinue)
        if ($found.Count) { $exe = $found[0].FullName } else { throw 'zrythm.exe was not produced.' }
    }
    Write-Good ("binary: {0} ({1:N0} bytes)" -f $exe, (Get-Item -LiteralPath $exe).Length)

    # ASIO is proved from the artifact, not from a flag that was requested. The cache is read
    # because an option can be lost to a preset or a stale entry; the binary is read because the
    # cache alone would not have caught the actual mistake here - the option that compiles the
    # backend (ZRYTHM_WITH_ASIO) was OFF while the header-selection options were ON, so every
    # configure-time statement about ASIO was true of a build that has no ASIO support.
    if ($env:WOA_ASIO_DIR) {
        $cache = Join-Path $BuildDir 'CMakeCache.txt'
        if (Test-Path -LiteralPath $cache) {
            $wanted = @('ZRYTHM_WITH_ASIO', 'ZRYTHM_ASIO_USE_EXTERNAL_SDK')
            foreach ($w in $wanted) {
                $line = Select-String -Path $cache -Pattern ("^" + $w + ":") | Select-Object -First 1
                if (-not $line) {
                    throw "the build cache does not record $w; the option never reached configure."
                }
                if ($line.Line.Trim() -notmatch '=ON$') {
                    throw ("$w is not ON in the build cache (" + $line.Line.Trim() +
                           ') although an ASIO SDK was supplied.')
                }
            }
            Write-Info 'cache confirms ZRYTHM_WITH_ASIO=ON and ZRYTHM_ASIO_USE_EXTERNAL_SDK=ON'
        }

        # The string JUCE's ASIO backend contributes. Reading the whole image is deliberate: it is
        # the only check that survives every layer between the option and the shipped binary.
        $bytes = [System.IO.File]::ReadAllBytes($exe)
        $text  = [System.Text.Encoding]::ASCII.GetString($bytes)
        if (-not $text.Contains('ASIO')) {
            throw ("no ASIO marker in $([System.IO.Path]::GetFileName($exe)): the audio backend was" +
                   ' compiled without JUCE_ASIO even though the SDK was configured. Check that' +
                   ' ZRYTHM_WITH_ASIO reached cmake as -D, not just as an environment value.')
        }
        Write-Good 'installed binary contains ASIO device support'
    }
    return @{ status = 'ok'; evidence = $exe }
}

function Step-Package {
    Write-Head 'package: stage the install tree, then run CPack'
    $cm = if ($script:CMakeExe) { $script:CMakeExe } else { Get-CMakeExe }
    if (-not $cm) { throw 'no CMake 4.3 or newer found; set WOA_CMAKE to name one.' }
    if ($DryRun) {
        Write-Info "would run cmake --install and cpack -G INNOSETUP into $PkgDir"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    foreach ($d in @($StageDir, $PkgDir)) {
        if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $d | Out-Null
    }

    $code = Invoke-Captured -File $cm -CmdArgs @(
        '--install', 'conanbuild/Release', '--config', 'Release', '--prefix', $StageDir
    ) -Log (Join-Path $LogDir 'install.log') -WorkingDir $CloneDir
    if ($code -ne 0) { throw "cmake --install failed (exit $code). See $LogDir\install.log" }

    $count = @(Get-ChildItem -LiteralPath $StageDir -Recurse -Include '*.dll','*.exe' -ErrorAction SilentlyContinue).Count
    Write-Info "$count PE files in the staged tree"
    if ($count -eq 0) { throw 'the staged install tree is empty; the install rules did not run.' }

    $cpackCfg = Join-Path $BuildDir 'CPackConfig.cmake'
    if (-not (Test-Path -LiteralPath $cpackCfg)) { throw "missing $cpackCfg" }

    $code = Invoke-Captured -File 'cpack.exe' -CmdArgs @(
        '-G', 'INNOSETUP', '-C', 'Release', '--config', $cpackCfg, '-B', $PkgDir
    ) -Log (Join-Path $LogDir 'cpack.log') -WorkingDir $CloneDir
    if ($code -ne 0) {
        Write-Bad "cpack failed (exit $code); tail of the log:"
        Get-Content -LiteralPath (Join-Path $LogDir 'cpack.log') -Tail 20 -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "          $_" -ForegroundColor DarkGray }
        throw 'CPack could not produce an installer. An ARM64-capable Inno Setup (6.7+) is required.'
    }

    $installer = @(Get-ChildItem -LiteralPath $PkgDir -Filter '*.exe' -File |
                   Sort-Object Length -Descending)
    if ($installer.Count -eq 0) { throw 'CPack reported success but produced no installer.' }
    Write-Good ("installer: {0} ({1:N1} MB)" -f $installer[0].Name, ($installer[0].Length / 1MB))
    return @{ status = 'ok'; evidence = $installer[0].FullName }
}

function Step-Verify {
    Write-Head 'verify: architecture of every image, and the packaged self-check'
    if ($DryRun) {
        Write-Info 'would scan the staged tree with tools/verify-pe-arch.py'
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    $script = Join-Path $RepoRoot 'tools\verify-pe-arch.py'
    if (-not (Test-Path -LiteralPath $script)) {
        Write-Note 'tools\verify-pe-arch.py is missing; skipping the architecture scan.'
        return @{ status = 'ok'; evidence = 'no-scanner' }
    }

    $py = 'python'
    if (-not (Test-Cmd 'python')) { $py = 'py' }
    $r = Invoke-NativeText -File $py -CmdArgs @($script, $StageDir)
    $r.lines | Set-Content -LiteralPath (Join-Path $LogDir 'verify-arch.log') -Encoding ASCII
    $r.lines | Select-Object -Last 4 | ForEach-Object { Write-Info $_ }

    if ($r.code -eq 2) {
        return @{ status = 'fail'; evidence = 'the scanner parsed no PE files; wrong stage directory?' }
    }

    # Decisions come from the scanner's per-file list, not from matching words anywhere in its
    # output. Matching text was wrong twice over: the summary line on the success path contains
    # the phrase "no ARM64EC", and the counts table has a row "x64 FOREIGN ... 1" that mentions
    # no file name, so a correct package failed and an incorrect one could have passed.
    #
    # The list lines are the ones carrying a path. Every foreign image must be the x64 bridge
    # host, which is foreign on purpose because it exists to load modules this process cannot
    # map. Any other foreign file, and any ARM64EC file, contradicts what this build is for.
    $listed = @($r.lines | Where-Object { $_ -match '^\s{2}\S+\s+.*[A-Za-z]:\\' })
    $expected = @($listed | Where-Object { $_ -match 'zrythm-bridge-x64\.exe' })
    $unexpected = @($listed | Where-Object { $_ -notmatch 'zrythm-bridge-x64\.exe' })

    if ($unexpected.Count) {
        Write-Bad 'unexpected foreign images:'
        $unexpected | ForEach-Object { Write-Host "          $_" -ForegroundColor DarkGray }
        return @{ status = 'fail'; evidence = "$($unexpected.Count) unexpected image(s)" }
    }
    # An absent bridge host is not "all native, good": it means x64 plug-ins cannot be loaded,
    # which is a feature of the product rather than an optimisation.
    if ($expected.Count -ne 1) {
        return @{ status = 'fail'; evidence = "expected exactly one zrythm-bridge-x64.exe in the package, found $($expected.Count)" }
    }
    Write-Good 'every shipped image is native ARM64 except the intended x64 bridge host'

    $exe = Join-Path $StageDir 'bin\zrythm.exe'
    if (Test-Path -LiteralPath $exe) {
        Write-Info 'running the packaged installation self-check'
        Push-Location -LiteralPath (Split-Path -Parent $exe)
        try {
            $code = Invoke-Captured -File $exe -CmdArgs @('--verify-installation') `
                                    -Log (Join-Path $LogDir 'verify-run.log') -Quiet
        } finally {
            Pop-Location
        }
        if ($code -ne 0) {
            Write-Bad "zrythm.exe --verify-installation exited $code; see $LogDir\verify-run.log"
            return @{ status = 'fail'; evidence = "self-check exit $code" }
        }
        Write-Good 'packaged self-check passed'
    }
    return @{ status = 'ok'; evidence = 'arch + self-check' }
}

function Step-Deliver {
    Write-Head 'deliver: place the installer and the report'
    # Before the search, which throws when there is nothing to deliver: in a dry run the package step
    # has not produced an installer by design, and the stage failed the run instead of describing
    # what it would do.
    if ($DryRun) {
        Write-Info "DRY RUN: would copy the installer from $PkgDir into $OutDir and write the build report"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }
    $installerPath = ''
    $found = @(Get-ChildItem -LiteralPath $PkgDir -Filter '*.exe' -File -ErrorAction SilentlyContinue |
               Sort-Object Length -Descending)
    if ($found.Count) { $installerPath = $found[0].FullName }

    if (-not $installerPath) {
        throw 'nothing to deliver: the package step produced no installer.'
    }

    if (-not (Test-Path -LiteralPath $OutDir)) {
        New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    }
    $dest = Join-Path $OutDir (Split-Path -Leaf $installerPath)
    if ($DryRun) {
        Write-Info "would copy $installerPath to $dest"
        return @{ status = 'ok'; evidence = 'dry-run' }
    }
    Copy-Item -LiteralPath $installerPath -Destination $dest -Force

    $item = Get-Item -LiteralPath $dest
    $record = [ordered]@{
        produced_utc  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        target        = $Target
        upstream_pin  = $Pin
        installer     = $item.FullName
        size_bytes    = $item.Length
        sha256        = (Get-Sha256 $dest)
        md5           = (Get-FileHash -LiteralPath $dest -Algorithm MD5).Hash.ToLowerInvariant()
        asio_sdk      = $env:WOA_ASIO_DIR
        conan_home    = $ConanHome
        logs          = $LogDir
    }
    # The report belongs beside the installer, not only inside the work directory. Written under
    # $WorkRoot alone, the cleanup stage deleted the evidence of the build it had just produced: the
    # run printed "report: ...\woa-work\build-report.json" and then removed that path.
    ($record | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $ReportJson -Encoding ASCII
    $reportOut = Join-Path $OutDir (Split-Path -Leaf $ReportJson)
    ($record | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $reportOut -Encoding ASCII
    $script:ReportDelivered = $reportOut

    $script:DeliveredInstaller = $dest
    Write-Good ("delivered: {0}" -f $dest)
    Write-Info ("size {0:N1} MB  sha256 {1}" -f ($item.Length / 1MB), $record['sha256'])
    return @{ status = 'ok'; evidence = $dest }
}

function Get-ZrythmUninstallEntry {
    # Returns the Add/Remove Programs record for an installed Zrythm, or $null. Checked in
    # both hives because a per-machine and a per-user install are both possible.
    foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                   'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
                   'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($sub in @(Get-ChildItem $k -EA SilentlyContinue)) {
            $d = Get-ItemProperty $sub.PSPath -EA SilentlyContinue
            if ((Get-RegValue $d 'DisplayName') -match 'Zrythm') { return $d }
        }
    }
    return $null
}

function Get-ExpectedInstallRoot([string] $InstallerName) {
    # The location the official build uses, measured rather than assumed: the published
    # Zrythm-2.0.0-alpha.10-win-arm64ec.exe (SHA-256 8bc91b17...), installed silently with no
    # /DIR, went to C:\Program Files\Zrythm 2.0 and registered that as InstallLocation. The
    # user manual's "C:\Program Files\Zrythm" is a v1-era path no current installer uses, so
    # it is not evidence of anything here.
    #
    # The version is read rather than hardcoded: the directory carries the major.minor of the
    # build, so a future pin moves the expected path with it instead of silently passing.
    $ver = ''
    $vf = Join-Path $CloneDir 'VERSION.txt'
    if (Test-Path -LiteralPath $vf) {
        $raw = Get-Content -LiteralPath $vf -Raw
        if ($raw -match 'v?(\d+)\.(\d+)') { $ver = $Matches[1] + '.' + $Matches[2] }
    }
    if (-not $ver -and $InstallerName -match '(\d+)\.(\d+)\.') { $ver = $Matches[1] + '.' + $Matches[2] }
    if (-not $ver) { $ver = '2.0' }
    return (Join-Path ${env:ProgramFiles} ("Zrythm " + $ver))
}

function Step-Install {
    Write-Head 'install: put the package where the official installer puts it'

    # The installer the deliver stage just wrote, identified by what it recorded - not by globbing
    # the directory. Sorting candidates by size picked an installer from an earlier run that
    # happened to be a few bytes larger, so this stage would have installed the previous package
    # while reporting the assertions against files that package also contained.
    $installer = ''
    $delivered = Read-State
    $ev = $delivered['deliver']
    if ($ev -and $ev.evidence -and (Test-Path -LiteralPath $ev.evidence) -and
        $ev.evidence -like '*.exe') {
        $installer = $ev.evidence
    }
    if (-not $installer) {
        # Fall back to the most recently written installer, and say that is what happened.
        foreach ($dir in @($OutDir, $PkgDir)) {
            $found = @(Get-ChildItem -LiteralPath $dir -Filter '*.exe' -File -EA SilentlyContinue |
                       Sort-Object LastWriteTime -Descending)
            if ($found.Count) {
                $installer = $found[0].FullName
                Write-Note ("the deliver stage recorded no path; using the most recent installer, " +
                            (Split-Path -Leaf $installer))
                break
            }
        }
    }
    if (-not $installer) { throw 'no installer to install; run the package and deliver steps first.' }

    $expected = Get-ExpectedInstallRoot (Split-Path -Leaf $installer)
    Write-Info "installer: $installer"
    Write-Info "expected location (official default): $expected"

    if ($DryRun) {
        Write-Info 'dry-run: would uninstall any existing copy, then install to the default location'
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    # Install to the default directory on purpose: passing /DIR here would let a wrong
    # default pass unnoticed, which is the exact failure this stage exists to catch.
    $existing = Get-ZrythmUninstallEntry
    $existingUn = Get-RegValue $existing 'UninstallString'
    $existingVersion = Get-RegValue $existing 'DisplayVersion'
    if ($existingVersion) {
        Write-Info ("an installation is already registered: version $existingVersion at " +
                    (Get-RegValue $existing 'InstallLocation'))
    }

    # Removing it first is available but not the default. Inno's uninstaller needs its own
    # elevation, and an elevated child cannot raise the prompt when launched through a shell
    # redirection; even via Start-Process, two prompts in a row stack on the secure desktop and
    # the second is invisible until the first is answered. Upgrading in place over the same
    # AppId is what a user installing over an existing copy gets anyway, and the assertions
    # below (location, binary, version) prove the result either way. Pass -FreshInstall to get
    # the uninstall-first path, which is what a clean-machine test wants.
    if ($existingUn -and $FreshInstall) {
        $un = $existingUn.Trim('"')
        Write-Info ("removing the existing install at {0}" -f (Get-RegValue $existing 'InstallLocation'))
        $unLog = Join-Path $LogDir 'install-uninstall.log'
        $p = Start-Process -FilePath $un -PassThru -Verb RunAs -ArgumentList @(
            '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=$unLog"
        )
        if (-not $p.WaitForExit(120000)) {
            Write-Note 'the uninstaller did not finish within 2 minutes; ending it and letting the installer overwrite in place'
            Stop-Process -Id $p.Id -Force -EA SilentlyContinue
            Start-Sleep -Seconds 2
        } else {
            Write-Info "uninstaller exit code: $($p.ExitCode)"
        }
        Start-Sleep -Seconds 3
    } elseif ($existingUn) {
        Write-Info 'not uninstalling first; the installer upgrades the same location in place (-FreshInstall to remove it)'
    }

    Write-Info 'installing silently (a UAC prompt is expected; the target is Program Files)'
    # Bounded rather than -Wait: an elevation prompt that nobody answers must produce a clear
    # failure, not a job that sits there indefinitely.
    $proc = Start-Process -FilePath $installer -PassThru -Verb RunAs `
                          -ArgumentList @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/SP-',
                                          ("/LOG=" + (Join-Path $LogDir 'install.log')))
    if (-not $proc.WaitForExit(900000)) {
        return @{ status = 'fail'; evidence = 'the installer did not finish within 15 minutes (is the UAC prompt still waiting?)' }
    }
    Write-Info "installer exit code: $($proc.ExitCode)"
    Start-Sleep -Seconds 3
    if ($proc.ExitCode -ne 0) {
        return @{ status = 'fail'; evidence = "installer exited $($proc.ExitCode)" }
    }

    # The version must actually have changed to what was built here. Without this check an
    # elevation that was declined, or an installer that wrote nothing, still left the stage
    # reporting success because the pre-existing Program Files copy satisfied every file test.
    $afterVersion = Get-RegValue (Get-ZrythmUninstallEntry) 'DisplayVersion'
    if (-not $afterVersion) {
        return @{ status = 'fail'; evidence = 'no uninstall entry after installing; nothing was registered' }
    }
    if ($existingVersion -and $afterVersion -eq $existingVersion) {
        return @{ status = 'fail'; evidence = "registered version unchanged ($afterVersion); the new package was not installed" }
    }
    Write-Good "registered version: $afterVersion (was $(if ($existingVersion) { $existingVersion } else { 'nothing' }))"

    $entry = Get-ZrythmUninstallEntry
    if (-not $entry) {
        return @{ status = 'fail'; evidence = 'nothing was registered in Add/Remove Programs' }
    }
    $actual = ((Get-RegValue $entry 'InstallLocation') -replace '\\+$','')
    Write-Info ("registered: [{0}] version {1}" -f (Get-RegValue $entry 'DisplayName'),
                (Get-RegValue $entry 'DisplayVersion'))
    Write-Info "InstallLocation = $actual"
    if ($actual -ne ($expected -replace '\\+$','')) {
        return @{ status = 'fail'; evidence = "installed to '$actual' but the official build uses '$expected'" }
    }
    Write-Good 'installed at the same location as the official build'

    $exe = Join-Path $actual 'bin\zrythm.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        return @{ status = 'fail'; evidence = "no bin\zrythm.exe under $actual" }
    }
    $code = Invoke-Captured -File $exe -CmdArgs @('--verify-installation') `
                            -Log (Join-Path $LogDir 'install-selfcheck.log') -Quiet -WorkingDir (Split-Path -Parent $exe)
    if ($code -ne 0) {
        return @{ status = 'fail'; evidence = "installed copy failed its own self-check (exit $code)" }
    }
    Write-Good 'the installed copy passes --verify-installation'

    # ASIO is not a compile-time hope: it has to be in the binary that was just installed.
    $asio = @()
    $cache = Join-Path $BuildDir 'CMakeCache.txt'
    if (Test-Path -LiteralPath $cache) {
$asio += @(Select-String -Path $cache -Pattern '^ZRYTHM_WITH_ASIO:|^ZRYTHM_ASIO_USE_EXTERNAL_SDK:|^ZRYTHM_ASIO_SDK_PATH:' |
                   ForEach-Object { $_.Line.Trim() })
    } else {
        Write-Note 'the build tree is gone, so ASIO is checked in the binary only.'
    }
    $bytes = [System.IO.File]::ReadAllBytes($exe)
    $ascii = [System.Text.Encoding]::ASCII.GetString($bytes)
    $inBinary = $ascii.Contains('ASIO')
    $bytes = $null; $ascii = $null
    if (-not $inBinary) {
        return @{ status = 'fail'; evidence = 'the installed binary contains no ASIO backend' }
    }
    Write-Good 'ASIO backend present in the installed binary'
    if ($asio.Count) { $asio | ForEach-Object { Write-Info $_ } }
    else { Write-Note 'no CMakeCache to confirm the external ASIO SDK was used; only the binary was checked.' }

    $sdkSetting = ($asio | Where-Object { $_ -match 'USE_EXTERNAL_SDK' } | Select-Object -First 1)
    if ($sdkSetting -and $sdkSetting -notmatch '=ON$') {
        return @{ status = 'fail'; evidence = "ASIO was not built against the external SDK: $sdkSetting" }
    }
    return @{ status = 'ok'; evidence = $actual }
}

function Remove-RunPath {
    <#
    .SYNOPSIS
        Delete a path and confirm that it actually went away.
    .DESCRIPTION
        Windows can report success for a directory whose contents are still in delete-pending
        state, leaving the tree on disk a moment later - and this session hit exactly that while
        probing a cache root. A cleanup stage that prints "removed" without re-testing therefore
        proves nothing, which matters most here because the stage's whole claim is that it removed
        precisely what the run created. Retry briefly, then report the truth.
    #>
    param([string] $Path)
    for ($try = 1; $try -le 5; $try++) {
        if (-not (Test-Path -LiteralPath $Path)) { return $true }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $Path)) { return $true }
        Start-Sleep -Milliseconds 800
    }
    return (-not (Test-Path -LiteralPath $Path))
}

function Get-PathSize([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    if ((Get-Item -LiteralPath $Path).PSIsContainer) {
        # An empty directory yields no pipeline input at all, and the object Measure-Object then
        # returns has no Sum property - reading it threw "The property 'Sum' cannot be found on this
        # object" and failed the whole cleanup stage on a tree of empty directories, which is an
        # ordinary state for a scratch tree. Take the value only when the property exists.
        $m = @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue |
              Measure-Object -Property Length -Sum)
        if (-not $m.Count) { return 0 }
        if (-not $m[0].PSObject.Properties['Sum']) { return 0 }
        $sum = $m[0].Sum
        if (-not $sum) { return 0 }
        return $sum
    }
    return (Get-Item -LiteralPath $Path).Length
}

function Get-ConanStoragePath([string] $ConanHomePath) {
    <#
    .SYNOPSIS
        The short-path package storage directory this Conan home generates.
    .DESCRIPTION
        Upstream's conan/global.conf sets
            core.cache:storage_path = C:/conan_<first 6 hex digits of sha256(home, forward slashes)>
        Reproducing that formula here rather than only reading it back from Conan means cleanup can
        still attribute the directory when no ledger exists - which mattered: a run without a ledger
        reported the tree as cleaned while leaving 42.8 GB of downloaded packages on the drive.

        Verified against this machine: the home under %LOCALAPPDATA%\woa-cache hashes to aa81b2 and
        the directory that exists is C:\conan_aa81b2; the abandoned in-repo cache hashes to 0299b6,
        which is the other directory that had appeared with no explanation.
    #>
    if (-not $ConanHomePath) { return @() }
    $fwd = ($ConanHomePath -replace '\\', '/')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($fwd))
    $hex = -join ($hashBytes | ForEach-Object { $_.ToString('x2') })
    $short = $hex.Substring(0, 6)
    $out = @()
    foreach ($drive in @($env:SystemDrive, 'C:')) {
        if ($drive) { $out += ($drive + '\conan_' + $short) }
    }
    return @($out | Select-Object -Unique)
}

function Step-Cleanup {
    Write-Head 'cleanup: remove what this run created, and only that'
    if ($KeepWork) {
        Write-Info 'skipped by request (-KeepWork); the work tree is left in place.'
        return @{ status = 'ok'; evidence = 'kept' }
    }
    if ($DryRun) {
        # Before anything is inspected or deleted: in a dry run this stage should describe the plan,
        # not measure the disk and then report conclusions drawn from a run that did not happen.
        Write-Info "DRY RUN: would remove the entries this run created under $WorkRoot"
        Write-Info 'DRY RUN: would also remove the dependency caches unless -KeepCache is given'
        Write-Info 'DRY RUN: would prune superseded installers only if this run delivered one'
        return @{ status = 'ok'; evidence = 'dry-run' }
    }

    # What this pipeline puts inside the work root. Derived from the same variables that create
    # those paths, rather than a hand-copy of their names, so the two cannot drift apart - the
    # first version of this list omitted 'probe', which the ISA probe writes, and the omission was
    # found by testing rather than by reading. Anything else that happens to live in the work root
    # is not ours to delete: -WorkRoot is an ordinary directory, and removing the whole tree would
    # have taken a user's own files with it. The stage promises "what this run created", so the
    # implementation has to match the promise.
    $ours = @(
        (Split-Path -Leaf $CloneDir), (Split-Path -Leaf $StageDir), (Split-Path -Leaf $PkgDir),
        (Split-Path -Leaf $ShimDir),   (Split-Path -Leaf $AsioDir), (Split-Path -Leaf $LogDir),
        (Split-Path -Leaf $StateFile), (Split-Path -Leaf $ReportJson),
        'probe', 'cache_probe.py', 'overlay-applied', 'conan.lock',
        'stale-pins-dropped.txt', 'run-paths.json'
    ) | Where-Object { $_ } | Select-Object -Unique

    $ledger = $null
    $ledgerPath = Join-Path $WorkRoot 'run-paths.json'
    if (Test-Path -LiteralPath $ledgerPath) {
        try { $ledger = Get-Content -LiteralPath $ledgerPath -Raw | ConvertFrom-Json } catch { $ledger = $null }
    }
    # Read ledger fields defensively. A ledger written by an earlier version of this script can be
    # missing keys, and under Set-StrictMode a direct property read of an absent member is a
    # terminating error - which turned cleanup into a failure on a perfectly ordinary leftover file.
    $ledgerCache   = if ($ledger) { Get-RegValue $ledger 'cache_root' } else { '' }
    $ledgerStorage = if ($ledger) { Get-RegValue $ledger 'storage_path' } else { '' }

    $removed = @(); $preserved = @(); $left = @(); $freed = 0

    if (Test-Path -LiteralPath $WorkRoot) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $WorkRoot -Force -ErrorAction SilentlyContinue |
                             Sort-Object Name)) {
            if ($ours -notcontains $entry.Name) { $preserved += $entry.Name; continue }
            $bytes = Get-PathSize -Path $entry.FullName
            if (Remove-RunPath -Path $entry.FullName) { $removed += $entry.Name; $freed += $bytes }
            else { $left += $entry.FullName }
        }
    }
    if ($preserved.Count) {
        Write-Info ("left in the work root, not created by this run: " + ($preserved -join ', '))
    }

    # The directory itself is this run's creation when it was not there before, and an empty one is
    # left behind by the loop above - which contradicts "nothing this run created remains", the state
    # a real run reached with a 294-byte journal and a bare directory still on disk. Only removed when
    # empty: if foreign entries survived, the root stays with them rather than taking them down.
    if ((Test-Path -LiteralPath $WorkRoot) -and -not $script:WorkRootPreexisted) {
        if (@(Get-ChildItem -LiteralPath $WorkRoot -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            if (Remove-RunPath -Path $WorkRoot) { $removed += "work root ($WorkRoot)" }
            else { $left += $WorkRoot }
        }
    }

    # Outside the work root the run leaves the dependency caches: the Conan home and CPM source
    # cache under the cache root, and - because this project's global.conf puts package storage on a
    # short path - a directory such as C:\conan_a1b2c3. These are downloads this run made, so they go
    # by default: the stage is named for removing what a run created, and leaving 43 GB of packages
    # behind because a rebuild is expensive was a decision this script had no business making. When
    # an incremental rebuild is planned, -KeepCache leaves them and says where they are.
    #
    # Deleting is still gated on the name identifying this pipeline. WOA_CACHE_ROOT may point at a
    # directory the pipeline did not create, and an unrelated C:\conan_* on the drive is not ours.
    if ($KeepCache) {
        # Report the same paths the deleting branch would have used, with the same fallbacks. Reading
        # only the ledger here made the stage say "-KeepCache: no dependency caches were present" on a
        # machine where both caches plainly existed, because the earlier cleanup had deleted the
        # ledger along with the tree - a statement about the record, presented as one about the disk.
        $keptCache = if ($ledgerCache) { $ledgerCache } else { $CacheRoot }
        $keptStorage = $ledgerStorage
        if (-not $keptStorage) {
            $derivedKeep = @(Get-ConanStoragePath -ConanHomePath $ConanHome | Where-Object { Test-Path -LiteralPath $_ })
            if ($derivedKeep.Count) { $keptStorage = $derivedKeep[0] }
        }
        $kept = @()
        if ($keptCache -and (Test-Path -LiteralPath $keptCache)) {
            $kept += ("{0} ({1:N1} GB)" -f $keptCache, ((Get-PathSize -Path $keptCache) / 1GB))
        }
        if ($keptStorage -and (Test-Path -LiteralPath $keptStorage)) {
            $kept += ("{0} ({1:N1} GB)" -f $keptStorage, ((Get-PathSize -Path $keptStorage) / 1GB))
        }
        if ($kept.Count) {
            Write-Info ("-KeepCache: dependency caches left in place; " + ($kept -join '; '))
        } else {
            Write-Info '-KeepCache: no dependency caches were present'
        }
    } else {
        $cacheRoot = if ($ledgerCache) { $ledgerCache } else { $CacheRoot }
        if ($cacheRoot -and (Test-Path -LiteralPath $cacheRoot)) {
            if ((Split-Path -Leaf $cacheRoot) -eq 'woa-cache' -or
                ($env:WOA_CACHE_ROOT -and $cacheRoot -eq $env:WOA_CACHE_ROOT)) {
                $bytes = Get-PathSize -Path $cacheRoot
                if (Remove-RunPath -Path $cacheRoot) { $removed += "cache root ($cacheRoot)"; $freed += $bytes }
                else { $left += $cacheRoot }
            } else {
                Write-Note "not removing ${cacheRoot}: its name does not identify this pipeline's cache root"
            }
        }
        # Prefer the recorded value, but derive it when there is none: the name is a hash of the
        # Conan home, so "no ledger" is not a reason to leave 42.8 GB of downloaded packages behind.
        $storage = $ledgerStorage
        if (-not $storage) {
            $derived = @(Get-ConanStoragePath -ConanHomePath $ConanHome | Where-Object { Test-Path -LiteralPath $_ })
            if ($derived.Count) {
                $storage = $derived[0]
                Write-Info ("package storage derived from the Conan home: " + $storage)
            }
        }
        if ($storage -and (Test-Path -LiteralPath $storage)) {
            if ((Split-Path -Leaf $storage) -match '^conan_[0-9a-f]{6}$') {
                $bytes = Get-PathSize -Path $storage
                if (Remove-RunPath -Path $storage) { $removed += "conan storage ($storage)"; $freed += $bytes }
                else { $left += $storage }
            } else {
                Write-Note "not removing ${storage}: not the short-path form this build generates"
            }
        }
        if (-not $storage) {
            Write-Note ('no package storage directory was found for this Conan home, so none was ' +
                        'removed. If one exists under a different home, point WOA_CACHE_ROOT at it or ' +
                        'delete it by name.')
        }

        # Earlier attempts of the same pipeline can leave empty short-path directories behind (an
        # abandoned cache root that was relocated, a probe that was interrupted). Their contents are
        # already gone or never existed, so an empty one matching the exact generated form is ours to
        # take; a non-empty one is not touched, because this script cannot prove who filled it.
        $driveRoot = if ($env:SystemDrive) { $env:SystemDrive + '\' } else { 'C:\' }
        foreach ($stub in @(Get-ChildItem -LiteralPath $driveRoot -Directory -Filter 'conan_*' -EA SilentlyContinue)) {
            if ($stub.Name -notmatch '^conan_[0-9a-f]{6}$') { continue }
            if ($storage -and ($stub.FullName -eq $storage)) { continue }
            $kids = @(Get-ChildItem -LiteralPath $stub.FullName -Recurse -Force -EA SilentlyContinue)
            if ($kids.Count -eq 0) {
                if (Remove-RunPath -Path $stub.FullName) { $removed += "empty leftover ($($stub.FullName))" }
            } else {
                Write-Note ("leaving $($stub.FullName): not created by this run's ledger and it contains " +
                            "$($kids.Count) item(s)")
            }
        }
    }

    # Superseded installers in the delivery directory are files this pipeline created, and leaving
    # them is not harmless: an install stage that selected its package by size once picked an older
    # build sitting beside the current one. But pruning them requires knowing which one is current,
    # and that is only known when the deliver stage ran in this invocation.
    #
    # An earlier version guessed "the newest matching file" when deliver had not run, and that guess
    # deleted the real deliverable during a `-Only cleanup` run: the decoy copy made for testing
    # carried the same LastWriteTime (Copy-Item preserves it), so the sort kept the wrong file and
    # removed the right one. Guessing is not acceptable where the operation is irreversible, so the
    # delivery directory is now left completely alone unless this run produced the installer.
    # Split-Path refuses an empty argument outright, and the variable is empty on any run where
    # deliver did not execute - which is the common case for -Only cleanup.
    $keep = ''
    if ($script:DeliveredInstaller) { $keep = Split-Path -Leaf $script:DeliveredInstaller }
    $deliveredPath = if ($script:DeliveredInstaller) { $script:DeliveredInstaller } else { '' }
    if ($keep -and (Test-Path -LiteralPath $OutDir)) {
        foreach ($stale in @(Get-ChildItem -LiteralPath $OutDir -File -EA SilentlyContinue |
                             Where-Object { $_.Name -like 'Zrythm-*-win-arm64*.exe' -or
                                           $_.Name -like 'Zrythm-*-win-arm64*.exe.md5' } |
                             Where-Object { $_.Name -ne $keep -and $_.Name -ne ($keep + '.md5') -and
                                            $_.LastWriteTime -lt (Get-Item -LiteralPath $deliveredPath).LastWriteTime })) {
            $bytes = $stale.Length
            if (Remove-RunPath -Path $stale.FullName) { $removed += "dist\$($stale.Name)"; $freed += $bytes }
            else { $left += $stale.FullName }
        }
    } elseif (Test-Path -LiteralPath $OutDir) {
        $nOthers = @(Get-ChildItem -LiteralPath $OutDir -File -EA SilentlyContinue |
                     Where-Object { $_.Name -like 'Zrythm-*-win-arm64*.exe' }).Count
        if ($nOthers -gt 1) {
            Write-Note ("$nOthers installers are present in $OutDir but this run did not deliver one, " +
                        'so none were pruned. Run -Only deliver,cleanup, or remove the old ones yourself.')
        }
    }

    if ($left.Count) {
        Write-Bad 'some paths survived deletion:'
        $left | ForEach-Object { Write-Host "          $_" -ForegroundColor DarkGray }
        return @{ status = 'fail'; evidence = "$($left.Count) path(s) could not be removed" }
    }

    if ($removed.Count) {
        Write-Good ("removed {0} item(s), {1:N1} MB freed" -f $removed.Count, ($freed / 1MB))
        $removed | ForEach-Object { Write-Info "  - $_" }
        # The journal is written after every stage, including this one; without this flag the final
        # save would recreate the directory that was just removed and leave a state.json behind.
        $script:WorkRootRemoved = $true
    } else {
        Write-Info 'nothing this run created was present; the work root was already clean'
    }

    # Then prove the claim instead of asserting it. "Deleted only what this run created" has two
    # halves, and a stage that only checks the first can leave the machine covered in downloads:
    # this one did, keeping a 42.8 GB package directory. So the stage ends by looking for anything
    # still on disk that this pipeline generated, and fails the run if it finds any.
    $remain = @()
    if ($ledgerCache -and -not $KeepCache -and (Test-Path -LiteralPath $ledgerCache)) { $remain += $ledgerCache }
    if (-not $KeepCache) {
        $auditStorage = if ($ledgerStorage) { $ledgerStorage } else { '' }
        $derivedCheck = @(Get-ConanStoragePath -ConanHomePath $ConanHome)
        foreach ($c in @($auditStorage) + $derivedCheck) {
            if ($c -and (Test-Path -LiteralPath $c) -and ($remain -notcontains $c)) { $remain += $c }
        }
        $auditCache = if ($ledgerCache) { $ledgerCache } else { $CacheRoot }
        if ($auditCache -and (Split-Path -Leaf $auditCache) -eq 'woa-cache' -and
            (Test-Path -LiteralPath $auditCache) -and ($remain -notcontains $auditCache)) { $remain += $auditCache }
    }
    foreach ($n in $ours) {
        $still = Join-Path $WorkRoot $n
        if (Test-Path -LiteralPath $still) { $remain += $still }
    }
    if ($remain.Count) {
        Write-Bad 'these paths this run created are still present:'
        $remain | ForEach-Object { Write-Host "          $_" -ForegroundColor DarkGray }
        return @{ status = 'fail'; evidence = "$($remain.Count) created path(s) survived" }
    }

    $stillOurs = @(Get-ChildItem -LiteralPath $WorkRoot -Force -EA SilentlyContinue |
                   Where-Object { $_.Name -ne 'state.json' } | ForEach-Object { $_.Name })
    if ($stillOurs.Count) {
        Write-Info ("work root still holds, not created by this run: " + ($stillOurs -join ', '))
    } else {
        Write-Good 'nothing this run created remains on disk'
    }
    return @{ status = 'ok'; evidence = "removed=$($removed.Count) freedMB=$([Math]::Round($freed / 1MB, 1))" }
}

# ---------------------------------------------------------------------------
# Orchestration
# ---------------------------------------------------------------------------

function Get-StepFingerprint([string] $Name) {
    # The driver's own content is part of most fingerprints. Omitting it let a run reuse
    # build/package/verify/deliver after build.ps1 itself had been edited, so a newly added
    # configure flag (-DZRYTHM_WITH_ASIO=ON, the option that turns ASIO on at all) silently did
    # nothing: every input the journal had recorded was still accurate, and the stale result was
    # reported as current. A stage whose behaviour is decided inside this script has to be
    # invalidated when this script changes.
    $driver = Get-Sha256 $PSCommandPath
    switch ($Name) {
        'preflight' { return Get-Fingerprint @($Target, 'env') }
        'clone'     { return Get-Fingerprint @($Pin, $UpstreamUrl) }
        'overlay'   { return Get-Fingerprint @((Get-Sha256 $PatchFile), (Get-Sha256 $Manifest),
                                               $Pin, (Get-TreeDigest $StagedFiles)) }
        'asio'      { return Get-Fingerprint @($AsioSdk, $env:WOA_ASIO_DIR, $AsioVersion) }
        'deps'      { return Get-Fingerprint @($Target, (Get-Sha256 $Manifest), $ConanHome, $driver) }
        'build'     { return Get-Fingerprint @($Target, $Jobs, (Get-Sha256 $PatchFile), $driver) }
        'package'   { return Get-Fingerprint @($Target, $BuildDir, $driver) }
        'verify'    { return Get-Fingerprint @($StageDir, $driver) }
        'deliver'   { return Get-Fingerprint @($OutDir, $driver) }
        'install'   { return Get-Fingerprint @($OutDir, $Pin, 'location-v2', $driver) }
        # The driver digest belongs here too. Without it a rewritten cleanup stage was reported as
        # "already complete" by the very run that changed it - the same class of mistake this
        # session had already fixed for build, package, verify and deliver.
        'cleanup'   { return Get-Fingerprint @($KeepWork.IsPresent, $Purge.IsPresent, $KeepCache.IsPresent, $driver) }
        default     { return 'none' }
    }
}

function Get-StepsToRun {
    $selected = $AllSteps
    if ($Only.Count) {
        $bad = @($Only | Where-Object { $AllSteps -notcontains $_ })
        if ($bad.Count) {
            Write-Bad "unknown step(s): $($bad -join ', ')"
            Write-Info "valid steps: $($AllSteps -join ', ')"
            exit 2
        }
        $selected = $Only
    }
    if ($Skip.Count) {
        $selected = @($selected | Where-Object { $Skip -notcontains $_ })
    }
    if ($Check) {
        # A check pass must not touch the tree, so only the read-only stages run.
        $selected = @('preflight')
        if (Test-Path -LiteralPath $CloneDir) { $selected += @('overlay') }
    }
    return $selected
}

function Main {
    $started = Get-Date

    if ($List) {
        Write-Head 'steps'
        foreach ($s in $AllSteps) { Write-Info $s }
        Write-Info 'nothing was removed: -KeepWork leaves the working tree and caches in place'
        return 0
    }

    Write-Host ''
    Write-Host '  WoA build driver' -ForegroundColor White
    Write-Host "  repo   : $RepoRoot"
    Write-Host "  target : $Target"
    Write-Host "  pin    : $Pin"
    Write-Host "  work   : $WorkRoot"
    Write-Host "  deliver: $OutDir"
    if ($DryRun) { Write-Host '  DRY RUN: commands are printed, nothing is written or executed' -ForegroundColor Magenta }

    # The log directory is created lazily by the stages that write into it, not here: doing it
    # unconditionally meant -Check and -DryRun both produced a work tree and a logs folder on a
    # machine that had just been reported clean, contradicting what these two modes advertise.
    if (-not $Check -and -not $DryRun) {
        if (-not (Test-Path -LiteralPath $WorkRoot)) {
            New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null
        }
        if (-not (Test-Path -LiteralPath $LogDir)) {
            New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
        }
    }

    $state = Read-State
    $steps = Get-StepsToRun
    $ran = 0
    $skipped = 0

    # Before any step, whether or not preflight runs from the journal: a resumed build must
    # still have the ARM64 toolchain on PATH and CONAN_HOME pointing at the documented cache.
    # Leaving this to preflight meant -Only deps silently used %USERPROFILE%\.conan2.
    try {
        Set-BuildEnvironment
        # Same reason: CPack's INNOSETUP generator finds ISCC through PATH, and that entry is
        # arranged in preflight - which a run selecting only the later stages never executes. It
        # then failed with "Cannot find Inno Setup compiler ISCC: likely it is not installed" on a
        # machine where Inno is installed and working.
        $null = Resolve-InnoSetup
    } catch {
        Write-Bad "could not set up the build environment: $($_.Exception.Message)"
        return 2
    }

    foreach ($name in $steps) {
        $fp = Get-StepFingerprint $name
        $prior = $state[$name]
        if ($prior -and (-not $Fresh) -and $prior.status -eq 'ok' -and $prior.fingerprint -eq $fp) {
            Write-Host ''
            Write-Host "  [$name] already complete for these inputs; use -Fresh to redo" -ForegroundColor DarkGray
            $skipped++
            continue
        }

        $fn = "Step-$($name.Substring(0,1).ToUpper())$($name.Substring(1))"
        if (-not (Get-Item "function:$fn" -ErrorAction SilentlyContinue)) {
            Write-Note "no implementation for step '$name'; skipped"
            continue
        }

        $stepStart = Get-Date
        try {
            $result = & $fn
        } catch {
            $result = @{ status = 'fail'; evidence = $_.Exception.Message }
            Write-Bad "step '$name' threw: $($_.Exception.Message)"
            Write-Info "logs: $LogDir"
        }

        $status = if ($result) { $result['status'] } else { 'fail' }
        $state[$name] = @{
            status      = $status
            fingerprint = $fp
            evidence    = if ($result) { $result['evidence'] } else { '' }
            finished    = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            seconds     = [math]::Round(((Get-Date) - $stepStart).TotalSeconds, 1)
        }
        Write-State $state
        $ran++

        if ($status -eq 'abort') {
            Write-Host ''
            Write-Host "  stopped: $($result['evidence'])" -ForegroundColor Red
            Write-Host "  nothing was deleted; resolve the cause and re-run with -Only $name" -ForegroundColor DarkGray
            return [int]$result['code']
        }
        if ($status -eq 'fail') {
            $script:StepFailures += $name
            Write-Host ''
            Write-Host "  step '$name' failed: $($result['evidence'])" -ForegroundColor Red
            Write-Host "  the tree was left intact. After fixing the cause:" -ForegroundColor DarkGray
            Write-Host "    powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Only $name" -ForegroundColor DarkGray
            return 1
        }
    }

    $elapsed = (Get-Date) - $started
    Write-Host ''
    Write-Host '  ---------------------------------------------------------' -ForegroundColor White
    Write-Host "  finished in $([math]::Round($elapsed.TotalMinutes, 1)) min  ($ran step(s) run, $skipped reused)" -ForegroundColor Green
    if ($script:Warnings.Count) {
        Write-Host "  $($script:Warnings.Count) note(s) above; each one says what was not done and why." -ForegroundColor DarkYellow
    }
    $delivered = $state['deliver']
    if ($delivered -and $delivered.evidence -and (Test-Path -LiteralPath $delivered.evidence)) {
        Write-Host "  deliverable: $($delivered.evidence)" -ForegroundColor Green
# Point at the durable copy. $ReportJson lives under the work directory, which the cleanup stage
# removes by design, so printing that path as the run's summary claim was self-defeating.
$reportShown = if ($script:ReportDelivered) { $script:ReportDelivered } else { $ReportJson }
Write-Host "  report     : $reportShown" -ForegroundColor Green
    }
    Write-Host '  ---------------------------------------------------------' -ForegroundColor White
    return 0
}

exit (Main)
