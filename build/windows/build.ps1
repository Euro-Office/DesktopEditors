#Requires -Version 5.1
<#
.SYNOPSIS
    Local Windows build for Euro-Office DesktopEditors.

    This mirrors the "build-windows" job of the "Build (Windows/Linux)" GitHub
    Actions workflow, step for step, so a developer can reproduce a CI build on
    their own machine.

.DESCRIPTION
    The CI pipeline has two jobs:

      build-common  (Linux / Docker / WASM)  -> produces the editors web payload
      build-windows (Windows / MSVC / CMake) -> compiles the desktop app & packages

    Only the second job can run natively on Windows. The first job builds the
    JS/WASM "common" editors content inside a Linux container, so locally you
    must SUPPLY that content. Three ways to get it:

      1. Download the "common-files" artifact from a CI run and unzip it, then
         pass its folder via -CommonDir.
      2. Build it yourself with Docker Desktop (Linux containers) via -BuildCommon.
      3. Place it at .\common (the default location) and run with no extra flags.

    The expected layout of the common folder is:
        <common>\index.html
        <common>\editors\webext\noconnect.html
        <common>\editors\...           (the full editors payload)

.PARAMETER RepoRoot
    Root of the checked-out fork (with submodules). This script lives at
    <repo>\build\windows\, so the default is two levels up from the script -
    meaning it works no matter which directory you launch it from.

.PARAMETER CommonDir
    Folder holding the Linux-built "common" editors content. Defaults to
    "<RepoRoot>\common".

.PARAMETER BuildCommon
    Build the common content locally with Docker (requires Docker Desktop in
    Linux-container mode). Slow; only needed if you can't grab the CI artifact.

.PARAMETER InstallDeps
    Install build/packaging dependencies (Cygwin, Win10 SDK + ATL/MFC,
    Inno Setup, 7-Zip, and optionally Advanced Installer). Requires admin and,
    for the packaging tools, Chocolatey. Omit if you already have everything.
    (Inno's unofficial language files are staged at packaging time, not here, so
    they're present on CI too - which doesn't pass this switch.)

.PARAMETER BuildMsi
    Also build the MSI with Advanced Installer. Off by default to match the
    workflow, where the MSI step is currently commented out. Requires a license.

.PARAMETER UpdateFeedUrl
    Appcast URL for in-app updates (WinSparkle). Needs -UpdatePublicKey, the
    base64 EdDSA key the updates are signed with. Empty: no updater.

.PARAMETER UpdateVersion
    The version the updater compares with the feed's (the workflow's
    update_version, e.g. 9.3.8rc.1). Default: the product version.

.PARAMETER SigningBundle
    Also write a tar at this path holding everything sign-package.ps1 needs
    to sign and package the build on a separate signing server: the install
    tree, the desktop-apps packaging scripts + Inno project, the VC++ redist
    and a manifest (signing-bundle.json) with version/arch/target/names.
    Written before the (unsigned) packaging steps, so it works together with
    -SkipPackaging.

.EXAMPLE
    # Common content already at .\common, all tools installed:
    .\build-windows.ps1

.EXAMPLE
    # First-time machine: install everything, build common via Docker:
    .\build-windows.ps1 -InstallDeps -BuildCommon

.EXAMPLE
    # Point at a downloaded CI artifact:
    .\build-windows.ps1 -CommonDir C:\downloads\common-files
#>
[CmdletBinding()]
param(
    [string]$RepoRoot       = '',
    [string]$CommonDir      = '',                       # default: <RepoRoot>\common
    [switch]$BuildCommon,

    # Values that the workflow takes from its top-level env block.
    [string]$ProductVersion = '9.3.1',
    [string]$BuildNumber    = 'dev.1',
    [string]$Arch           = 'x64',
    [string]$Target         = 'standalone',
    [string]$CompanyName    = 'Euro-Office',
    [string]$ProductName    = 'DesktopEditors',
    [string]$WinSdkVersion  = '10.0.19041.0',
    [string]$VcToolsVersion = '',   # e.g. 14.44 = VS 2022 toolset; empty = newest installed

    # Tool locations / install knobs.
    [string]$VcpkgRoot      = $env:VCPKG_ROOT,
    [string]$CygwinRoot     = 'C:\cygwin64',
    [string]$InnoRoot       = "${env:ProgramFiles(x86)}\Inno Setup 6",
    [string]$SevenZipRoot   = 'C:\Program Files\7-Zip',
    [string]$AdvInstLicense = '',

    [switch]$InstallDeps,
    [switch]$BuildMsi,
    [switch]$SkipPackaging,
    [switch]$Ccache,                # compile through ccache (installs it) instead of sccache
    [string]$SigningBundle  = '',
    [string]$UpdateFeedUrl  = '',
    [string]$UpdatePublicKey = '',
    [string]$UpdateVersion  = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # speeds up Invoke-WebRequest

# Match the workflow env.
$env:PYTHONUTF8 = '1'

# This script lives at <repo>\build\windows\, but the build must run from the
# repo root (where the workflow operates). Derive the root from the script's
# own location so it works regardless of the current directory; -RepoRoot
# still overrides.
if (-not $RepoRoot) {
    if ($PSScriptRoot) {
        $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    } else {
        $RepoRoot = (Get-Location).Path
    }
}

if (-not $CommonDir) { $CommonDir = Join-Path $RepoRoot 'common' }
$VersionFull = "$ProductVersion.0"            # make.ps1 wants a 4-part System.Version
$InstallDir  = Join-Path $RepoRoot 'desktopeditors'
$PackageDir  = Join-Path $RepoRoot 'desktop-apps\package'

# Mirror the Dockerfile's ENV block. Process-scoped, so cmake/ninja and the
# packaging scripts all inherit them.
$env:PRODUCT_VERSION      = $ProductVersion
$env:BUILD_NUMBER         = $BuildNumber
$env:ABOUT_PAGE_APP_NAME  = "$ProductName"

# ───────────────────────────── helpers ──────────────────────────────────────
. (Join-Path $PSScriptRoot 'packaging-helpers.ps1')

function Get-VsInstallPath {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found - is Visual Studio 2022 installed?" }
    $p = & $vswhere -latest -products * `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
            -property installationPath
    if (-not $p) { throw "No Visual Studio install with the C++ x64 toolset was found." }
    return $p
}

# Run vcvars in a child cmd and import the resulting environment into THIS
# PowerShell process. vcvars only prepends MSVC/SDK dirs, so it preserves the
# deterministic PATH ordering we set up below (native tools > Cygwin > rest).
function Import-VcVars([string]$Arch, [string]$SdkVersion, [string]$VcToolsVersion) {
    $batName = switch ($Arch) {
        'x86'   { 'vcvars32.bat' }
        'arm64' { 'vcvarsarm64.bat' }   # native arm64 host (windows-11-arm)
        default { 'vcvars64.bat' }
    }
    $vcvars  = Join-Path (Get-VsInstallPath) "VC\Auxiliary\Build\$batName"
    if (-not (Test-Path $vcvars)) { throw "vcvars not found at $vcvars" }

    $verArg = if ($VcToolsVersion) { "-vcvars_ver=$VcToolsVersion" } else { '' }
    $out = & cmd /c "`"$vcvars`" $SdkVersion $verArg 2>&1 && echo __VCVARS_OK__ && set"
    $marker = [Array]::FindIndex([string[]]$out, [Predicate[string]]{ param($l) $l.Trim() -eq '__VCVARS_OK__' })
    if ($marker -lt 0) {
        $out | Write-Host
        throw "vcvars failed ($batName $SdkVersion $verArg) - see its output above."
    }
    foreach ($line in $out[($marker + 1)..($out.Count - 1)]) {
        $i = $line.IndexOf('=')
        if ($i -gt 0) {
            [Environment]::SetEnvironmentVariable($line.Substring(0, $i), $line.Substring($i + 1), 'Process')
        }
    }
    if (-not $env:VCINSTALLDIR) { throw "vcvars import failed (VCINSTALLDIR empty)." }
    Write-Host "Imported MSVC environment from $batName (SDK $SdkVersion, tools $env:VCToolsVersion)."
}

# ───────────────────────── 0. sanity checks ─────────────────────────────────
Write-Step "0. Validating repository layout"
Push-Location $RepoRoot
try {
    foreach ($p in @('desktop-apps\win-linux\CMakeLists.txt', 'core\vcpkg.json', 'build\docker-bake.hcl')) {
        if (-not (Test-Path (Join-Path $RepoRoot $p))) {
            throw "Expected '$p' under RepoRoot. Run from the repo root and make sure submodules are checked out (git submodule update --init --recursive)."
        }
    }
    Write-Host "RepoRoot : $RepoRoot"
    Write-Host "CommonDir: $CommonDir"

    # ──────────────────── 1. install dependencies (optional) ────────────────
    if ($InstallDeps) {
        Write-Step "1. Installing dependencies"

        # 1a. Cygwin -> C:\cygwin64 (NOT added to PATH; we order PATH ourselves).
        if (Test-Path (Join-Path $CygwinRoot 'bin\bash.exe')) {
            Write-Host "Cygwin already present at $CygwinRoot - skipping."
        } else {
            Write-Host "Installing Cygwin to $CygwinRoot ..."
            $setup = Join-Path $env:TEMP 'cygwin-setup-x86_64.exe'
            Invoke-WebRequest 'https://www.cygwin.com/setup-x86_64.exe' -OutFile $setup
            $pkgs = 'automake,cmake,make,git,python3,python3-devel'
            $args = @('-q','-n','-N','-d','-B',
                      '-R', $CygwinRoot,
                      '-s','https://mirrors.kernel.org/sourceware/cygwin/',
                      '-l', (Join-Path $env:TEMP 'cygwin-pkgs'),
                      '-P', $pkgs)
            Start-Process -FilePath $setup -ArgumentList $args -Wait -NoNewWindow
        }

        # 1b. Windows 10 SDK + MSVC v141 toolset + ATL + MFC (x86 & x64).
        #Write-Host "Adding Win10 SDK 19041 + VC v141 + ATL + MFC ..."
        #$vsInstaller = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vs_installer.exe"
        #$installPath = Get-VsInstallPath
        #& $vsInstaller modify `
        #    --installPath $installPath `
        #    --add Microsoft.VisualStudio.Component.Windows10SDK.19041 `
        #    --add Microsoft.VisualStudio.Component.VC.v141.x86.x64 `
        #    --add Microsoft.VisualStudio.Component.VC.v141.ATL `
        #    --add Microsoft.VisualStudio.Component.VC.v141.MFC `
        #    --quiet --norestart --force
        #if ($LASTEXITCODE -notin @(0, 3010)) {
        #    Write-Warning "vs_installer returned $LASTEXITCODE - components may already be installed, continuing."
        #}

        # 1c. Packaging tools via Chocolatey.
        if (Get-Command choco -ErrorAction SilentlyContinue) {
            choco install innosetup --version=6.2.2 -y --no-progress
            choco install 7zip -y --no-progress
            if ($BuildMsi) {
                choco install advanced-installer -y --no-progress
                if ($AdvInstLicense) {
                    $ai    = "${env:ProgramFiles(x86)}\Caphyon\Advanced Installer*\bin\x86\AdvancedInstaller.com"
                    $aiExe = (Get-Item $ai | Select-Object -First 1).FullName
                    & $aiExe /RegisterCI $AdvInstLicense
                }
            }
        } else {
            Write-Warning "Chocolatey not found - skipping Inno Setup / 7-Zip / Advanced Installer install. Install them manually or install choco first."
        }

        # 1d. aqtinstall (Qt installer) via pip.
        Write-Host "Installing aqtinstall via pip ..."
        python -m pip install --upgrade --break-system-packages aqtinstall
        Assert-LastExit "pip install aqtinstall"
    }

    # ───────────────── 2. obtain the Linux-built common content ──────────────
    Write-Step "2. Resolving 'common' editors content"
    if ($BuildCommon) {
        Write-Host "Building common content with Docker (this is slow) ..."
        if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
            throw "-BuildCommon requires Docker Desktop on PATH (Linux containers)."
        }
        # The bake graph reads these (euro-office brand needs no Nextcloud creds).
        $env:PRODUCT_VERSION = $ProductVersion
        $env:BUILD_NUMBER    = $BuildNumber
        $env:BUILD_ROOT      = '/package'
        $env:NUGET_CACHE     = 'local'

        Push-Location (Join-Path $RepoRoot 'build')
        try {
            docker buildx bake -f docker-bake.hcl desktop-common `
                --set "desktop-common.tags=desktop-common:local" `
                --set "desktop-common.output=type=docker" `
                --set "*.context=.."
            Assert-LastExit "docker bake"
        } finally { Pop-Location }

	if (Test-Path $CommonDir) { Remove-Item $CommonDir -Recurse -Force }
	New-Item -ItemType Directory -Force -Path $CommonDir | Out-Null

	docker create --name eo_common_tmp desktop-common:local true | Out-Null
	$paths = '/index.html','/editors','/converter','/providers','/dictionaries','/fonts'
	foreach ($p in $paths) {
    		docker cp "eo_common_tmp:$p" $CommonDir
    		Assert-LastExit "docker cp $p"
	}
        docker rm eo_common_tmp | Out-Null
    }

    if (-not (Test-Path (Join-Path $CommonDir 'index.html')) -or
        -not (Test-Path (Join-Path $CommonDir 'editors'))) {
        throw @"
Common content not found at: $CommonDir
Expected '$CommonDir\index.html' and '$CommonDir\editors\'.
Either download the 'common-files' CI artifact and pass -CommonDir, or rerun with -BuildCommon.
"@
    }
    Write-Host "Common content OK."

    # ─────────── 3. copy login-page assets into place (workflow step) ────────
    Write-Step "3. Copying common files into the loginpage deploy folder"
    $dest = Join-Path $RepoRoot 'desktop-apps\common\loginpage\deploy'
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item (Join-Path $CommonDir 'index.html')                 (Join-Path $dest 'index.html')     -Force
    Copy-Item (Join-Path $CommonDir 'editors\webext\noconnect.html') (Join-Path $dest 'noconnect.html') -Force

    # ─────────── 4. deterministic PATH (native tools > Cygwin > rest) ────────
    #
    # Why: parts of the native build (e.g. ICU pulled in through vcpkg) shell
    # out to Cygwin's bash/make/sh, but the build BREAKS if perl/python/git/
    # cmake resolve to Cygwin copies. So we front-load the Windows-native dirs
    # for those four, then Cygwin's bin (so bash/sh/make are Cygwin's, not Git's
    # MSYS ones), then the rest of PATH.
    Write-Step "4. Setting up PATH ordering + CYGWIN_ROOT"
    $nativeDirs = @()
    foreach ($tool in 'perl','python','git','cmake') {
        $cmd = Get-Command $tool -ErrorAction SilentlyContinue
        if ($cmd -and ($cmd.Source -notlike "$CygwinRoot\*")) {
            $dir = Split-Path $cmd.Source
            # Git\bin also ships bash.exe/sh.exe which would shadow Cygwin's;
            # the sibling Git\cmd has only the git launcher, so prefer it.
            if ($tool -eq 'git' -and $dir -like '*\Git\bin') {
                $cmdDir = Join-Path (Split-Path $dir) 'cmd'
                if (Test-Path (Join-Path $cmdDir 'git.exe')) { $dir = $cmdDir }
            }
            if ($nativeDirs -notcontains $dir) { $nativeDirs += $dir }
            Write-Host ("native {0,-8} -> {1}  (PATH dir: {2})" -f $tool, $cmd.Source, $dir)
        }
    }
    $env:PATH        = ($nativeDirs + "$CygwinRoot\bin" + $env:PATH) -join ';'
    $env:CYGWIN_ROOT = $CygwinRoot

    # ─────────────────────── 5. verify tool resolution ──────────────────────
    Write-Step "5. Verifying tool versions"
    foreach ($tool in 'perl','python','git','cmake') {
        $cmd = Get-Command $tool -ErrorAction SilentlyContinue
        if ($cmd) {
            Write-Host ("{0,-8} -> {1}" -f $tool, $cmd.Source)
            if ($cmd.Source -like "$CygwinRoot\*") { throw "ERROR: '$tool' resolves to the Cygwin copy at $($cmd.Source)." }
        } else {
            throw "ERROR: '$tool' not found in PATH."
        }
    }
    foreach ($tool in 'bash','sh','make') {
        $cmd = Get-Command $tool -ErrorAction SilentlyContinue
        if ($cmd) {
            Write-Host ("{0,-8} -> {1}" -f $tool, $cmd.Source)
            if ($cmd.Source -notlike "$CygwinRoot\*") { throw "ERROR: '$tool' resolves to a non-Cygwin copy at $($cmd.Source)." }
        } else {
            throw "ERROR: '$tool' not found in PATH (need Cygwin's)."
        }
    }
    $perlOut = (perl --version) -join ''
    if ($perlOut -match 'cygwin') { throw "ERROR: 'perl' is Cygwin Perl." }

    # ───────────────────────────── 6. vcpkg ─────────────────────────────────
    Write-Step "6. Setting up vcpkg"
    if ($VcpkgRoot -and (Test-Path (Join-Path $VcpkgRoot 'vcpkg.exe'))) {
        $env:VCPKG_ROOT = $VcpkgRoot
    } else {
        $VcpkgRoot = Join-Path $RepoRoot '.vcpkg'
        if (-not (Test-Path (Join-Path $VcpkgRoot 'vcpkg.exe'))) {
            if (-not (Test-Path $VcpkgRoot)) {
                git clone https://github.com/microsoft/vcpkg.git $VcpkgRoot
                Assert-LastExit "git clone vcpkg"
            }
            & (Join-Path $VcpkgRoot 'bootstrap-vcpkg.bat') -disableMetrics
            Assert-LastExit "bootstrap-vcpkg"
        }
        $env:VCPKG_ROOT = $VcpkgRoot
    }
    Write-Host "VCPKG_ROOT = $env:VCPKG_ROOT"
    Write-Host "NOTE: manifest mode pins versions via core\vcpkg.json's builtin-baseline. If a fresh vcpkg HEAD misbehaves, check out the baseline commit referenced there."

    # ─────────── load MSVC env (vcvars) on top of our ordered PATH ───────────
    Write-Step "Loading MSVC environment (vcvars)"
    Import-VcVars -Arch $Arch -SdkVersion $WinSdkVersion -VcToolsVersion $VcToolsVersion

    # ───────────────────────── 7. CMake Configure ───────────────────────────
    # Generator is Ninja (NOT the VS/MSBuild generator) on purpose: MSBuild
    # ignores CMAKE_<LANG>_COMPILER_LAUNCHER, Ninja honors it - that launcher
    # is how the compiler cache attaches. cl.exe is already on PATH from the
    # vcvars import above; the target arch follows vcvars (x64 via vcvars64).
    Write-Step "7. CMake Configure"
    $cmakeArgs = @(
        '-G', 'Ninja',
        '-DCMAKE_BUILD_TYPE=Release',
        "-DCMAKE_TOOLCHAIN_FILE=$($env:VCPKG_ROOT)\scripts\buildsystems\vcpkg.cmake",
        '-DVCPKG_MANIFEST_MODE=ON',
        '-DVCPKG_MANIFEST_DIR=core',
        "-DABOUT_PAGE_APP_NAME=$env:ABOUT_PAGE_APP_NAME",
        "-DEO_UPDATE_FEED_URL=$UpdateFeedUrl",
        "-DEO_UPDATE_PUBLIC_KEY=$UpdatePublicKey",
        "-DEO_UPDATE_VERSION=$(if ($UpdateVersion) { $UpdateVersion } else { $ProductVersion })"
    )
    # sccache caches MSVC object files by content hash and (with
    # SCCACHE_GHA_ENABLED=true) persists them in the GitHub Actions cache, so a
    # re-run recompiles only what changed. /Z7 embedded debug info is REQUIRED -
    # with separate PDBs (/Zi) sccache refuses to cache and you get zero hits.
    # Verify with `sccache --show-stats` after the build.
    # -Ccache: sccache can't cache core's files with precompiled headers (/Fp),
    # which are almost half of the build. Same settings as core's build.ps1.
    if ($Ccache) {
        & (Join-Path $PSScriptRoot 'install-ccache.ps1')
        $env:CCACHE_SLOPPINESS    = 'pch_defines,time_macros,include_file_mtime,include_file_ctime'
        $env:CCACHE_NOMSVC_UTF8   = 'true'      # some sources are not UTF-8
        $env:CCACHE_COMPILERCHECK = 'content'   # every runner installs its compiler again
        ccache --zero-stats
        Assert-LastExit "ccache"
        $cmakeArgs += @(
            '-DCMAKE_C_COMPILER_LAUNCHER=ccache',
            '-DCMAKE_CXX_COMPILER_LAUNCHER=ccache',
            '-DCMAKE_MSVC_DEBUG_INFORMATION_FORMAT=Embedded'
        )
    } elseif (Get-Command sccache -ErrorAction SilentlyContinue) {
        Write-Host "sccache detected - enabling compiler cache."
        $cmakeArgs += @(
            '-DCMAKE_C_COMPILER_LAUNCHER=sccache',
            '-DCMAKE_CXX_COMPILER_LAUNCHER=sccache',
            '-DCMAKE_MSVC_DEBUG_INFORMATION_FORMAT=Embedded'
        )
    } else {
        Write-Warning "sccache not found on PATH - building WITHOUT a compiler cache."
    }
    $cmakeArgs += 'desktop-apps/win-linux/'
    cmake @cmakeArgs
    Assert-LastExit "CMake configure"

    # ─────────────────────── 8. CMake Build + Install ───────────────────────
    # Single-config Ninja: build type comes from CMAKE_BUILD_TYPE, so no
    # --config here, and the MSBuild-only /p: flags are gone.
    Write-Step "8. CMake Build"
    if (Get-Command sccache -ErrorAction SilentlyContinue) { sccache --zero-stats | Out-Null }
    cmake --build . --parallel
    Assert-LastExit "CMake build"
    if ($Ccache) { ccache --show-stats --verbose }
    elseif (Get-Command sccache -ErrorAction SilentlyContinue) { sccache --show-stats }

    Write-Step "8b. CMake Install"
    cmake --install .
    Assert-LastExit "CMake install"

    # ─────────────── 9. overlay the common tree onto the install dir ────────
    # Mirror the entire common payload over the installed tree (matches the
    # workflow's robocopy). robocopy uses exit codes 0-7 for success and >=8
    # for real errors, so don't treat any nonzero code as failure - and reset
    # $LASTEXITCODE afterward so later Assert-LastExit checks aren't tripped.
    Write-Step "9. Overlaying common content onto the install dir"
    robocopy $CommonDir $InstallDir /E /IS /IT /NFL /NDL /NJH /NJS
    $rc = $LASTEXITCODE
    if ($rc -ge 8) { throw "robocopy overlay failed (exit $rc)." }
    $global:LASTEXITCODE = 0

    # converter\converter.manifest (the private "converter" SxS assembly) is
    # installed by CMake with the processorArchitecture of the build.
    $converter = Join-Path $InstallDir 'converter'

    # ─────────── 9b. generate fonts + slide-theme thumbnails ────────────────
    # allfontsgen builds the native AllFonts.js + font_selection.bin (in
    # converter\) AND the web AllFonts.js that doctrenderer loads via
    # DoctRenderer.config (editors\sdkjs\common\AllFonts.js). The web variant is
    # only emitted when --output-web is set - omit it and the file is silently
    # skipped, which makes allthemesgen's doctrenderer fault on first run.
    # allthemesgen then renders the slide-theme thumbnails through doctrenderer.
    # The generators run as native exes from converter\ and launch correctly
    # because cmake --install deployed converter.manifest. Both tools are deleted
    # afterward so they don't ship in the package.
    Write-Step "9b. Generate fonts and theme thumbnails"

    & "$converter\allfontsgen.exe" `
        --use-system=1 `
        "--input=$InstallDir\fonts" `
        "--input=$RepoRoot\core-fonts" `
        "--allfonts=$converter\AllFonts.js" `
        "--allfonts-web=$InstallDir\editors\sdkjs\common\AllFonts.js" `
        "--output-web=$InstallDir\editors\fonts" `
        "--selection=$converter\font_selection.bin"
    $genExit = $LASTEXITCODE

    # allfontsgen can exit 0 even when it wrote nothing, so verify the outputs
    # exist rather than trusting the exit code: both the native AllFonts.js and
    # the web one doctrenderer needs. Checking the web file guards against
    # regressing the --output-web omission that silently drops it.
    if ($genExit -ne 0 -or
        -not (Test-Path "$converter\AllFonts.js") -or
        -not (Test-Path "$InstallDir\editors\sdkjs\common\AllFonts.js")) {
        throw "allfontsgen failed (exit $genExit) or did not produce AllFonts.js (native + web)."
    }

    & "$converter\allthemesgen.exe" `
        "--converter-dir=$converter" `
        "--src=$InstallDir\editors\sdkjs\slide\themes" `
        "--allfonts=$converter\AllFonts.js" `
        "--output=$InstallDir\editors\sdkjs\common\Images"
    Assert-LastExit "allthemesgen"

    Remove-Item -Force "$converter\allfontsgen.exe", "$converter\allthemesgen.exe"

    if ($SigningBundle -or -not $SkipPackaging) {
        Write-Step "9c. Stage VC++ redistributable"
        Save-VcRedist $PackageDir $Arch
    }

    # ──────────────── 9d. bundle for the signing server ─────────────────────
    # Code signing happens off-GitHub (sign-package.ps1), and a signed
    # installer has to be built from already-signed binaries, so the signing
    # server re-runs make.ps1/make_zip.ps1/make_inno.ps1 itself. Ship it the
    # unpackaged install tree plus the packaging project, keeping repo-relative
    # paths: common.iss reaches into ..\common\license and
    # ..\..\win-linux\extras\projicons for the license and setup icon.
    if ($SigningBundle) {
        Write-Step "9d. Create signing bundle"
        $manifestPath = Join-Path $RepoRoot 'signing-bundle.json'
        [ordered]@{
            ProductVersion = $ProductVersion
            BuildNumber    = $BuildNumber
            Version        = $VersionFull
            Arch           = $Arch
            Target         = $Target
            CompanyName    = $CompanyName
            ProductName    = $ProductName
            GitCommit      = $(if ($env:GITHUB_SHA) { $env:GITHUB_SHA } else { (git -C $RepoRoot rev-parse HEAD) })
        } | ConvertTo-Json | Set-Content -Encoding ASCII $manifestPath

        # Only the Windows packaging inputs - no previous build\ / zip\ output
        # and no installers except the staged vc_redist.
        $pkgFiles = @(Get-ChildItem $PackageDir -File -Filter '*.ps1') +
                    @(Get-ChildItem (Join-Path $PackageDir 'inno'), (Join-Path $PackageDir 'common') -File -Recurse |
                        Where-Object { $_.Extension -ne '.exe' -or $_.Name -eq "vc_redist.$Arch.exe" })
        $entries  = @('signing-bundle.json', 'desktopeditors',
                      'desktop-apps/win-linux/extras/projicons/res/icons/desktopeditors.ico')
        $entries += $pkgFiles | ForEach-Object {
            $_.FullName.Substring($RepoRoot.Length).TrimStart('\', '/').Replace('\', '/')
        }
        $listPath = Join-Path $env:TEMP 'signing-bundle.lst'
        [IO.File]::WriteAllText($listPath, ($entries -join "`n") + "`n")

        New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($SigningBundle))) | Out-Null
        & (Get-WindowsTar) -cf $SigningBundle -C $RepoRoot -T $listPath
        Assert-LastExit "tar signing bundle"
        Remove-Item -Force $manifestPath, $listPath
        Write-Host ("Signing bundle: {0} ({1:N0} MB)" -f $SigningBundle, ((Get-Item $SigningBundle).Length / 1MB))
    }

    # ───────────────────────── 10/11. packaging ─────────────────────────────
    if ($SkipPackaging) {
        Write-Step "Packaging skipped (-SkipPackaging). Build output is at: $InstallDir"
    } else {
        Push-Location $PackageDir
        try {
            Write-Step "10. Stage build (make.ps1)"
            .\make.ps1 `
                -Version     $VersionFull `
                -Arch        $Arch `
                -Target      $Target `
                -CompanyName $CompanyName `
                -ProductName $ProductName `
                -SourceDir   $InstallDir
            Assert-LastExit "make.ps1"

            Write-Step "11a. Build ZIP (make_zip.ps1)"
            $env:PATH = "$SevenZipRoot;$env:PATH"
            .\make_zip.ps1 -Version $VersionFull -Arch $Arch -Target $Target
            Assert-LastExit "make_zip.ps1"

            Write-Step "11b. Build Inno installer (make_inno.ps1)"
            # INNOPATH must point at the Inno Setup program directory.
            $env:INNOPATH = Get-InnoRoot $InnoRoot
            if (-not $env:INNOPATH) {
                throw "Inno Setup (iscc.exe) not found. Install it (run with -InstallDeps) or pass -InnoRoot."
            }
            Write-Host "INNOPATH=$env:INNOPATH"

            # common.iss references jrsoftware's unofficial translations, which
            # ship in no stock Inno install - stage them now (idempotent).
            Sync-InnoLanguages (Join-Path $env:INNOPATH 'Languages')

            # vc_redist.<arch>.exe was pre-staged in step 9c.
            .\make_inno.ps1 -Version $VersionFull -Arch $Arch -Target $Target
            Assert-LastExit "make_inno.ps1"

            Rename-WindowsPackages $PackageDir $CompanyName "$ProductVersion-$BuildNumber" $Arch | Out-Null

            if ($BuildMsi) {
                Write-Step "11c. Build MSI (make_advinst.ps1)"
                $aiRoot = (Get-Item "${env:ProgramFiles(x86)}\Caphyon\Advanced Installer*").FullName
                $env:ADVINSTPATH = Join-Path $aiRoot 'bin\x86'
                .\make_advinst.ps1 -Version $VersionFull -Arch $Arch
                Assert-LastExit "make_advinst.ps1"
            }
        } finally { Pop-Location }

        Write-Step "DONE - artifacts:"
        Write-Host "  ZIP : $PackageDir\zip\*.zip"
        Write-Host "  EXE : $PackageDir\inno\*.exe"
        if ($BuildMsi) { Write-Host "  MSI : $PackageDir\advinst\*.msi" }
    }
}
finally {
    Close-StepGroup
    Pop-Location
}