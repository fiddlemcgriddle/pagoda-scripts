[CmdletBinding()]
param(
    [string[]]$SearchRoot = @(
        'C:\Users\Throwaway3\_staging\01_INTAKE', 
        'C:\Users\Throwaway3\_staging\03_UNPACK',
        'C:\Users\Throwaway3\_staging\02_INSTALL_QUEUE',
        'C:\Users\Throwaway3\Downloads', 
        'C:\Users\Throwaway3\_staging\04_PUBLISH', 
        'C:\Users\Throwaway3\_staging\05_ARCHIVE'     
    ),

    [ValidateSet('Copy','Move')]
    [string]$RouteMode = 'Copy',

    [string]$LibraryRoot = 'C:\Library',

    [string]$TrustHelper = 'C:\Library\Scripts\tooling\AppBucket\current\Add-AppBucketTrustLedgerEntry.ps1',

    [switch]$All,

    [switch]$NoPrompt,

    [switch]$TrustArchiveCopies
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$RepoRoot       = Join-Path $LibraryRoot 'Packages\repo\apps'
$ArchiveRoot    = Join-Path $LibraryRoot 'Packages\archives\apps'
$ManifestRoot   = Join-Path $LibraryRoot 'Packages\manifests'
$TrustLedger    = Join-Path $LibraryRoot 'Packages\manifests\trust\appbucket-trust-ledger.jsonl'
$RouteLedger    = Join-Path $LibraryRoot "Packages\manifests\repo\package-repo-exercise-$Stamp.jsonl"

$PackageExtensions = @(
    '.zip', '.7z', '.rar', '.tar', '.gz', '.xz', '.zst',
    '.exe', '.msi', '.msix', '.msixbundle', '.appx', '.appxbundle',
    '.paf'
)

function Write-Banner {
    param([string]$Title)

    Write-Host ''
    Write-Host '╔══════════════════════════════════════════════════════════════════════╗' -ForegroundColor DarkCyan
    Write-Host ("║ {0,-68} ║" -f $Title) -ForegroundColor Cyan
    Write-Host '╚══════════════════════════════════════════════════════════════════════╝' -ForegroundColor DarkCyan
}

function Write-Step {
    param([string]$Text, [ConsoleColor]$Color = 'Cyan')
    Write-Host ''
    Write-Host "▓▓ $Text" -ForegroundColor $Color
}

function Write-Ok {
    param([string]$Text)
    Write-Host "  [OK] $Text" -ForegroundColor Green
}

function Write-Warn2 {
    param([string]$Text)
    Write-Host "  [WARN] $Text" -ForegroundColor Yellow
}

function Ensure-Directory {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
    }
}

function ConvertTo-SafeName {
    param([Parameter(Mandatory)][string]$Text)

    $Safe = $Text -replace '[^\w\.-]', '_'
    $Safe = $Safe -replace '_+', '_'
    $Safe = $Safe.Trim('_', '.', '-')

    if ([string]::IsNullOrWhiteSpace($Safe)) {
        return 'unnamed'
    }

    return $Safe
}

function New-UniquePath {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return $Path
    }

    $Dir  = Split-Path -Path $Path -Parent
    $Leaf = Split-Path -Path $Path -Leaf
    $Base = [IO.Path]::GetFileNameWithoutExtension($Leaf)
    $Ext  = [IO.Path]::GetExtension($Leaf)

    return (Join-Path $Dir "$Base.collision-$Stamp$Ext")
}

function Resolve-PackageIdentity {
    param([Parameter(Mandatory)][System.IO.FileInfo]$File)

    $Leaf = $File.Name
    $Base = [IO.Path]::GetFileNameWithoutExtension($Leaf)
    $Full = $File.FullName

    $AppName = $Base
    $Version = 'unversioned'
    $Kind = 'package'

    if ($Base -match '^AltSnap(?<ver>\d+(\.\d+)+)(?<suffix>.*)$') {
        $AppName = 'AltSnap'
        $Version = $Matches.ver

        if ($Matches.suffix -match 'src') {
            $Kind = 'source-package'
            $Version = "$Version-src"
        }
        elseif ($Matches.suffix -match 'bin') {
            $Kind = 'binary-package'
            $Version = "$Version-bin-x64"
        }
    }
    elseif ($Base -match '^FindInFiles-(?<ver>net\d+(\.\d+)*)$') {
        $AppName = 'FindInFiles'
        $Version = $Matches.ver
        $Kind = 'binary-package'
    }
    elseif ($Base -match '^GroupPolicyObjectFiles-(?<ver>\d+(\.\d+)+)$') {
        $AppName = 'GroupPolicyObjectFiles'
        $Version = $Matches.ver
        $Kind = 'package'
    }
    elseif ($Base -match '^MultiCommander.*\((?<ver>\d+(\.\d+)+)\)') {
        $AppName = 'MultiCommanderPortable'
        $Version = $Matches.ver
        $Kind = 'portable-package'
    }
    elseif ($Base -match '^Notepad4_HD.*_v(?<ver>\d+(\.\d+)?r\d+)$') {
        $AppName = 'Notepad4HD'
        $Version = "v$($Matches.ver)"
        $Kind = 'portable-package'
    }
    elseif ($Base -match '^notepad4-(?<ver>\d+(\.\d+)?r\d+)$') {
        $AppName = 'Notepad4'
        $Version = $Matches.ver
        $Kind = 'portable-package'
    }
    elseif ($Full -match 'Vivaldi\.(?<ver>\d+(\.\d+){3})\.x64' -or $Base -match '^vivaldi') {
        $AppName = 'VivaldiPortable'
        if ($Full -match 'Vivaldi\.(?<ver>\d+(\.\d+){3})\.x64') {
            $Version = $Matches.ver
        }
        $Kind = 'portable-package'
    }
    elseif ($Base -match '^(?<name>.+?)[-_\. ]v?(?<ver>\d+(\.\d+){1,4}[a-zA-Z0-9\.-]*)') {
        $AppName = $Matches.name
        $Version = $Matches.ver
    }

    $AppName = ConvertTo-SafeName $AppName
    $Version = ConvertTo-SafeName $Version

    return [pscustomobject]@{
        AppName = $AppName
        VersionLabel = $Version
        PackageKind = $Kind
    }
}

function Copy-Or-MovePackage {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [ValidateSet('Copy','Move')]
        [string]$Mode
    )

    Ensure-Directory -Path (Split-Path -Path $Destination -Parent)

    $Destination = New-UniquePath -Path $Destination

    if ($Mode -eq 'Copy') {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
    }
    else {
        Move-Item -LiteralPath $Source -Destination $Destination -Force
    }

    return $Destination
}

function Add-TrustEntry {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$VersionLabel,
        [Parameter(Mandatory)][string]$Role,
        [string]$SourcePath,
        [string]$DestinationPath
    )

    if (-not (Test-Path -LiteralPath $TrustHelper -PathType Leaf)) {
        Write-Warn2 "Trust helper missing; skipped trust append."
        return
    }

    & $TrustHelper `
        -Path $Path `
        -AppName $AppName `
        -VersionLabel $VersionLabel `
        -Role $Role `
        -SourcePath $SourcePath `
        -DestinationPath $DestinationPath `
        -Workflow 'PackageRepoExercise' | Out-Null
}

Write-Banner 'PACKAGE REPO ARCHIVING EXERCISE'

Write-Host "RouteMode   : $RouteMode" -ForegroundColor Gray
Write-Host "LibraryRoot : $LibraryRoot" -ForegroundColor Gray
Write-Host "RouteLedger : $RouteLedger" -ForegroundColor Gray

Ensure-Directory -Path $RepoRoot
Ensure-Directory -Path $ArchiveRoot
Ensure-Directory -Path (Split-Path $RouteLedger -Parent)
Ensure-Directory -Path (Split-Path $TrustLedger -Parent)

Write-Step 'DISCOVER PACKAGE CANDIDATES'

$Candidates = @()

foreach ($Root in $SearchRoot) {
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        Write-Warn2 "Search root missing: $Root"
        continue
    }

    $Candidates += Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object {
            $PackageExtensions -contains $_.Extension.ToLowerInvariant() -and
            $_.FullName -notlike "$LibraryRoot\Packages\*"
        }
}

$Candidates = $Candidates |
    Sort-Object FullName -Unique

if (-not $Candidates) {
    Write-Warn2 'No candidate packages found.'
    return
}

$Rows = @()

for ($i = 0; $i -lt $Candidates.Count; $i++) {
    $Guess = Resolve-PackageIdentity -File $Candidates[$i]

    $Rows += [pscustomobject]@{
        Index = $i
        FileName = $Candidates[$i].Name
        AppName = $Guess.AppName
        Version = $Guess.VersionLabel
        Kind = $Guess.PackageKind
        SizeMB = [math]::Round($Candidates[$i].Length / 1MB, 2)
        Directory = $Candidates[$i].DirectoryName
    }
}

$Rows | Format-Table -AutoSize

$SelectedIndexes = @()

if ($All) {
    $SelectedIndexes = 0..($Candidates.Count - 1)
}
else {
    if ($NoPrompt) {
        Write-Warn2 'NoPrompt was set without -All. Nothing selected.'
        return
    }

    $Raw = Read-Host 'Enter indexes to route, comma-separated, or ALL'

    if ($Raw -match '^\s*ALL\s*$') {
        $SelectedIndexes = 0..($Candidates.Count - 1)
    }
    else {
        $SelectedIndexes = $Raw -split ',' |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -match '^\d+$' } |
            ForEach-Object { [int]$_ } |
            Where-Object { $_ -ge 0 -and $_ -lt $Candidates.Count }
    }
}

if (-not $SelectedIndexes) {
    Write-Warn2 'No valid selections.'
    return
}

Write-Step 'ROUTE SELECTED PACKAGES' Yellow

foreach ($Index in $SelectedIndexes) {
    $File = $Candidates[$Index]
    $Guess = Resolve-PackageIdentity -File $File

    $App = $Guess.AppName
    $Version = $Guess.VersionLabel
    $Kind = $Guess.PackageKind

    $RepoSourceDir = Join-Path $RepoRoot "$App\$Version\source"
    $ArchiveRawDir = Join-Path $ArchiveRoot "$App\$Version\raw-intake-$Stamp"
    $AppManifestRoot = Join-Path $ManifestRoot "apps\$App"

    Ensure-Directory -Path $RepoSourceDir
    Ensure-Directory -Path $ArchiveRawDir
    Ensure-Directory -Path $AppManifestRoot

    Write-Host ''
    Write-Host "→ [$Index] $($File.Name)" -ForegroundColor Cyan
    Write-Host "  App     : $App" -ForegroundColor Gray
    Write-Host "  Version : $Version" -ForegroundColor Gray
    Write-Host "  Kind    : $Kind" -ForegroundColor Gray

    $ArchiveCopy = Copy-Or-MovePackage `
        -Source $File.FullName `
        -Destination (Join-Path $ArchiveRawDir $File.Name) `
        -Mode 'Copy'

    $RepoCopy = Copy-Or-MovePackage `
        -Source $File.FullName `
        -Destination (Join-Path $RepoSourceDir $File.Name) `
        -Mode $RouteMode

    Write-Ok "Archive copy: $ArchiveCopy"
    Write-Ok "Repo package: $RepoCopy"

    Add-TrustEntry `
        -Path $RepoCopy `
        -AppName $App `
        -VersionLabel $Version `
        -Role 'repo-source-package' `
        -SourcePath $File.FullName `
        -DestinationPath $RepoCopy

    if ($TrustArchiveCopies) {
        Add-TrustEntry `
            -Path $ArchiveCopy `
            -AppName $App `
            -VersionLabel $Version `
            -Role 'archive-raw-package' `
            -SourcePath $File.FullName `
            -DestinationPath $ArchiveCopy
    }

    Get-FileHash -LiteralPath $RepoCopy -Algorithm SHA256 |
        Format-List |
        Out-String -Width 260 |
        Set-Content -LiteralPath (Join-Path $AppManifestRoot "$App-$Version-repo-package-sha256-$Stamp.txt") -Encoding UTF8

    $Record = [ordered]@{
        schema = 'pagoda.package_repo_exercise.v1'
        recorded_local = (Get-Date).ToString('s')
        app_name = $App
        version_label = $Version
        package_kind = $Kind
        route_mode = $RouteMode
        source = $File.FullName
        repo_package = $RepoCopy
        archive_copy = $ArchiveCopy
        manifest_root = $AppManifestRoot
    }

    ($Record | ConvertTo-Json -Depth 8 -Compress) |
        Add-Content -LiteralPath $RouteLedger -Encoding UTF8

    $Record |
        ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $AppManifestRoot "$App-$Version-package-route-$Stamp.json") -Encoding UTF8
}

Write-Step 'DONE' Green
Write-Ok "Route ledger: $RouteLedger"
Write-Ok "Trust ledger: $TrustLedger"
                                                                                      