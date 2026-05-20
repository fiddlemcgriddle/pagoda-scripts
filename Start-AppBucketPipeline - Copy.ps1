<#
.SYNOPSIS
    AppBucket superlayer / mega-constructor for New Pagoda.

.CANONICAL PATH
    C:\Library\Scripts\tooling\AppBucket\current\Start-AppBucketPipeline.ps1

.DESCRIPTION
    Handles:
      - local C:\ source intake
      - legacy old-Pagoda E:\ source intake
      - safe legacy copy using robocopy /XJ
      - unpacking archives/installers
      - archiving source and extracted trees
      - portable bucket handoff
      - trust ledger handoff
      - route/shim handoff
      - cleanup with destructive guards

.ROOT MODEL
    C:\Users\Throwaway3\_staging\AppBucket = new user staging
    C:\Library\Packages\Archive             = durable archive/evidence
    C:\Tools                                = runtime publish surface
    C:\Library\Logs\AppBucket               = manifests/logs
    E:\                                     = old Pagoda mounted USB-SATA legacy estate
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SourcePath,
    [string]$AppName,
    [string]$DisplayName,
    [string]$VersionLabel,
    [string]$Category = 'Uncategorized',

    [ValidateSet(
        'Auto',
        'PortableFolder',
        'PortablePackage',
        'InstallerExtract',
        'InstalledRecord',
        'ArchiveOnly',
        'TrustOnly',
        'RouteOnly'
    )]
    [string]$Mode = 'Auto',

    [switch]$Interactive,
    [switch]$PlanOnly,

    [switch]$Unpack,
    [switch]$ArchiveSource,
    [switch]$ArchiveExtracted,
    [switch]$BuildBucket,
    [switch]$WriteTrustLedger,
    [switch]$CreateRoute,
    [switch]$MoveSourceAfter,
    [switch]$DeleteSourceAfter,
    [switch]$OpenFinalFolder,

    [switch]$UseLegacyPagoda,
    [switch]$UseLegacyStaging,
    [switch]$CopyLegacyToNewStaging,
    [switch]$AllowLegacyWrite
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ============================================================
# Root policy
# ============================================================

$Script:Roots = [ordered]@{
    ScriptsRoot       = 'C:\Library\Scripts'
    ToolsRoot         = 'C:\Tools'
    PackageRepo       = 'C:\Library\Packages'
    ArchiveRoot       = 'C:\Library\Packages\Archive'
    StagingRoot       = 'C:\Users\Throwaway3\_staging\AppBucket'
    LogRoot           = 'C:\Library\Logs\AppBucket'

    LegacyPagodaRoot  = 'E:\'
    LegacyLibraryRoot = 'E:\Library'
    LegacyStagingRoot = 'E:\Library\_staging'
    LegacySopRoot     = 'E:\#sopadmin'
}

$Script:ToolingRoot = Join-Path $Roots.ScriptsRoot 'tooling\AppBucket\current'

$Script:KnownScripts = [ordered]@{
    PortableWorkflow = Join-Path $ToolingRoot 'Start-PortableAppBucketWorkflow.ps1'
    PortableBuilder  = Join-Path $ToolingRoot 'New-PortableAppBucketFromFolder.ps1'
    InstalledRecord  = Join-Path $ToolingRoot 'New-InstalledAppRecordBucket.ps1'
    TrustLedger      = Join-Path $ToolingRoot 'Add-AppBucketTrustLedgerEntry.ps1'
    RouteHelper      = Join-Path $ToolingRoot 'Invoke-AppBucketRoute.ps1'
}

# ============================================================
# Console helpers
# ============================================================

function Write-AbLine {
    param(
        [string]$Text = '',
        [ConsoleColor]$Color = 'Gray'
    )

    Write-Host $Text -ForegroundColor $Color
}

function Write-AbHeader {
    param([string]$Title)

    Write-Host ''
    Write-Host '╔══════════════════════════════════════════════════════════════════════╗' -ForegroundColor Cyan
    Write-Host ("║ {0,-68} ║" -f $Title) -ForegroundColor Cyan
    Write-Host '╚══════════════════════════════════════════════════════════════════════╝' -ForegroundColor Cyan
}

function Ask-AbYesNo {
    param(
        [string]$Prompt,
        [bool]$Default = $true
    )

    $suffix = if ($Default) { '[Y/n]' } else { '[y/N]' }
    $raw = Read-Host "$Prompt $suffix"

    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $Default
    }

    return ($raw.Trim().ToLowerInvariant() -in @('y', 'yes'))
}

function New-AbStamp {
    Get-Date -Format 'yyyyMMdd_HHmmss'
}

function Ensure-AbDir {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }

    return (Resolve-Path -LiteralPath $Path).Path
}

function Get-AbSafeName {
    param([string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return 'unnamed'
    }

    return ($Name -replace '[^\w\.-]+', '_').Trim('_')
}

# ============================================================
# Source / legacy helpers
# ============================================================

function Test-AbLegacyPath {
    param([string]$LiteralPath)

    if ([string]::IsNullOrWhiteSpace($LiteralPath)) {
        return $false
    }

    $resolved = (Resolve-Path -LiteralPath $LiteralPath -ErrorAction Stop).Path

    return $resolved.StartsWith('E:\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-AbSourceKind {
    param([string]$LiteralPath)

    $item = Get-Item -LiteralPath $LiteralPath -Force

    if ($item.PSIsContainer) {
        return 'Folder'
    }

    switch ($item.Extension.ToLowerInvariant()) {
        '.zip'  { return 'Zip' }
        '.7z'   { return 'SevenZip' }
        '.rar'  { return 'Rar' }
        '.msi'  { return 'Msi' }
        '.exe'  { return 'Exe' }
        default { return 'File' }
    }
}

function Find-Ab7Zip {
    $candidates = @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe',
        'C:\Tools\7-Zip\current\7z.exe',
        'C:\Tools\apps\Archives\7-Zip\current\7z.exe'
    )

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            return $candidate
        }
    }

    $cmd = Get-Command 7z.exe -ErrorAction SilentlyContinue

    if ($cmd) {
        return $cmd.Source
    }

    return $null
}

function Copy-AbLegacySourceToNewStaging {
    param([hashtable]$Plan)

    if (-not (Test-AbLegacyPath -LiteralPath $Plan.SourcePath)) {
        $Plan.Results.LegacyCopy = 'NotLegacySource'
        return $Plan
    }

    Write-AbHeader 'STAGE: LEGACY COPY'

    $sourceItem = Get-Item -LiteralPath $Plan.SourcePath -Force
    $legacyInbox = Ensure-AbDir (Join-Path $Roots.StagingRoot "00_LEGACY_IMPORT\$($Plan.AppName)\$($Plan.Stamp)")
    $target = Join-Path $legacyInbox $sourceItem.Name

    Write-AbLine "Legacy E:\ source detected:" Yellow
    Write-AbLine "  $($Plan.SourcePath)" Yellow
    Write-AbLine ''
    Write-AbLine 'Copying into new C:\ staging before any processing.' Green
    Write-AbLine 'Folder copies use robocopy /XJ to avoid junction traversal.' Green
    Write-AbLine "Target:"
    Write-AbLine "  $target"

    if ($sourceItem.PSIsContainer) {
        & robocopy $Plan.SourcePath $target /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 | Out-Host

        if ($LASTEXITCODE -gt 7) {
            throw "Legacy robocopy failed with exit code $LASTEXITCODE"
        }
    }
    else {
        Copy-Item -LiteralPath $Plan.SourcePath -Destination $legacyInbox -Force
    }

    $Plan.Results.LegacyOriginalSource = $Plan.SourcePath
    $Plan.Results.LegacyCopy = $target

    # Critical pivot:
    # All later operations now use the safe C:\ staging copy.
    $Plan.SourcePath = $target
    $Plan.SourceKind = Get-AbSourceKind -LiteralPath $target

    return $Plan
}

# ============================================================
# Interactive prompt
# ============================================================

function Invoke-AbInteractivePrompt {
    param([hashtable]$Seed)

    Write-AbHeader 'APPBUCKET INTERACTIVE INTAKE'

    if (-not $Seed.SourcePath) {
        $Seed.SourcePath = Read-Host 'Source path'
    }

    if (-not (Test-Path -LiteralPath $Seed.SourcePath)) {
        throw "Source path does not exist: $($Seed.SourcePath)"
    }

    $sourceItem = Get-Item -LiteralPath $Seed.SourcePath -Force
    $isLegacy = Test-AbLegacyPath -LiteralPath $Seed.SourcePath

    if ($isLegacy) {
        Write-AbLine ''
        Write-AbLine 'Old Pagoda E:\ source detected.' Yellow
        $Seed.UseLegacyPagoda = $true
        $Seed.CopyLegacyToNewStaging = Ask-AbYesNo 'Copy E:\ source into new C:\ staging before processing?' $true
        $Seed.AllowLegacyWrite = Ask-AbYesNo 'Allow write/move/delete operations directly on E:\? Dangerous.' $false
    }

    if (-not $Seed.AppName) {
        $defaultName = if ($sourceItem.PSIsContainer) {
            $sourceItem.Name
        }
        else {
            [IO.Path]::GetFileNameWithoutExtension($sourceItem.Name)
        }

        $raw = Read-Host "AppName [$defaultName]"
        $Seed.AppName = if ([string]::IsNullOrWhiteSpace($raw)) { $defaultName } else { $raw }
    }

    if (-not $Seed.DisplayName) {
        $raw = Read-Host "DisplayName [$($Seed.AppName)]"
        $Seed.DisplayName = if ([string]::IsNullOrWhiteSpace($raw)) { $Seed.AppName } else { $raw }
    }

    if (-not $Seed.VersionLabel) {
        $raw = Read-Host 'VersionLabel [manual]'
        $Seed.VersionLabel = if ([string]::IsNullOrWhiteSpace($raw)) { 'manual' } else { $raw }
    }

    if (-not $Seed.Category) {
        $raw = Read-Host 'Category [Uncategorized]'
        $Seed.Category = if ([string]::IsNullOrWhiteSpace($raw)) { 'Uncategorized' } else { $raw }
    }

    Write-AbLine ''
    Write-AbLine 'Mode:' Yellow
    Write-AbLine '  1. Auto'
    Write-AbLine '  2. Portable extracted folder'
    Write-AbLine '  3. Portable package/archive'
    Write-AbLine '  4. Installer extraction'
    Write-AbLine '  5. Installed record only'
    Write-AbLine '  6. Archive only'

    $modeChoice = Read-Host "Choose mode [$($Seed.Mode)]"

    if (-not [string]::IsNullOrWhiteSpace($modeChoice)) {
        $Seed.Mode = switch ($modeChoice) {
            '1' { 'Auto' }
            '2' { 'PortableFolder' }
            '3' { 'PortablePackage' }
            '4' { 'InstallerExtract' }
            '5' { 'InstalledRecord' }
            '6' { 'ArchiveOnly' }
            default { $Seed.Mode }
        }
    }

    Write-AbLine ''
    Write-AbLine 'Actions:' Yellow

    $Seed.Unpack            = Ask-AbYesNo 'Unpack source if possible?' $true
    $Seed.ArchiveSource     = Ask-AbYesNo 'Archive original source?' $true
    $Seed.ArchiveExtracted  = Ask-AbYesNo 'Archive extracted tree?' $true
    $Seed.BuildBucket       = Ask-AbYesNo 'Build portable bucket?' $true
    $Seed.WriteTrustLedger  = Ask-AbYesNo 'Write trust ledger?' $true
    $Seed.CreateRoute       = Ask-AbYesNo 'Create route/shim if supported?' $true
    $Seed.MoveSourceAfter   = Ask-AbYesNo 'Move source after successful archive/import?' $false
    $Seed.DeleteSourceAfter = Ask-AbYesNo 'DELETE source after success? Dangerous.' $false
    $Seed.OpenFinalFolder   = Ask-AbYesNo 'Open final folder at end?' $true

    return $Seed
}

# ============================================================
# Plan
# ============================================================

function New-AbPlan {
    param(
        [string]$SourcePath,
        [string]$AppName,
        [string]$DisplayName,
        [string]$VersionLabel,
        [string]$Category,
        [string]$Mode,

        [bool]$Unpack,
        [bool]$ArchiveSource,
        [bool]$ArchiveExtracted,
        [bool]$BuildBucket,
        [bool]$WriteTrustLedger,
        [bool]$CreateRoute,
        [bool]$MoveSourceAfter,
        [bool]$DeleteSourceAfter,
        [bool]$OpenFinalFolder,

        [bool]$UseLegacyPagoda,
        [bool]$UseLegacyStaging,
        [bool]$CopyLegacyToNewStaging,
        [bool]$AllowLegacyWrite
    )

    $stamp = New-AbStamp
    $safeApp = Get-AbSafeName $AppName
    $safeVer = Get-AbSafeName $VersionLabel
    $sourceKind = Get-AbSourceKind -LiteralPath $SourcePath
    $isLegacySource = Test-AbLegacyPath -LiteralPath $SourcePath

    $unpackTarget  = Join-Path $Roots.StagingRoot "02_UNPACK\$safeApp\$stamp"
    $archiveTarget = Join-Path $Roots.ArchiveRoot "Apps\$safeApp\$safeVer\$stamp"
    $bucketTarget  = Join-Path $Roots.ToolsRoot "apps\$safeApp"
    $logDir        = Join-Path $Roots.LogRoot "$safeApp\$stamp"

    [ordered]@{
        Stamp        = $stamp
        AppName      = $safeApp
        DisplayName  = $DisplayName
        VersionLabel = $safeVer
        Category     = $Category
        SourcePath   = (Resolve-Path -LiteralPath $SourcePath).Path
        SourceKind   = $sourceKind
        Mode         = $Mode

        Roots = $Roots

        Legacy = [ordered]@{
            IsLegacySource        = $isLegacySource
            UseLegacyPagoda       = $UseLegacyPagoda
            UseLegacyStaging      = $UseLegacyStaging
            CopyLegacyToNewStage  = $CopyLegacyToNewStaging
            AllowLegacyWrite      = $AllowLegacyWrite
            LegacyReadOnlyDefault = (-not $AllowLegacyWrite)
        }

        Actions = [ordered]@{
            Unpack            = $Unpack
            ArchiveSource     = $ArchiveSource
            ArchiveExtracted  = $ArchiveExtracted
            BuildBucket       = $BuildBucket
            WriteTrustLedger  = $WriteTrustLedger
            CreateRoute       = $CreateRoute
            MoveSourceAfter   = $MoveSourceAfter
            DeleteSourceAfter = $DeleteSourceAfter
            OpenFinalFolder   = $OpenFinalFolder
        }

        Safety = [ordered]@{
            RequireDeletePhrase = 'DELETE-SOURCE'
            SkipJunctions       = $true
            StopOnStageFailure  = $true
            NeverDeleteLegacy   = $true
        }

        Paths = [ordered]@{
            UnpackTarget  = $unpackTarget
            ArchiveTarget = $archiveTarget
            BucketTarget  = $bucketTarget
            LogDir        = $logDir
            ManifestJson  = Join-Path $logDir 'manifest.json'
            SummaryMd     = Join-Path $logDir 'summary.md'
        }

        Results = [ordered]@{}
        Errors  = @()
    }
}

function Show-AbPlan {
    param([hashtable]$Plan)

    Write-AbHeader 'APPBUCKET PLAN'

    Write-AbLine "AppName       : $($Plan.AppName)" Green
    Write-AbLine "DisplayName   : $($Plan.DisplayName)"
    Write-AbLine "VersionLabel  : $($Plan.VersionLabel)"
    Write-AbLine "Category      : $($Plan.Category)"
    Write-AbLine "Mode          : $($Plan.Mode)"
    Write-AbLine "SourceKind    : $($Plan.SourceKind)"
    Write-AbLine "SourcePath    : $($Plan.SourcePath)"

    Write-AbLine ''
    Write-AbLine 'Legacy:' Yellow
    foreach ($key in $Plan.Legacy.Keys) {
        Write-AbLine ("  {0,-24}: {1}" -f $key, $Plan.Legacy[$key])
    }

    Write-AbLine ''
    Write-AbLine 'Targets:' Yellow
    Write-AbLine "  UnpackTarget  : $($Plan.Paths.UnpackTarget)"
    Write-AbLine "  ArchiveTarget : $($Plan.Paths.ArchiveTarget)"
    Write-AbLine "  BucketTarget  : $($Plan.Paths.BucketTarget)"
    Write-AbLine "  LogDir        : $($Plan.Paths.LogDir)"

    Write-AbLine ''
    Write-AbLine 'Actions:' Yellow
    foreach ($key in $Plan.Actions.Keys) {
        Write-AbLine ("  {0,-20}: {1}" -f $key, $Plan.Actions[$key])
    }
}

# ============================================================
# Stages
# ============================================================

function Invoke-AbUnpack {
    param([hashtable]$Plan)

    if (-not $Plan.Actions.Unpack) {
        $Plan.Results.Unpack = 'Skipped'
        return $Plan
    }

    Write-AbHeader 'STAGE: UNPACK'

    $sourceKind = $Plan.SourceKind
    $sourcePath = $Plan.SourcePath
    $target = Ensure-AbDir $Plan.Paths.UnpackTarget

    if ($sourceKind -eq 'Folder') {
        Write-AbLine 'Source is folder. Copying to unpack target with robocopy /XJ...' Yellow

        & robocopy $sourcePath $target /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 | Out-Host

        if ($LASTEXITCODE -gt 7) {
            throw "Robocopy failed with exit code $LASTEXITCODE"
        }

        $Plan.Results.Unpack = $target
        return $Plan
    }

    $sevenZip = Find-Ab7Zip

    if (-not $sevenZip) {
        throw '7-Zip was not found. Install 7-Zip or add 7z.exe to PATH.'
    }

    switch ($sourceKind) {
        { $_ -in @('Zip', 'SevenZip', 'Rar', 'Exe') } {
            Write-AbLine "Extracting with 7-Zip: $sevenZip" Green
            & $sevenZip x -y "-o$target" $sourcePath | Out-Host

            if ($LASTEXITCODE -ne 0) {
                throw "7-Zip extraction failed with exit code $LASTEXITCODE"
            }

            $Plan.Results.Unpack = $target
        }

        'Msi' {
            Write-AbLine 'MSI administrative extraction...' Green

            Ensure-AbDir $Plan.Paths.LogDir | Out-Null
            $msiLog = Join-Path $Plan.Paths.LogDir 'msiexec-adminextract.log'

            $args = @(
                '/a',
                "`"$sourcePath`"",
                '/qn',
                "TARGETDIR=`"$target`"",
                '/L*v',
                "`"$msiLog`""
            )

            Start-Process -FilePath 'msiexec.exe' -ArgumentList $args -Wait -NoNewWindow

            $Plan.Results.Unpack = $target
        }

        default {
            Write-AbLine "No unpack method for SourceKind: $sourceKind" Yellow
            $Plan.Results.Unpack = 'NoMethod'
        }
    }

    return $Plan
}

function Invoke-AbArchive {
    param([hashtable]$Plan)

    Write-AbHeader 'STAGE: ARCHIVE'

    $archiveRoot = Ensure-AbDir $Plan.Paths.ArchiveTarget

    if ($Plan.Actions.ArchiveSource) {
        $sourceArchive = Ensure-AbDir (Join-Path $archiveRoot 'Source')
        $sourceItem = Get-Item -LiteralPath $Plan.SourcePath -Force

        Write-AbLine 'Archiving current source...' Green

        if ($sourceItem.PSIsContainer) {
            $dest = Join-Path $sourceArchive $sourceItem.Name

            & robocopy $Plan.SourcePath $dest /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 | Out-Host

            if ($LASTEXITCODE -gt 7) {
                throw "Robocopy source archive failed with exit code $LASTEXITCODE"
            }
        }
        else {
            Copy-Item -LiteralPath $Plan.SourcePath -Destination $sourceArchive -Force
        }

        $Plan.Results.ArchiveSource = $sourceArchive
    }
    else {
        $Plan.Results.ArchiveSource = 'Skipped'
    }

    if (
        $Plan.Actions.ArchiveExtracted -and
        $Plan.Results.Contains('Unpack') -and
        (Test-Path -LiteralPath $Plan.Results.Unpack)
    ) {
        $extractArchive = Ensure-AbDir (Join-Path $archiveRoot 'RawExtract')

        Write-AbLine 'Archiving extracted tree with robocopy /XJ...' Green

        & robocopy $Plan.Results.Unpack $extractArchive /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 | Out-Host

        if ($LASTEXITCODE -gt 7) {
            throw "Robocopy extracted archive failed with exit code $LASTEXITCODE"
        }

        $Plan.Results.ArchiveExtracted = $extractArchive
    }
    else {
        $Plan.Results.ArchiveExtracted = 'Skipped'
    }

    return $Plan
}

function Get-AbPrimaryExeRelative {
    param(
        [Parameter(Mandatory)]
        [string]$SourceFolder
    )

    $exeFiles = Get-ChildItem -LiteralPath $SourceFolder -Recurse -File -Filter '*.exe' -ErrorAction SilentlyContinue |
        Where-Object {
            $_.FullName -notmatch '\\(\$PLUGINSDIR|uninstall|updater|update|crashpad|debug|redist|vc_redist)\\'
        }

    $exeFiles = $exeFiles | Where-Object {
    $_.Name -notmatch '^(MCAdmin|MultiUpdate|MultiCrashReport|unins|uninstall|updater|update|crashpad).*\.exe$'
    }
    
    if (-not $exeFiles) {
        throw "No .exe found under source folder: $SourceFolder"
    }

    $preferred = $exeFiles |
        Sort-Object `
            @{ Expression = { if ($_.BaseName -match $Plan.AppName) { 0 } else { 1 } } },
            @{ Expression = { $_.FullName.Length } },
            @{ Expression = { $_.Length }; Descending = $true } |
        Select-Object -First 1

    $sourceFull = (Resolve-Path -LiteralPath $SourceFolder).Path.TrimEnd('\')
    $exeFull    = (Resolve-Path -LiteralPath $preferred.FullName).Path

    return $exeFull.Substring($sourceFull.Length).TrimStart('\')
}

function Invoke-AbBuildBucket {
    param([hashtable]$Plan)

    if (-not $Plan.Actions.BuildBucket) {
        $Plan.Results.BuildBucket = 'Skipped'
        return $Plan
    }

    Write-AbHeader 'STAGE: BUILD BUCKET'

    $sourceFolder = $null

    if (
        $Plan.Results.Contains('Unpack') -and
        (Test-Path -LiteralPath $Plan.Results.Unpack)
    ) {
        $sourceFolder = $Plan.Results.Unpack
    }
    elseif ((Get-Item -LiteralPath $Plan.SourcePath).PSIsContainer) {
        $sourceFolder = $Plan.SourcePath
    }

    if (-not $sourceFolder) {
        throw 'No source folder available for portable bucket build.'
    }

    $primaryExeRelative = Get-AbPrimaryExeRelative -SourceFolder $sourceFolder

    Write-AbLine "SourceFolder       : $sourceFolder" Gray
    Write-AbLine "PrimaryExeRelative : $primaryExeRelative" Green

        if (Test-Path -LiteralPath $KnownScripts.PortableWorkflow) {
        Write-AbLine "Calling portable workflow:" Green
        Write-AbLine "  $($KnownScripts.PortableWorkflow)"

        [void](
            & $KnownScripts.PortableWorkflow `
            -AppName $Plan.AppName `
            -DisplayName $Plan.DisplayName `
            -VersionLabel $Plan.VersionLabel `
            -SourceFolder $sourceFolder `
            -PrimaryExeRelative $primaryExeRelative `
            -SourcePackage $Plan.SourcePath `
            -UnpackRoot $Plan.Paths.UnpackTarget `
            -ToolsRoot $Plan.Roots.ToolsRoot `
            -LibraryRoot 'C:\Library' `
            -ArchiveUnpacked `
            -AppendTrust `
            -WriteHashes `
            -OpenAfter `
            -Verbose
        )

        $Plan.Results.BuildBucket = Join-Path $Plan.Roots.ToolsRoot "apps\$($Plan.AppName)"
        return $Plan
    }

    if (Test-Path -LiteralPath $KnownScripts.PortableBuilder) {
        Write-AbLine "Calling portable builder:" Green
        Write-AbLine "  $($KnownScripts.PortableBuilder)"

        [void](
            & $KnownScripts.PortableBuilder `
            -AppName $Plan.AppName `
            -DisplayName $Plan.DisplayName `
            -VersionLabel $Plan.VersionLabel `
            -SourceFolder $sourceFolder `
            -PrimaryExeRelative $primaryExeRelative `
            -ToolsRoot $Plan.Roots.ToolsRoot `
            -LibraryRoot 'C:\Library' `
            -OpenAfter `
            -Verbose
        )

        $Plan.Results.BuildBucket = Join-Path $Plan.Roots.ToolsRoot "apps\$($Plan.AppName)"
        return $Plan
    }

    throw 'No portable bucket workflow/builder script found.'
}

function Invoke-AbTrust {
    param([hashtable]$Plan)

    if (-not $Plan.Actions.WriteTrustLedger) {
        $Plan.Results.TrustLedger = 'Skipped'
        return $Plan
    }

    Write-AbHeader 'STAGE: TRUST LEDGER'

    if ($Plan.Results.Contains('BuildBucket') -and $Plan.Results.BuildBucket -ne 'Skipped') {
        Write-AbLine 'Trust already handled by portable workflow via -AppendTrust / -WriteHashes.' Green
        $Plan.Results.TrustLedger = 'HandledByPortableWorkflow'
        return $Plan
    }

    Write-AbLine 'Writing basic SHA256 sidecar.' Yellow

    $trustDir = Ensure-AbDir (Join-Path $Plan.Paths.ArchiveTarget 'Trust')
    $hashPath = Join-Path $trustDir 'source.sha256.txt'

    if (-not (Get-Item -LiteralPath $Plan.SourcePath).PSIsContainer) {
        Get-FileHash -LiteralPath $Plan.SourcePath -Algorithm SHA256 |
            Format-List |
            Out-File -LiteralPath $hashPath -Encoding UTF8

        $Plan.Results.TrustLedger = $hashPath
    }
    else {
        $Plan.Results.TrustLedger = 'SkippedFolderSource'
    }

    return $Plan
}

function Invoke-AbRoute {
    param([hashtable]$Plan)

    if (-not $Plan.Actions.CreateRoute) {
        $Plan.Results.Route = 'Skipped'
        return $Plan
    }

    Write-AbHeader 'STAGE: ROUTE / SHIM'

    Write-AbLine 'Route helper parameter contract is not confirmed. Skipping external route helper for now.' Yellow
    Write-AbLine "Bucket target already exists at:" Green
    Write-AbLine "  $($Plan.Paths.BucketTarget)" Green

    $Plan.Results.Route = 'SkippedPendingAdapter'
    return $Plan
}

function Invoke-AbCleanup {
    param([hashtable]$Plan)

    Write-AbHeader 'STAGE: CLEANUP'

    if (
        (Test-AbLegacyPath -LiteralPath $Plan.SourcePath) -and
        (-not $Plan.Legacy.AllowLegacyWrite)
    ) {
        Write-AbLine 'Current source is still on E:\ and AllowLegacyWrite is not enabled.' Yellow
        Write-AbLine 'Move/delete cleanup disabled for legacy source.' Yellow
        $Plan.Results.Cleanup = 'LegacyCleanupBlocked'
        return $Plan
    }

    if ($Plan.Actions.DeleteSourceAfter) {
        $phrase = Read-Host 'Type DELETE-SOURCE to permanently delete original source'

        if ($phrase -ne $Plan.Safety.RequireDeletePhrase) {
            Write-AbLine 'Delete cancelled. Source preserved.' Yellow
            $Plan.Results.Cleanup = 'DeleteCancelled'
            return $Plan
        }

        if ($PSCmdlet.ShouldProcess($Plan.SourcePath, 'Delete original source')) {
            Remove-Item -LiteralPath $Plan.SourcePath -Recurse -Force
            $Plan.Results.Cleanup = 'DeletedSource'
        }

        return $Plan
    }

    if ($Plan.Actions.MoveSourceAfter) {
        $retiredRoot = Ensure-AbDir (Join-Path $Plan.Paths.ArchiveTarget 'RetiredSource')
        $sourceItem = Get-Item -LiteralPath $Plan.SourcePath -Force
        $dest = Join-Path $retiredRoot $sourceItem.Name

        if ($PSCmdlet.ShouldProcess($Plan.SourcePath, "Move source to $dest")) {
            Move-Item -LiteralPath $Plan.SourcePath -Destination $dest -Force
            $Plan.Results.Cleanup = $dest
        }

        return $Plan
    }

    Write-AbLine 'No cleanup selected. Source preserved.' Gray
    $Plan.Results.Cleanup = 'Preserved'

    return $Plan
}

function Write-AbManifest {
    param([hashtable]$Plan)

    Write-AbHeader 'STAGE: MANIFEST'

    Ensure-AbDir $Plan.Paths.LogDir | Out-Null

    $Plan | ConvertTo-Json -Depth 12 |
        Set-Content -LiteralPath $Plan.Paths.ManifestJson -Encoding UTF8

    $resultLines = $Plan.Results.GetEnumerator() |
        ForEach-Object { "- $($_.Key): $($_.Value)" }

    $md = @"
# AppBucket Import Summary

## Identity

- AppName: $($Plan.AppName)
- DisplayName: $($Plan.DisplayName)
- VersionLabel: $($Plan.VersionLabel)
- Category: $($Plan.Category)
- Mode: $($Plan.Mode)
- SourceKind: $($Plan.SourceKind)

## Legacy

- IsLegacySource: $($Plan.Legacy.IsLegacySource)
- UseLegacyPagoda: $($Plan.Legacy.UseLegacyPagoda)
- CopyLegacyToNewStage: $($Plan.Legacy.CopyLegacyToNewStage)
- AllowLegacyWrite: $($Plan.Legacy.AllowLegacyWrite)

## Paths

- SourcePath: $($Plan.SourcePath)
- UnpackTarget: $($Plan.Paths.UnpackTarget)
- ArchiveTarget: $($Plan.Paths.ArchiveTarget)
- BucketTarget: $($Plan.Paths.BucketTarget)
- LogDir: $($Plan.Paths.LogDir)

## Results

$($resultLines -join "`r`n")
"@

    Set-Content -LiteralPath $Plan.Paths.SummaryMd -Value $md -Encoding UTF8

    Write-AbLine "Manifest : $($Plan.Paths.ManifestJson)" Green
    Write-AbLine "Summary  : $($Plan.Paths.SummaryMd)" Green

    return $Plan
}

# ============================================================
# Main
# ============================================================

try {
    foreach ($root in $Roots.Values) {
        if ($root -like 'E:\*') {
            continue
        }

        Ensure-AbDir $root | Out-Null
    }

    $seed = @{
        SourcePath              = $SourcePath
        AppName                 = $AppName
        DisplayName             = $DisplayName
        VersionLabel            = $VersionLabel
        Category                = $Category
        Mode                    = $Mode

        Unpack                  = [bool]$Unpack
        ArchiveSource           = [bool]$ArchiveSource
        ArchiveExtracted        = [bool]$ArchiveExtracted
        BuildBucket             = [bool]$BuildBucket
        WriteTrustLedger        = [bool]$WriteTrustLedger
        CreateRoute             = [bool]$CreateRoute
        MoveSourceAfter         = [bool]$MoveSourceAfter
        DeleteSourceAfter       = [bool]$DeleteSourceAfter
        OpenFinalFolder         = [bool]$OpenFinalFolder

        UseLegacyPagoda         = [bool]$UseLegacyPagoda
        UseLegacyStaging        = [bool]$UseLegacyStaging
        CopyLegacyToNewStaging  = [bool]$CopyLegacyToNewStaging
        AllowLegacyWrite        = [bool]$AllowLegacyWrite
    }

    if ($Interactive -or -not $SourcePath) {
        $seed = Invoke-AbInteractivePrompt -Seed $seed
    }

    if (-not $seed.SourcePath) {
        throw 'SourcePath is required.'
    }

    if (-not (Test-Path -LiteralPath $seed.SourcePath)) {
        throw "SourcePath does not exist: $($seed.SourcePath)"
    }

    if (-not $seed.AppName) {
        $item = Get-Item -LiteralPath $seed.SourcePath -Force
        $seed.AppName = if ($item.PSIsContainer) {
            $item.Name
        }
        else {
            [IO.Path]::GetFileNameWithoutExtension($item.Name)
        }
    }

    if (-not $seed.DisplayName) {
        $seed.DisplayName = $seed.AppName
    }

    if (-not $seed.VersionLabel) {
        $seed.VersionLabel = 'manual'
    }

    $plan = New-AbPlan `
        -SourcePath $seed.SourcePath `
        -AppName $seed.AppName `
        -DisplayName $seed.DisplayName `
        -VersionLabel $seed.VersionLabel `
        -Category $seed.Category `
        -Mode $seed.Mode `
        -Unpack $seed.Unpack `
        -ArchiveSource $seed.ArchiveSource `
        -ArchiveExtracted $seed.ArchiveExtracted `
        -BuildBucket $seed.BuildBucket `
        -WriteTrustLedger $seed.WriteTrustLedger `
        -CreateRoute $seed.CreateRoute `
        -MoveSourceAfter $seed.MoveSourceAfter `
        -DeleteSourceAfter $seed.DeleteSourceAfter `
        -OpenFinalFolder $seed.OpenFinalFolder `
        -UseLegacyPagoda $seed.UseLegacyPagoda `
        -UseLegacyStaging $seed.UseLegacyStaging `
        -CopyLegacyToNewStaging $seed.CopyLegacyToNewStaging `
        -AllowLegacyWrite $seed.AllowLegacyWrite

    Show-AbPlan -Plan $plan

    if ($PlanOnly) {
        Write-AbLine 'PlanOnly selected. No changes made.' Yellow
        return
    }

    if ($Interactive) {
        $go = Ask-AbYesNo 'Execute this plan?' $true

        if (-not $go) {
            Write-AbLine 'Cancelled by operator.' Yellow
            return
        }
    }

    Ensure-AbDir $plan.Paths.LogDir | Out-Null

    if ($plan.Legacy.IsLegacySource) {
        Write-AbHeader 'LEGACY SAFETY GATE'

        Write-AbLine 'Source is on old Pagoda E:\.' Yellow
        Write-AbLine 'Default behavior is read/copy only. The live pipeline should operate on C:\ staging.' Yellow

        if (-not $plan.Legacy.AllowLegacyWrite) {
            $plan.Actions.DeleteSourceAfter = $false
            $plan.Actions.MoveSourceAfter = $false
        }

        if ($plan.Legacy.CopyLegacyToNewStage -or $Interactive) {
            $plan = Copy-AbLegacySourceToNewStaging -Plan $plan
        }
    }

    $plan = Invoke-AbUnpack      -Plan $plan
    $plan = Invoke-AbArchive     -Plan $plan
    $plan = Invoke-AbBuildBucket -Plan $plan
    $plan = Invoke-AbTrust       -Plan $plan
    $plan = Invoke-AbRoute       -Plan $plan
    $plan = Invoke-AbCleanup     -Plan $plan
    $plan = Write-AbManifest     -Plan $plan

    Write-AbHeader 'APPBUCKET COMPLETE'
    Write-AbLine "Manifest: $($plan.Paths.ManifestJson)" Green
    Write-AbLine "Summary : $($plan.Paths.SummaryMd)" Green

    if ($plan.Actions.OpenFinalFolder -and (Test-Path -LiteralPath $plan.Paths.BucketTarget)) {
        Invoke-Item -LiteralPath $plan.Paths.BucketTarget
    }
}
catch {
    Write-AbHeader 'APPBUCKET FAILED'
    Write-AbLine $_.Exception.Message Red
    throw
}