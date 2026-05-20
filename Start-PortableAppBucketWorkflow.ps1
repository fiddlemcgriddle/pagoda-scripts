[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory)]
    [string]$AppName,

    [string]$DisplayName,

    [Parameter(Mandatory)]
    [string]$VersionLabel,

    [Parameter(Mandatory)]
    [string]$SourceFolder,

    [Parameter(Mandatory)]
    [string]$PrimaryExeRelative,

    [string]$SourcePackage,

    [string]$UnpackRoot,

    [string]$ToolsRoot = 'C:\Tools',

    [string]$LibraryRoot = 'C:\Library',

    [switch]$PromotePackageToRepo,

    [switch]$ArchiveUnpacked,

    [switch]$MovePackage,

    [switch]$MoveUnpacked,

    [switch]$AppendTrust,

    [switch]$WriteHashes,

    [switch]$OpenAfter,

    [switch]$Force,

    [switch]$AllowBroadUnpackRoot,

    [switch]$NoTranscript
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($DisplayName)) {
    $DisplayName = $AppName
}

$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$AppsRoot      = Join-Path $ToolsRoot 'apps'
$BinRoot       = Join-Path $ToolsRoot '_bin'
$AppRoot       = Join-Path $AppsRoot $AppName
$VersionRoot   = Join-Path $AppRoot "versions\$VersionLabel"
$CurrentLink   = Join-Path $AppRoot 'current'
$LauncherRoot  = Join-Path $AppRoot 'launchers'
$MetaRoot      = Join-Path $AppRoot 'meta'
$DocsRoot      = Join-Path $AppRoot 'docs'
$LogRoot       = Join-Path $AppRoot 'logs'
$ShortcutRoot  = Join-Path $AppRoot 'shortcuts'

$RepoSourceRoot     = Join-Path $LibraryRoot "Packages\repo\apps\$AppName\$VersionLabel\source"
$ArchiveRoot        = Join-Path $LibraryRoot "Packages\archives\apps\$AppName\$VersionLabel"
$ArchiveUnpackedRoot = Join-Path $ArchiveRoot "unpacked-$Stamp"
$ManifestRoot       = Join-Path $LibraryRoot "Packages\manifests\apps\$AppName"
$RunLogRoot         = Join-Path $LibraryRoot "Logs\Scripts\AppBucket\$AppName-portable-$Stamp"
$TrustHelper        = Join-Path $PSScriptRoot 'Add-AppBucketTrustLedgerEntry.ps1'

if (-not $UnpackRoot) {
    $UnpackRoot = Split-Path -Path $SourceFolder -Parent
}

function Write-Banner {
    param([string]$Title)

    Write-Host ""
    Write-Host "╔══════════════════════════════════════════════════════════════════════╗" -ForegroundColor DarkCyan
    Write-Host ("║ {0,-68} ║" -f $Title) -ForegroundColor Cyan
    Write-Host "╚══════════════════════════════════════════════════════════════════════╝" -ForegroundColor DarkCyan
}

function Write-Step {
    param([string]$Message, [ConsoleColor]$Color = 'Cyan')
    Write-Host ""
    Write-Host "▓▓ $Message" -ForegroundColor $Color
}

function Write-Ok {
    param([string]$Message)
    Write-Host "  [OK] $Message" -ForegroundColor Green
}

function Write-Warn2 {
    param([string]$Message)
    Write-Host "  [WARN] $Message" -ForegroundColor Yellow
}

function Write-Info2 {
    param([string]$Message)
    Write-Host "  [INFO] $Message" -ForegroundColor Gray
}

function Ensure-Directory {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
        Write-Verbose "Created directory: $Path"
    }
}

function Test-ReparsePoint {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return $false
    }

    $Item = Get-Item -LiteralPath $Path -Force
    return [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Set-SafeJunction {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Target
    )

    if (-not (Test-Path -LiteralPath $Target)) {
        throw "Junction target does not exist: $Target"
    }

    Ensure-Directory -Path (Split-Path -Path $Path -Parent)

    if (Test-Path -LiteralPath $Path) {
        if (Test-ReparsePoint -Path $Path) {
            Remove-Item -LiteralPath $Path -Force
        }
        else {
            if (-not $Force) {
                throw "Path exists and is not a junction. Use -Force to rename collision: $Path"
            }

            $Leaf = Split-Path -Path $Path -Leaf
            Rename-Item -LiteralPath $Path -NewName "$Leaf.collision-$Stamp" -Force
        }
    }

    New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null
    Write-Ok "$Path -> $Target"
}

function Copy-TreeContentsSafe {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
        throw "Source folder missing: $Source"
    }

    Ensure-Directory -Path $Destination

    Write-Info2 "robocopy source     : $Source"
    Write-Info2 "robocopy destination: $Destination"

    robocopy $Source $Destination /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1

    $Exit = $LASTEXITCODE

    if ($Exit -gt 7) {
        throw "Robocopy failed with exit code $Exit"
    }

    Write-Ok "Robocopy completed with acceptable exit code: $Exit"
}

function Get-UnpackedItemKind {
    param([Parameter(Mandatory)][System.IO.FileSystemInfo]$Item)

    if ($Item.PSIsContainer) {
        $Name = $Item.Name

        if ($Name -match '^\$PLUGINSDIR$|plugin|nsis') { return 'nsis-plugin-sdir' }
        if ($Name -match 'payload|extract|unpack|expanded') { return 'extracted-payload' }
        if ($Name -match 'bin|app|runtime|portable') { return 'runtime-payload' }

        $ExeInside = Get-ChildItem -LiteralPath $Item.FullName -Recurse -File -Filter '*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($ExeInside) { return 'runtime-payload' }

        $DllInside = Get-ChildItem -LiteralPath $Item.FullName -Recurse -File -Filter '*.dll' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($DllInside) { return 'binary-payload' }

        return 'folders'
    }

    switch -Regex ($Item.Extension.ToLowerInvariant()) {
        '^\.(zip|7z|rar|tar|gz|gzip|bz2|xz|zst|cab)$' { return 'archives' }
        '^\.(exe|msi|msix|msixbundle|appx|appxbundle|paf)$' { return 'installers' }
        '^\.(dll|sys|drv|ocx|bin)$' { return 'binary-components' }
        '^\.(cmd|bat|ps1|psm1|vbs|js|sh|py|rb)$' { return 'scripts' }
        '^\.(json|xml|ini|cfg|conf|yaml|yml|toml)$' { return 'config' }
        '^\.(txt|md|rst|log|license|lic)$' { return 'docs-logs' }
        '^\.(png|jpg|jpeg|gif|bmp|webp|ico|svg)$' { return 'images-assets' }
        '^\.(pdb|map|sym)$' { return 'symbols-debug' }
        '^\.(tmp|temp|bak|old|orig)$' { return 'temporary-backup' }
        default {
            if ([string]::IsNullOrWhiteSpace($Item.Extension)) { return 'no-extension' }
            return 'other'
        }
    }
}

function Add-TrustIfRequested {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Role,
        [string]$SourcePath,
        [string]$DestinationPath
    )

    if (-not $AppendTrust) { return }

    if (-not (Test-Path -LiteralPath $TrustHelper -PathType Leaf)) {
        Write-Warn2 "Trust helper missing; skipping trust append: $TrustHelper"
        return
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Warn2 "Trust target is not a file; skipping: $Path"
        return
    }

    & $TrustHelper `
        -Path $Path `
        -AppName $AppName `
        -VersionLabel $VersionLabel `
        -Role $Role `
        -SourcePath $SourcePath `
        -DestinationPath $DestinationPath `
        -Workflow 'PortableAppBucketWorkflow' | Out-Null
}

function Copy-Or-Move-FileToRepo {
    param([Parameter(Mandatory)][string]$Source)

    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) {
        throw "Source package missing: $Source"
    }

    Ensure-Directory -Path $RepoSourceRoot

    $Leaf = Split-Path -Path $Source -Leaf
    $Destination = Join-Path $RepoSourceRoot $Leaf

    if (Test-Path -LiteralPath $Destination) {
        $Base = [IO.Path]::GetFileNameWithoutExtension($Leaf)
        $Ext  = [IO.Path]::GetExtension($Leaf)
        $Destination = Join-Path $RepoSourceRoot "$Base.collision-$Stamp$Ext"
    }

    if ($MovePackage) {
        Move-Item -LiteralPath $Source -Destination $Destination -Force
        Write-Ok "Moved package to repo: $Destination"
    }
    else {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
        Write-Ok "Copied package to repo: $Destination"
    }

    return $Destination
}

function Archive-UnpackedRoot {
    param([Parameter(Mandatory)][string]$Root)

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        Write-Warn2 "UnpackRoot missing; skipping: $Root"
        return @()
    }

    $RootResolved = (Resolve-Path -LiteralPath $Root).Path
    $BroadRoot = 'C:\Users\Throwaway3\_staging\03_UNPACK'

    if ($RootResolved.TrimEnd('\') -ieq $BroadRoot.TrimEnd('\') -and -not $AllowBroadUnpackRoot) {
        throw "Refusing broad unpack root without -AllowBroadUnpackRoot: $RootResolved"
    }

    Ensure-Directory -Path $ArchiveUnpackedRoot

    $Exclude = @()

    foreach ($Path in @($SourceFolder, $VersionRoot, $SourcePackage)) {
        if ($Path -and (Test-Path -LiteralPath $Path)) {
            $Exclude += (Resolve-Path -LiteralPath $Path).Path
        }
    }

    $Routed = @()

    foreach ($Child in Get-ChildItem -LiteralPath $Root -Force -ErrorAction SilentlyContinue) {
        $ChildResolved = try { (Resolve-Path -LiteralPath $Child.FullName).Path } catch { $Child.FullName }

        if ($Exclude -contains $ChildResolved) {
            Write-Warn2 "Skipping excluded unpack item: $($Child.FullName)"
            continue
        }

        $Kind = Get-UnpackedItemKind -Item $Child
        $KindRoot = Join-Path $ArchiveUnpackedRoot $Kind
        Ensure-Directory -Path $KindRoot

        $Destination = Join-Path $KindRoot $Child.Name

        if (Test-Path -LiteralPath $Destination) {
            $Destination = Join-Path $KindRoot "$($Child.BaseName).collision-$Stamp$($Child.Extension)"
        }

        if ($Child.PSIsContainer) {
            if ($MoveUnpacked) {
                Move-Item -LiteralPath $Child.FullName -Destination $Destination -Force
                Write-Ok "Moved unpacked [$Kind]: $($Child.FullName) -> $Destination"
            }
            else {
                Copy-TreeContentsSafe -Source $Child.FullName -Destination $Destination
                Write-Ok "Copied unpacked [$Kind]: $($Child.FullName) -> $Destination"
            }

            Get-ChildItem -LiteralPath $Destination -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -match '^\.(exe|dll|msi|msix|appx|cmd|bat|ps1|psm1|vbs|js|zip|7z|rar|cab)$' } |
                ForEach-Object {
                    Add-TrustIfRequested -Path $_.FullName -Role "archived-unpacked-$Kind" -SourcePath $Child.FullName -DestinationPath $Destination
                }
        }
        else {
            if ($MoveUnpacked) {
                Move-Item -LiteralPath $Child.FullName -Destination $Destination -Force
                Write-Ok "Moved unpacked [$Kind]: $($Child.FullName) -> $Destination"
            }
            else {
                Copy-Item -LiteralPath $Child.FullName -Destination $Destination -Force
                Write-Ok "Copied unpacked [$Kind]: $($Child.FullName) -> $Destination"
            }

            Add-TrustIfRequested -Path $Destination -Role "archived-unpacked-$Kind" -SourcePath $Child.FullName -DestinationPath $Destination
        }

        $Routed += [pscustomobject]@{
            source      = $Child.FullName
            destination = $Destination
            kind        = $Kind
            moved       = [bool]$MoveUnpacked
        }
    }

    return $Routed
}

Write-Banner "PORTABLE APP BUCKET WORKFLOW: $AppName"

Write-Host "DisplayName       : $DisplayName" -ForegroundColor Gray
Write-Host "VersionLabel      : $VersionLabel" -ForegroundColor Gray
Write-Host "SourceFolder      : $SourceFolder" -ForegroundColor Gray
Write-Host "PrimaryExeRelative: $PrimaryExeRelative" -ForegroundColor Gray
Write-Host "SourcePackage     : $SourcePackage" -ForegroundColor Gray
Write-Host "UnpackRoot        : $UnpackRoot" -ForegroundColor Gray
Write-Host "VersionRoot       : $VersionRoot" -ForegroundColor Gray
Write-Host "RepoSourceRoot    : $RepoSourceRoot" -ForegroundColor Gray
Write-Host "ArchiveUnpacked   : $ArchiveUnpackedRoot" -ForegroundColor Gray

Ensure-Directory -Path $AppsRoot
Ensure-Directory -Path $BinRoot
Ensure-Directory -Path $RunLogRoot

$TranscriptStarted = $false

try {
    if (-not $NoTranscript) {
        Start-Transcript -Path (Join-Path $RunLogRoot "PortableBucket-$AppName-$Stamp.transcript.txt") -Force | Out-Null
        $TranscriptStarted = $true
    }

    Write-Step "PRE-FLIGHT CHECKS" Magenta

    if (-not (Test-Path -LiteralPath $SourceFolder -PathType Container)) {
        throw "SourceFolder not found: $SourceFolder"
    }

    $SourcePrimaryExe = Join-Path $SourceFolder $PrimaryExeRelative

    if (-not (Test-Path -LiteralPath $SourcePrimaryExe -PathType Leaf)) {
        throw "Primary EXE missing inside SourceFolder: $SourcePrimaryExe"
    }

    Write-Ok "Source folder exists."
    Write-Ok "Primary EXE exists in source."

    Write-Step "CREATE LIVE TOOLS BUCKET" Cyan

    foreach ($Dir in @(
        $AppRoot,
        (Join-Path $AppRoot 'versions'),
        $VersionRoot,
        $LauncherRoot,
        $MetaRoot,
        $DocsRoot,
        $LogRoot,
        $ShortcutRoot,
        $ManifestRoot,
        $RepoSourceRoot,
        $ArchiveRoot
    )) {
        Ensure-Directory -Path $Dir
    }

    Copy-TreeContentsSafe -Source $SourceFolder -Destination $VersionRoot

    $LiveExe = Join-Path $VersionRoot $PrimaryExeRelative

    if (-not (Test-Path -LiteralPath $LiveExe -PathType Leaf)) {
        throw "Live primary EXE missing after copy: $LiveExe"
    }

    Set-SafeJunction -Path $CurrentLink -Target $VersionRoot

    $CurrentExe = Join-Path $CurrentLink $PrimaryExeRelative

    Write-Step "WRITE LAUNCHER + SHIM" Cyan

    $LauncherPath = Join-Path $LauncherRoot "$AppName.cmd"
    $ShimPath     = Join-Path $BinRoot "$AppName.cmd"
    $WorkDir      = Split-Path -Path $CurrentExe -Parent

    @"
@echo off
setlocal
start "" /D "$WorkDir" "$CurrentExe" %*
endlocal
"@ | Set-Content -LiteralPath $LauncherPath -Encoding ASCII

    @"
@echo off
call "$LauncherPath" %*
"@ | Set-Content -LiteralPath $ShimPath -Encoding ASCII

    Write-Ok "Launcher: $LauncherPath"
    Write-Ok "Shim: $ShimPath"

    $RepoPackage = $null

    if ($PromotePackageToRepo -and $SourcePackage) {
        Write-Step "PROMOTE PACKAGE TO REPO" Yellow
        $RepoPackage = Copy-Or-Move-FileToRepo -Source $SourcePackage
        Add-TrustIfRequested -Path $RepoPackage -Role 'repo-source-package' -SourcePath $SourcePackage -DestinationPath $RepoPackage
    }
    else {
        Write-Warn2 "Package promotion skipped. Use -PromotePackageToRepo -SourcePackage."
    }

    $ArchivedUnpacked = @()

    if ($ArchiveUnpacked) {
        Write-Step "AUTO-ARCHIVE UNPACKED FILES BY DETECTED TYPE" Yellow
        $ArchivedUnpacked = Archive-UnpackedRoot -Root $UnpackRoot
    }
    else {
        Write-Warn2 "Unpacked archive skipped. Use -ArchiveUnpacked."
    }

    Write-Step "WRITE HASHES / TRUST / MANIFESTS" Cyan

    if ($WriteHashes) {
        Get-FileHash -LiteralPath $LiveExe -Algorithm SHA256 |
            Format-List |
            Out-String -Width 260 |
            Set-Content -LiteralPath (Join-Path $ManifestRoot "$AppName-$VersionLabel-live-exe-sha256.txt") -Encoding UTF8

        if ($RepoPackage) {
            Get-FileHash -LiteralPath $RepoPackage -Algorithm SHA256 |
                Format-List |
                Out-String -Width 260 |
                Set-Content -LiteralPath (Join-Path $ManifestRoot "$AppName-$VersionLabel-repo-package-sha256.txt") -Encoding UTF8
        }
    }

    Add-TrustIfRequested -Path $LiveExe -Role 'live-primary-exe' -SourcePath $SourceFolder -DestinationPath $VersionRoot

    Get-ChildItem -LiteralPath $VersionRoot -Recurse -Force -ErrorAction SilentlyContinue |
        Select-Object FullName, Mode, Length, LastWriteTime |
        Format-Table -AutoSize |
        Out-String -Width 300 |
        Set-Content -LiteralPath (Join-Path $ManifestRoot "$AppName-$VersionLabel-live-filelist.txt") -Encoding UTF8

    $Meta = [ordered]@{
        app_name = $AppName
        display_name = $DisplayName
        bucket_type = 'portable-payload-bucket'
        version_label = $VersionLabel
        source_folder = $SourceFolder
        source_package = $SourcePackage
        unpack_root = $UnpackRoot
        app_root = $AppRoot
        version_root = $VersionRoot
        current_link = $CurrentLink
        primary_exe_relative = $PrimaryExeRelative
        live_exe = $LiveExe
        current_exe = $CurrentExe
        repo_source_root = $RepoSourceRoot
        repo_package = $RepoPackage
        archive_root = $ArchiveRoot
        archive_unpacked_root = $ArchiveUnpackedRoot
        archived_unpacked = $ArchivedUnpacked
        launcher = $LauncherPath
        shim = $ShimPath
        append_trust = [bool]$AppendTrust
        write_hashes = [bool]$WriteHashes
        move_package = [bool]$MovePackage
        move_unpacked = [bool]$MoveUnpacked
        created_local = (Get-Date).ToString('s')
        created_utc = (Get-Date).ToUniversalTime().ToString('o')
    }

    $Meta |
        ConvertTo-Json -Depth 12 |
        Set-Content -LiteralPath (Join-Path $MetaRoot 'app.bucket.json') -Encoding UTF8

    @"
# $DisplayName

Bucket type:
portable-payload-bucket

Live bucket:
$VersionRoot

Current:
$CurrentLink -> $VersionRoot

Primary executable:
$CurrentExe

Repo source:
$RepoSourceRoot

Archived unpacked root:
$ArchiveUnpackedRoot

Generated:
$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
"@ | Set-Content -LiteralPath (Join-Path $VersionRoot '_README.portable-bucket.txt') -Encoding UTF8

    Write-Step "VERIFY" Green

    Get-Item -LiteralPath $CurrentLink -Force | Select-Object FullName, LinkType, Target
    Get-Item -LiteralPath $CurrentExe -Force | Select-Object FullName, Length, LastWriteTime
    Get-Item -LiteralPath $LauncherPath, $ShimPath | Select-Object FullName, Length, LastWriteTime

    Write-Ok "Portable bucket complete: $AppName"

    if ($OpenAfter) {
        Start-Process -FilePath $CurrentExe
    }
}
finally {
    if ($TranscriptStarted) {
        Stop-Transcript | Out-Null
    }
}
