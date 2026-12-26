<#
.SYNOPSIS
  Rebuild VSCodium against the latest stable VS Code.

.DESCRIPTION
  Run this from anywhere (or double-click update_vscodium.cmd). It:

    1. Resolves the latest stable VS Code (update.code.visualstudio.com,
       falling back to the GitHub releases/latest API).
    2. If already on that version, exits without doing anything (use -Force
       to rebuild anyway).
    3. Backs up the current customization patch and the local VSCodium
       wrapper fixes into .\patches\ (outside the vscode repo, so a checkout
       of a new upstream tag cannot delete them).
    4. Shallow-fetches the new VS Code tag, checks out a fresh
       port-<version> branch from the pristine tag, and applies the
       customization patch (plain `git apply`, falling back to `--3way`).
       On conflict it RESTORES the previous patched tree and build.env and
       exits with code 2 listing the conflicting files - no broken build
       is ever started.
    5. Restamps release numbers, writes vscodium\dev\build.env, resolves
       the Node version required by the new VS Code (.nvmrc) from
       ..\tools (downloading the official zip there if it is missing),
       then runs ./run_build.sh (./dev/build.sh -s -p, MSI/WiX disabled).
    6. Verifies the installer + portable ZIP (existence, size, 7-Zip
       integrity test, VSCodium.exe file version), regenerates
       .\patches\customizations-<version>.patch for the next update, and
       refreshes BUILD_INFO.txt.

  VSCodium master's own patch set still targets an older VS Code, which is
  why the customizations are carried as a single ported patch instead of
  running ./dev/build.sh -l. The wrapper scripts (build.sh,
  prepare_vscode.sh, undo_telemetry.sh) are kept frozen at the known-good
  commit unless -UpdateVscodium is given.

  NOTE: step 4 discards uncommitted changes inside vscodium\vscode (those
  are build mutations from prepare_vscode.sh, not source). Do not keep
  hand edits there - put them in the customization patch instead.

.PARAMETER Version
  Pin a specific VS Code version instead of resolving the latest.

.PARAMETER Commit
  Optional commit override for the pinned version.

.PARAMETER Force
  Rebuild even when already on the latest VS Code.

.PARAMETER DryRun
  Resolve the latest version and print what would happen, changing nothing.

.PARAMETER PortOnly
  Port the customizations and write dev\build.env, but skip the build.

.PARAMETER UpdateVscodium
  Also fast-forward the vscodium wrapper repo to origin/master and
  re-apply the saved wrapper fixes. On any failure the previous wrapper
  state is restored and the VS Code update continues with the old wrapper.

.PARAMETER Workspace
  Build folder (default: the folder containing this script).

.EXAMPLE
  .\update_vscodium.ps1
  .\update_vscodium.ps1 -DryRun
  .\update_vscodium.ps1 -Force
  .\update_vscodium.ps1 -Version 1.152.0 -PortOnly
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$Commit = '',
    [switch]$Force,
    [switch]$DryRun,
    [switch]$PortOnly,
    [switch]$UpdateVscodium,
    [string]$Workspace = ''
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# ------------------------------------------------------------------ paths
if (-not $Workspace) {
    $Workspace = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
}
$Vscodium = Join-Path $Workspace 'vscodium'
$Vscode   = Join-Path $Vscodium 'vscode'
$BuildEnv = Join-Path $Vscodium 'dev\build.env'
$PatchDir = Join-Path $Workspace 'patches'
$ToolsRoot = Join-Path (Split-Path $Workspace -Parent) 'tools'
if (-not (Test-Path $ToolsRoot)) { $ToolsRoot = Join-Path $Workspace 'tools' }

$Git = if (Test-Path 'C:\Program Files\Git\cmd\git.exe') {
    'C:\Program Files\Git\cmd\git.exe'
} else { (Get-Command git -ErrorAction Stop).Source }
$Bash = if (Test-Path 'C:\Program Files\Git\bin\bash.exe') {
    'C:\Program Files\Git\bin\bash.exe'
} else { (Get-Command bash -ErrorAction Stop).Source }

# ---------------------------------------------------------------- helpers
function Invoke-Git {
    param([Parameter(Mandatory)][string]$Repo,
          [Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
    & $Git -C $Repo @GitArgs
    if ($LASTEXITCODE -ne 0) { throw "git -C $Repo $($GitArgs -join ' ') failed (exit $LASTEXITCODE)" }
}
function Invoke-GitOutput {
    param([Parameter(Mandatory)][string]$Repo,
          [Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
    $out = & $Git -C $Repo @GitArgs
    if ($LASTEXITCODE -ne 0) { throw "git -C $Repo $($GitArgs -join ' ') failed (exit $LASTEXITCODE)" }
    return (($out | Out-String).Trim())
}
function Read-BuildEnvValue([string]$name) {
    if (-not (Test-Path $BuildEnv)) { return '' }
    $m = Select-String -Path $BuildEnv -Pattern ('^\s*' + $name + '=("*)(.*?)\1\s*$') | Select-Object -Last 1
    if ($m) { return $m.Matches[0].Groups[2].Value }
    return ''
}
function Get-LatestVsCode {
    try {
        $u = Invoke-RestMethod 'https://update.code.visualstudio.com/api/update/win32-x64/stable/latest' -TimeoutSec 30
        if ($u.productVersion) { return @{ Version = $u.productVersion; Commit = $u.version } }
    } catch { Write-Warning "update API failed: $($_.Exception.Message)" }
    $rel = Invoke-RestMethod 'https://api.github.com/repos/microsoft/vscode/releases/latest' `
        -Headers @{ 'User-Agent' = 'vscodium-update-script' } -TimeoutSec 30
    return @{ Version = $rel.tag_name; Commit = $rel.target_commitish }
}
function Restore-PreviousVscode([string]$prevHead, [string]$prevBuildEnvRaw) {
    Write-Warning "Restoring previous patched tree ($prevHead)..."
    try {
        & $Git -C $Vscode reset --hard -q $prevHead | Out-Null
        & $Git -C $Vscode clean -fd -e node_modules | Out-Null
        if ($prevBuildEnvRaw) {
            Set-Content -LiteralPath $BuildEnv -Value $prevBuildEnvRaw -Encoding ascii
        }
    } catch {
        Write-Warning "Restore failed: $($_.Exception.Message). Previous HEAD was $prevHead - restore manually."
    }
}
function Resolve-NodeDir([string]$required, [string]$pinnedPnpm) {
    $dir = Join-Path $ToolsRoot "node-v$required-win-x64"
    if (Test-Path (Join-Path $dir 'node.exe')) { return $dir }
    if (-not $required) { throw 'No Node version required by this VS Code (.nvmrc missing).' }
    Write-Host "   Node $required not in $ToolsRoot - downloading official zip..."
    $zip = Join-Path $ToolsRoot "node-v$required-win-x64.zip"
    Invoke-WebRequest "https://nodejs.org/dist/v$required/node-v$required-win-x64.zip" -OutFile $zip -TimeoutSec 600
    $sevenZip = Join-Path $ToolsRoot 'bin\7z.exe'
    if (-not (Test-Path $sevenZip)) { throw "7-Zip not found at $sevenZip (needed to extract Node)." }
    & $sevenZip x -y "-o$ToolsRoot" $zip | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path (Join-Path $dir 'node.exe'))) {
        throw "Failed to extract Node $required to $dir"
    }
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    # The official zip ships corepack but not pnpm; activate the pinned one.
    if (-not (Test-Path (Join-Path $dir 'pnpm.cmd'))) {
        try {
            & (Join-Path $dir 'corepack.cmd') enable
            & (Join-Path $dir 'corepack.cmd') prepare "pnpm@$pinnedPnpm" --activate
        } catch { Write-Warning "corepack pnpm activation failed: $($_.Exception.Message)" }
        if (-not (Test-Path (Join-Path $dir 'pnpm.cmd'))) {
            & (Join-Path $dir 'npm.cmd') install -g "pnpm@$pinnedPnpm" | Out-Null
        }
    }
    if (-not (Test-Path (Join-Path $dir 'pnpm.cmd'))) {
        throw "pnpm not available in $dir after install - install pnpm there manually."
    }
    return $dir
}

# ------------------------------------------------------------- prerequisites
foreach ($req in @($Git, $Bash)) { if (-not (Test-Path $req)) { throw "Required tool not found: $req" } }
if (-not (Get-Command python -ErrorAction SilentlyContinue)) { throw 'python not on PATH (need Python 3.11).' }
if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) { Write-Warning 'cargo not on PATH - CLI build may fail.' }
if (-not (Test-Path (Join-Path $ToolsRoot 'bin\7z.exe'))) { Write-Warning 'tools\bin\7z.exe not found - portable ZIP step will fail.' }
if (-not (Test-Path (Join-Path $ToolsRoot 'bin\jq.exe'))) { Write-Warning 'tools\bin\jq.exe not found - build scripts need jq on PATH.' }
if (-not (Test-Path $Vscode)) { throw "No vscode checkout at $Vscode - run the initial build first." }
New-Item -ItemType Directory -Force $PatchDir | Out-Null

# local commit identity for the vscode repo (only if unset)
if (-not (Invoke-GitOutput $Vscode config user.email)) {
    & $Git -C $Vscode config user.email 'build@localhost' | Out-Null
    & $Git -C $Vscode config user.name 'VSCodium Local Build' | Out-Null
}

# ---------------------------------------------------------- 1. latest version
Write-Host '== 1. Resolving latest stable VS Code ==' -ForegroundColor Cyan
$latestVer = $Version; $latestCmt = $Commit
if (-not $latestVer) {
    $resolved = Get-LatestVsCode
    $latestVer = $resolved.Version
    if (-not $latestCmt) { $latestCmt = $resolved.Commit }
}
$currentVer   = Read-BuildEnvValue 'MS_TAG'
$currentStamp = Read-BuildEnvValue 'RELEASE_VERSION'
Write-Host "   latest stable : $latestVer"
Write-Host "   build commit  : $(if ($latestCmt) { $latestCmt } else { '<resolve from tag>' })"
Write-Host "   current build : $(if ($currentVer) { $currentVer } else { '<none>' }) (release $currentStamp)"

if (-not $Force -and $currentVer -and $currentVer -eq $latestVer) {
    Write-Host 'Already on the latest VS Code. Use -Force to rebuild anyway.' -ForegroundColor Green
    exit 0
}

# ---------------------------------------------------------- 2. back up state
Write-Host '== 2. Backing up current patch + wrapper fixes ==' -ForegroundColor Cyan
if ($currentVer) {
    # Back up from HEAD, not the working tree: undo_telemetry.sh rewrites
    # data.microsoft.com URLs inside the patch file itself during a build,
    # corrupting the working-tree copy. The committed copy is clean.
    $unixVscode = '/' + $Vscode.Substring(0, 1).ToLower() + ($Vscode.Substring(2) -replace '\\', '/')
    $unixBackup = '/' + $Workspace.Substring(0, 1).ToLower() + ($Workspace.Substring(2) -replace '\\', '/') + "/patches/customizations-$currentVer.patch"
    & $Bash -c "git -C '$unixVscode' show 'HEAD:vscodium-build/customizations-$currentVer.patch' > '$unixBackup' 2>/dev/null"
    if ($LASTEXITCODE -eq 0 -and (Test-Path (Join-Path $PatchDir "customizations-$currentVer.patch"))) {
        Write-Host "   saved: patches\customizations-$currentVer.patch (from HEAD)"
    } else {
        Write-Warning "no committed customization patch for $currentVer - porting will reuse the latest patch in .\patches"
    }
}
& $Git -C $Vscodium diff > (Join-Path $PatchDir 'vscodium-wrapper.patch')

if ($DryRun) {
    $now = Get-Date
    Write-Host '' -ForegroundColor Yellow
    Write-Host "DRY RUN. Would do:" -ForegroundColor Yellow
    Write-Host "  git fetch --depth 1 origin tag $latestVer (or commit $latestCmt)"
    Write-Host "  git checkout -B port-$latestVer <that ref>; git apply customizations-*.patch"
    Write-Host "  restamp -> release $latestVer$($now.DayOfYear * 24 + $now.Hour) and write dev\build.env"
    Write-Host "  resolve Node from .nvmrc in $ToolsRoot, then ./run_build.sh (build.log)"
    Write-Host "  verify vscodium\assets\*-$latestVer* installer + portable zip"
    exit 0
}

# ------------------------------------------ 3. optional wrapper fast-forward
if ($UpdateVscodium) {
    Write-Host '== 3. Fast-forwarding vscodium wrapper ==' -ForegroundColor Cyan
    $wrapperHead = Invoke-GitOutput $Vscodium rev-parse HEAD
    try {
        Invoke-Git $Vscodium fetch origin master
        Invoke-Git $Vscodium merge --ff-only origin/master
        Invoke-Git $Vscodium apply --3way (Join-Path $PatchDir 'vscodium-wrapper.patch')
        & $Git -C $Vscodium diff > (Join-Path $PatchDir 'vscodium-wrapper.patch')
        Write-Host '   wrapper updated and fixes re-applied.'
    } catch {
        Write-Warning "Wrapper update failed ($($_.Exception.Message)) - restoring previous wrapper."
        try {
            & $Git -C $Vscodium reset --hard -q $wrapperHead | Out-Null
            & $Git -C $Vscodium apply (Join-Path $PatchDir 'vscodium-wrapper.patch') | Out-Null
        } catch { Write-Warning "Wrapper restore also failed: $($_.Exception.Message)" }
    }
}

# ------------------------------------------------ 4. fetch + port (restore on failure)
Write-Host '== 4. Fetching upstream baseline and porting customizations ==' -ForegroundColor Cyan
$prevHead = Invoke-GitOutput $Vscode rev-parse HEAD
$prevBuildEnvRaw = if (Test-Path $BuildEnv) { Get-Content -Raw $BuildEnv } else { '' }
$baseRef = $null
try {
    try {
        Invoke-Git $Vscode fetch --depth 1 --force origin "refs/tags/${latestVer}:refs/tags/${latestVer}"
        $baseRef = "refs/tags/$latestVer"
    } catch {
        if (-not $latestCmt) { throw "tag $latestVer not found and no commit given; pass -Version/-Commit" }
        Invoke-Git $Vscode fetch --depth 1 origin $latestCmt
        $baseRef = $latestCmt
    }
    $baseCommit = Invoke-GitOutput $Vscode rev-parse $baseRef
    if (-not $latestCmt) { $latestCmt = $baseCommit }

    # Discard build mutations, then start from the pristine tag.
    Invoke-Git $Vscode reset --hard -q HEAD
    Invoke-Git $Vscode clean -fd -e node_modules
    Invoke-Git $Vscode checkout -q -B "port-$latestVer" $baseRef

    $patchFile = $null
    $preferred = Join-Path $PatchDir "customizations-$latestVer.patch"
    if (Test-Path $preferred) {
        $patchFile = Get-Item $preferred
    } else {
        $patchFile = Get-ChildItem $PatchDir -Filter 'customizations-*.patch' |
            Sort-Object Name | Select-Object -Last 1
    }
    if (-not $patchFile) { throw "no customization patch found in $PatchDir" }
    Write-Host "   using patch: $($patchFile.Name)"

    $applied = $false
    & $Git -C $Vscode apply --check $patchFile.FullName
    if ($LASTEXITCODE -eq 0) {
        & $Git -C $Vscode apply $patchFile.FullName
        $applied = ($LASTEXITCODE -eq 0)
    }
    if (-not $applied) {
        & $Git -C $Vscode apply --3way $patchFile.FullName
        $applied = ($LASTEXITCODE -eq 0)
    }
    if (-not $applied) {
        $conflicts = @(& $Git -C $Vscode diff --name-only --diff-filter=U) +
                     @(& $Git -C $Vscode status --short | Where-Object { $_ -match '^(UU|AA|DD|AU|UA|DU|UD)' })
        Restore-PreviousVscode $prevHead $prevBuildEnvRaw
        Write-Host '' -ForegroundColor Red
        Write-Host "PORT DID NOT APPLY CLEANLY onto $latestVer - previous tree restored, no build started." -ForegroundColor Red
        if ($conflicts) {
            Write-Host 'Conflicting files (resolve by hand, then rerun):' -ForegroundColor Red
            $conflicts | Select-Object -Unique | ForEach-Object { Write-Host "  $_" }
        }
        exit 2
    }
    Invoke-Git $Vscode add -A
    Invoke-Git $Vscode commit -q -m "port VSCodium customizations onto VS Code $latestVer (automated re-port)"

    # Restamp: replace the previous release stamp and any <newTag><digits>
    # stamp left in the patch, in tracked files (never in the patch itself).
    $now = Get-Date
    $release = "$latestVer$($now.DayOfYear * 24 + $now.Hour)"
    $filesToStamp = @()
    if ($currentStamp) {
        $filesToStamp += @(& $Git -C $Vscode grep -l --fixed-strings $currentStamp -- . 2>$null)
    }
    $escapedTag = [regex]::Escape($latestVer)
    $filesToStamp += @(& $Git -C $Vscode grep -l -E "${escapedTag}[0-9]{4,5}" -- . 2>$null)
    foreach ($f in ($filesToStamp | Where-Object { $_ } | Sort-Object -Unique)) {
        if ($f -match '^vscodium-build/customizations-.*\.patch$') { continue }
        $p = Join-Path $Vscode ($f -replace '/', '\')
        $c = Get-Content -Raw -LiteralPath $p
        if (-not $c) { continue }
        $new = $c
        if ($currentStamp) { $new = $new.Replace($currentStamp, $release) }
        $new = [regex]::Replace($new, "${escapedTag}[0-9]{4,5}", $release)
        if ($new -ne $c) {
            Set-Content -LiteralPath $p -Value $new -NoNewline
            Write-Host "   restamped: $f"
        }
    }
    if (Invoke-GitOutput $Vscode status --porcelain) {
        Invoke-Git $Vscode add -A
        Invoke-Git $Vscode commit -q -m "release stamps -> $release"
    }

    $head = Invoke-GitOutput $Vscode rev-parse HEAD
    @(
        "MS_TAG=`"$latestVer`""
        "MS_COMMIT=`"$latestCmt`""
        "RELEASE_VERSION=`"$release`""
        "BUILD_SOURCEVERSION=`"$head`""
    ) | Set-Content -Encoding ascii $BuildEnv
    Write-Host "   dev\build.env: MS_TAG=$latestVer RELEASE_VERSION=$release"
} catch {
    if ($_.Exception.Message -match 'PORT DID NOT APPLY') { throw }
    Restore-PreviousVscode $prevHead $prevBuildEnvRaw
    throw
}

if ($PortOnly) {
    Write-Host "Ported onto VS Code $latestVer (release $release). Use without -PortOnly to build." -ForegroundColor Green
    exit 0
}

# ---------------------------------------------------------- 5. build
Write-Host '== 5. Building (./run_build.sh -> ./dev/build.sh -s -p) ==' -ForegroundColor Cyan
$requiredNode = ''
if (Test-Path (Join-Path $Vscode '.nvmrc')) { $requiredNode = ((Get-Content (Join-Path $Vscode '.nvmrc') -First 1).Trim()) }
$pinnedPnpm = '12.26.0'
try {
    $pkg = Get-Content -Raw (Join-Path $Vscode 'package.json') | ConvertFrom-Json
    if ($pkg.packageManager -match '^pnpm@(.+)$') { $pinnedPnpm = $Matches[1] }
} catch { Write-Warning "could not read packageManager pin: $($_.Exception.Message)" }
$nodeDir = Resolve-NodeDir $requiredNode $pinnedPnpm
$env:PATH = "$nodeDir;$(Join-Path $ToolsRoot 'bin');" +
    "$env:LOCALAPPDATA\Programs\Python\Python311;$env:LOCALAPPDATA\Programs\Python\Python311\Scripts;" +
    "$env:USERPROFILE\.cargo\bin;$env:LOCALAPPDATA\Programs\Inno Setup 6;$env:PATH"
Write-Host "   node: $($nodeDir) ($(& (Join-Path $nodeDir 'node.exe') --version))  pnpm: $(& (Join-Path $nodeDir 'pnpm.cmd') --version)"

$unixRoot = '/' + $Workspace.Substring(0, 1).ToLower() + ($Workspace.Substring(2) -replace '\\', '/')
& $Bash -lc "cd '$unixRoot' && ./run_build.sh"
if ($LASTEXITCODE -ne 0) { throw "build failed (exit $LASTEXITCODE) - inspect $Workspace\build.log" }

# ---------------------------------------------------------- 6. verify
Write-Host '== 6. Verifying artifacts ==' -ForegroundColor Cyan
$assets = Join-Path $Vscodium 'assets'
$required = @(
    "VSCodiumUserSetup-x64-$release.exe",
    "VSCodiumSetup-x64-$release.exe",
    "VSCodium-win32-x64-$release.zip"
)
foreach ($name in $required) {
    $p = Join-Path $assets $name
    if (-not (Test-Path $p)) { throw "missing artifact: $p" }
    $sizeMB = (Get-Item $p).Length / 1MB
    if ($sizeMB -lt 10) { throw "artifact suspiciously small: $p ($sizeMB MB)" }
    Write-Host "   OK $name ($([math]::Round($sizeMB, 1)) MB)"
}
& (Join-Path $ToolsRoot 'bin\7z.exe') t (Join-Path $assets "VSCodium-win32-x64-$release.zip") | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'portable ZIP failed 7-Zip integrity test.' }
$exeVersion = (Get-Item (Join-Path $Vscodium "VSCode-win32-x64\VSCodium.exe")).VersionInfo.ProductVersion
if ($exeVersion -ne $release) { Write-Warning "VSCodium.exe ProductVersion is $exeVersion, expected $release" }
else { Write-Host "   VSCodium.exe ProductVersion: $exeVersion" }

# ---------------------------------------------------------- 7. record for next update
Write-Host '== 7. Recording new customization patch + BUILD_INFO ==' -ForegroundColor Cyan
$unixVscode = '/' + $Vscode.Substring(0, 1).ToLower() + ($Vscode.Substring(2) -replace '\\', '/')
$unixPatch = '/' + $Workspace.Substring(0, 1).ToLower() + ($Workspace.Substring(2) -replace '\\', '/') + "/patches/customizations-$latestVer.patch"
& $Bash -c "git -C '$unixVscode' diff --binary '$latestCmt' HEAD -- . ':!vscodium-build/customizations-*.patch' > '$unixPatch'"
if ($LASTEXITCODE -ne 0 -or -not (Test-Path (Join-Path $PatchDir "customizations-$latestVer.patch"))) {
    Write-Warning 'could not regenerate customization patch - previous patch in .\patches will be reused next time.'
}
$lines = @(
    "VSCodium build - $(Get-Date -Format 'dd MMM yyyy')"
    '============================'
    "VS Code (upstream):      $latestVer"
    "VS Code commit:          $latestCmt"
    "VSCodium release:        $release"
    "VSCodium repo:           $(Invoke-GitOutput $Vscodium rev-parse HEAD) (master)"
    'Build log:               build.log'
    ''
    'Artifacts (vscodium\assets\):'
)
foreach ($f in (Get-ChildItem $assets -File | Sort-Object Name)) {
    $h = (Get-FileHash $f.FullName -Algorithm SHA256).Hash
    $lines += ('  {0}  {1:N1} MB  SHA256 {2}' -f $f.Name, ($f.Length / 1MB), $h)
}
$lines | Set-Content -Encoding ascii (Join-Path $Workspace 'BUILD_INFO.txt')

Write-Host ''
Write-Host "Done: VSCodium $release from VS Code $latestVer." -ForegroundColor Green
Get-ChildItem $assets -File | Sort-Object LastWriteTime |
    ForEach-Object { '{0,12:N0} KB  {1}' -f ($_.Length / 1KB), $_.Name }
