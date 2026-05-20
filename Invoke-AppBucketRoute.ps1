[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory)]
    [string]$AppName,

    [string]$DisplayName,

    [string]$VersionLabel = 'winget-installed',

    [ValidateSet('WingetInstalled','InstalledRecord','PortableExisting','RouteOnly')]
    [string]$Kind = 'RouteOnly',

    [string]$WingetId,

    [string]$InstalledRoot,

    [string[]]$ConfigRoot = @(),

    [string]$PrimaryExe,

    [string]$SourcePackage,

    [string]$UnpackedRoot,

    [string]$PortablePayloadRoot,

    [ValidateSet('Link','Copy','Move','Skip')]
    [string]$InstalledRootMode = 'Link',

    [ValidateSet('Link','Copy','Move','Skip')]
    [string]$ConfigMode = 'Link',

    [ValidateSet('Copy','Move','Skip')]
    [string]$SourcePackageMode = 'Copy',

    [ValidateSet('Copy','Move','Skip')]
    [string]$UnpackedMode = 'Copy',

    [ValidateSet('Copy','Move','Skip')]
    [string]$PortableMode = 'Copy',

    [ValidateSet('Append','Skip')]
    [string]$TrustMode = 'Append',

    [ValidateSet('CoreOnly','Executables','Binaries','All')]
    [string]$TrustScope = 'CoreOnly',

    [string]$ToolsRoot = 'C:\Tools',

    [string]$LibraryRoot = 'C:\Library',

    [switch]$AllowMoveInstalledRoot,

    [switch]$AllowBroadUnpackRoot,

    [switch]$Force,

    [switch]$NoTranscript
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($DisplayName)) {
    $DisplayName = $AppName
}

$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

$AppsRoot = Join-Path $ToolsRoot 'apps'
$BinRoot  = Join-Path $ToolsRoot '_bin'

$AppRoot      = Join-Path $AppsRoot $AppName
$VersionRoot  = Join-Path $AppRoot "versions\$VersionLabel"
$CurrentLink  = Join-Path $AppRoot 'current'
$MetaRoot     = Join-Path $AppRoot 'meta'
$LauncherRoot = Join-Path $AppRoot 'launchers'
$DocsRoot     = Join-Path $AppRoot 'docs'
$LogRoot      = Join-Path $AppRoot 'logs'

$RepoSourceRoot      = Join-Path $LibraryRoot "Packages\repo\apps\$AppName\$VersionLabel\source"
$ArchiveRoot         = Join-Path $LibraryRoot "Packages\archives\apps\$AppName\$VersionLabel"
$UnpackedArchiveRoot = Join-Path $ArchiveRoot "unpacked-$Stamp"
$ManifestRoot        = Join-Path $LibraryRoot "Packages\manifests\apps\$AppName"
$RunLogRoot          = Join-Path $LibraryRoot "Logs\Scripts\AppBucket\$AppName-route-$Stamp"
$TrustHelper         = Join-Path $PSScriptRoot 'Add-AppBucketTrustLedgerEntry.ps1'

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

function Copy-TreeSafe {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
        throw "Source directory missing: $Source"
    }

    Ensure-Directory -Path $Destination

    robocopy $Source $Destination /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1

    if ($LASTEXITCODE -gt 7) {
        throw "Robocopy failed with exit code $LASTEXITCODE"
    }

    Write-Ok "Copied tree: $Source -> $Destination"
}

function Move-TreeSafe {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )

    if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
        throw "Source directory missing: $Source"
    }

    if (Test-Path -LiteralPath $Destination) {
        $Destination = "$Destination.collision-$Stamp"
    }

    Ensure-Directory -Path (Split-Path -Path $Destination -Parent)
    Move-Item -LiteralPath $Source -Destination $Destination -Force
    Write-Ok "Moved tree: $Source -> $Destination"
}

function Copy-Or-MoveFile {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$DestinationDirectory,
        [ValidateSet('Copy','Move')]
        [string]$Mode
    )

    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) {
        throw "Source file missing: $Source"
    }

    Ensure-Directory -Path $DestinationDirectory

    $Leaf = Split-Path -Path $Source -Leaf
    $Destination = Join-Path $DestinationDirectory $Leaf

    if (Test-Path -LiteralPath $Destination) {
        $Base = [IO.Path]::GetFileNameWithoutExtension($Leaf)
        $Ext = [IO.Path]::GetExtension($Leaf)
        $Destination = Join-Path $DestinationDirectory "$Base.collision-$Stamp$Ext"
    }

    if ($Mode -eq 'Copy') {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force
        Write-Ok "Copied file: $Source -> $Destination"
    }
    else {
        Move-Item -LiteralPath $Source -Destination $Destination -Force
        Write-Ok "Moved file: $Source -> $Destination"
    }

    return $Destination
}

function Get-UnpackedItemKind {
    param([Parameter(Mandatory)][System.IO.FileSystemInfo]$Item)

    if ($Item.PSIsContainer) {
        if ($Item.Name -match '^\$PLUGINSDIR$|plugin|nsis') { return 'nsis-plugin-sdir' }
        if ($Item.Name -match 'payload|extract|unpack|expanded') { return 'extracted-payload' }
        if ($Item.Name -match 'bin|app|runtime|portable') { return 'runtime-payload' }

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

function Add-Trust {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Role,
        [string]$SourcePath,
        [string]$DestinationPath
    )

    if ($TrustMode -ne 'Append') {
        return
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Verbose "Trust target is not a file; skipping: $Path"
        return
    }

    $Ext = [IO.Path]::GetExtension($Path).ToLowerInvariant()

    $IsCoreRole      = $Role -match '^(live-primary-exe|repo-source-package|installed-primary-exe|squirrel-update-exe|source-package)$'
    $IsExecutableish = $Ext -match '^\.(exe|msi|msix|msixbundle|appx|appxbundle|paf|cmd|bat|ps1)$'
    $IsBinary        = $Ext -match '^\.(exe|dll|sys|ocx|msi|msix|appx|appxbundle)$'

    switch ($TrustScope) {
        'CoreOnly' {
            if (-not $IsCoreRole) {
                Write-Verbose "Trust skipped by CoreOnly: [$Role] $Path"
                return
            }
        }
        'Executables' {
            if (-not ($IsCoreRole -or $IsExecutableish)) {
                Write-Verbose "Trust skipped by Executables: [$Role] $Path"
                return
            }
        }
        'Binaries' {
            if (-not ($IsCoreRole -or $IsBinary)) {
                Write-Verbose "Trust skipped by Binaries: [$Role] $Path"
                return
            }
        }
        'All' { }
    }

    if (-not (Test-Path -LiteralPath $TrustHelper -PathType Leaf)) {
        Write-Warn2 "Trust helper missing; skipping: $TrustHelper"
        return
    }

    & $TrustHelper `
        -Path $Path `
        -AppName $AppName `
        -VersionLabel $VersionLabel `
        -Role $Role `
        -SourcePath $SourcePath `
        -DestinationPath $DestinationPath `
        -Workflow 'Invoke-AppBucketRoute' | Out-Null
}

function Route-Directory {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [ValidateSet('Link','Copy','Move','Skip')]
        [string]$Mode,
        [string]$Role
    )

    if ($Mode -eq 'Skip') {
        Write-Warn2 "Skipped ${Role}: $Source"
        return $null
    }

    if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
        Write-Warn2 "$Role source missing: $Source"
        return $null
    }

    if ($Mode -eq 'Link') {
        Set-SafeJunction -Path $Destination -Target $Source
    }
    elseif ($Mode -eq 'Copy') {
        Copy-TreeSafe -Source $Source -Destination $Destination
    }
    elseif ($Mode -eq 'Move') {
        Move-TreeSafe -Source $Source -Destination $Destination
    }

    return [pscustomobject]@{
        role = $Role
        mode = $Mode
        source = $Source
        destination = $Destination
    }
}

function Archive-UnpackedByType {
    param(
        [Parameter(Mandatory)][string]$Root,
        [ValidateSet('Copy','Move','Skip')]
        [string]$Mode
    )

    if ($Mode -eq 'Skip') {
        Write-Warn2 "Skipped unpacked archive."
        return @()
    }

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        Write-Warn2 "Unpacked root missing: $Root"
        return @()
    }

    $ResolvedRoot = (Resolve-Path -LiteralPath $Root).Path
    $BroadRoot = 'C:\Users\Throwaway3\_staging\03_UNPACK'

    if ($ResolvedRoot.TrimEnd('\') -ieq $BroadRoot.TrimEnd('\') -and -not $AllowBroadUnpackRoot) {
        throw "Refusing broad unpack root without -AllowBroadUnpackRoot: $ResolvedRoot"
    }

    Ensure-Directory -Path $UnpackedArchiveRoot

    $Routed = @()

    foreach ($Child in Get-ChildItem -LiteralPath $Root -Force) {
        $Kind = Get-UnpackedItemKind -Item $Child
        $KindRoot = Join-Path $UnpackedArchiveRoot $Kind
        Ensure-Directory -Path $KindRoot

        if ($Child.PSIsContainer) {
            $Destination = Join-Path $KindRoot $Child.Name

            if ($Mode -eq 'Copy') {
                Copy-TreeSafe -Source $Child.FullName -Destination $Destination
            }
            else {
                Move-TreeSafe -Source $Child.FullName -Destination $Destination
            }
        }
        else {
            $Destination = Copy-Or-MoveFile -Source $Child.FullName -DestinationDirectory $KindRoot -Mode $Mode
        }

        $Routed += [pscustomobject]@{
            role = 'unpacked'
            kind = $Kind
            mode = $Mode
            source = $Child.FullName
            destination = $Destination
        }

        if (Test-Path -LiteralPath $Destination -PathType Leaf) {
            Add-Trust -Path $Destination -Role "unpacked-$Kind" -SourcePath $Child.FullName -DestinationPath $Destination
        }
    }

    return $Routed
}

Write-Banner "APPBUCKET ROUTE: $AppName"

Write-Host "Kind              : $Kind" -ForegroundColor Gray
Write-Host "VersionLabel      : $VersionLabel" -ForegroundColor Gray
Write-Host "InstalledRootMode : $InstalledRootMode" -ForegroundColor Gray
Write-Host "ConfigMode        : $ConfigMode" -ForegroundColor Gray
Write-Host "SourcePackageMode : $SourcePackageMode" -ForegroundColor Gray
Write-Host "UnpackedMode      : $UnpackedMode" -ForegroundColor Gray
Write-Host "PortableMode      : $PortableMode" -ForegroundColor Gray
Write-Host "TrustMode         : $TrustMode" -ForegroundColor Gray
Write-Host "TrustScope        : $TrustScope" -ForegroundColor Gray
Write-Host "AppRoot           : $AppRoot" -ForegroundColor Gray
Write-Host "VersionRoot       : $VersionRoot" -ForegroundColor Gray

if ($InstalledRootMode -eq 'Move' -and -not $AllowMoveInstalledRoot) {
    throw "Refusing to move installed root without -AllowMoveInstalledRoot. Use Link or Copy for winget-installed apps."
}

foreach ($Dir in @(
    $AppRoot,
    (Join-Path $AppRoot 'versions'),
    $VersionRoot,
    $MetaRoot,
    $LauncherRoot,
    $DocsRoot,
    $LogRoot,
    $RepoSourceRoot,
    $ArchiveRoot,
    $ManifestRoot,
    $RunLogRoot,
    $BinRoot
)) {
    Ensure-Directory -Path $Dir
}

$TranscriptStarted = $false
$RouteResults = @()

try {
    if (-not $NoTranscript) {
        Start-Transcript -Path (Join-Path $RunLogRoot "AppBucketRoute-$AppName-$Stamp.transcript.txt") -Force | Out-Null
        $TranscriptStarted = $true
    }

    Write-Step "CURRENT LINK"
    Set-SafeJunction -Path $CurrentLink -Target $VersionRoot

    if ($InstalledRoot) {
        Write-Step "ROUTE INSTALLED ROOT" Magenta
        $RouteResults += Route-Directory `
            -Source $InstalledRoot `
            -Destination (Join-Path $VersionRoot '01_INSTALLED_ROOT') `
            -Mode $InstalledRootMode `
            -Role 'installed-root'
    }

    if ($ConfigRoot.Count -gt 0) {
        Write-Step "ROUTE CONFIG ROOTS" Magenta
        $Index = 10

        foreach ($Cfg in $ConfigRoot) {
            if ([string]::IsNullOrWhiteSpace($Cfg)) { continue }

            $Leaf = Split-Path -Path $Cfg -Leaf
            if ([string]::IsNullOrWhiteSpace($Leaf)) { $Leaf = 'ConfigRoot' }

            $SafeLeaf = $Leaf -replace '[^\w\.-]', '_'
            $Dest = Join-Path $VersionRoot ("{0:00}_CONFIG_{1}" -f $Index, $SafeLeaf)

            $RouteResults += Route-Directory `
                -Source $Cfg `
                -Destination $Dest `
                -Mode $ConfigMode `
                -Role 'config-root'

            $Index++
        }
    }

    if ($PortablePayloadRoot) {
        Write-Step "ROUTE PORTABLE PAYLOAD" Cyan
        $RouteResults += Route-Directory `
            -Source $PortablePayloadRoot `
            -Destination $VersionRoot `
            -Mode $PortableMode `
            -Role 'portable-payload'
    }

    $RepoPackage = $null

    if ($SourcePackage -and $SourcePackageMode -ne 'Skip') {
        Write-Step "ROUTE SOURCE PACKAGE TO REPO" Yellow

        $RepoPackage = Copy-Or-MoveFile `
            -Source $SourcePackage `
            -DestinationDirectory $RepoSourceRoot `
            -Mode $SourcePackageMode

        $RouteResults += [pscustomobject]@{
            role = 'source-package'
            mode = $SourcePackageMode
            source = $SourcePackage
            destination = $RepoPackage
        }

        Add-Trust -Path $RepoPackage -Role 'repo-source-package' -SourcePath $SourcePackage -DestinationPath $RepoPackage
    }

    if ($PrimaryExe) {
        Add-Trust -Path $PrimaryExe -Role 'installed-primary-exe' -SourcePath $InstalledRoot -DestinationPath $PrimaryExe
    }

    if ($UnpackedRoot) {
        Write-Step "ROUTE UNPACKED FILES BY DETECTED TYPE" Yellow
        $RouteResults += Archive-UnpackedByType -Root $UnpackedRoot -Mode $UnpackedMode
    }

    Write-Step "WRITE MANIFESTS / METADATA" Cyan

    if (Test-Path -LiteralPath $VersionRoot) {
        Get-ChildItem -LiteralPath $VersionRoot -Recurse -Force -ErrorAction SilentlyContinue |
            Select-Object FullName, Mode, Length, LastWriteTime |
            Format-Table -AutoSize |
            Out-String -Width 300 |
            Set-Content -LiteralPath (Join-Path $ManifestRoot "$AppName-$VersionLabel-versionroot-filelist.txt") -Encoding UTF8
    }

    $Meta = [ordered]@{
        app_name = $AppName
        display_name = $DisplayName
        kind = $Kind
        version_label = $VersionLabel
        winget_id = $WingetId
        app_root = $AppRoot
        version_root = $VersionRoot
        current_link = $CurrentLink
        installed_root = $InstalledRoot
        config_root = $ConfigRoot
        primary_exe = $PrimaryExe
        source_package = $SourcePackage
        unpacked_root = $UnpackedRoot
        portable_payload_root = $PortablePayloadRoot
        modes = [ordered]@{
            installed_root = $InstalledRootMode
            config = $ConfigMode
            source_package = $SourcePackageMode
            unpacked = $UnpackedMode
            portable = $PortableMode
            trust = $TrustMode
            trust_scope = $TrustScope
        }
        route_results = $RouteResults
        repo_source_root = $RepoSourceRoot
        unpacked_archive_root = $UnpackedArchiveRoot
        manifest_root = $ManifestRoot
        run_log_root = $RunLogRoot
        created_local = (Get-Date).ToString('s')
        created_utc = (Get-Date).ToUniversalTime().ToString('o')
    }

    $Meta |
        ConvertTo-Json -Depth 14 |
        Set-Content -LiteralPath (Join-Path $MetaRoot 'route.last.json') -Encoding UTF8

    Write-Step "VERIFY" Green

    Get-Item -LiteralPath $CurrentLink -Force | Select-Object FullName, LinkType, Target
    Get-ChildItem -LiteralPath $VersionRoot -Force -ErrorAction SilentlyContinue | Select-Object Name, FullName, LinkType, Target
    Write-Ok "Route complete: $AppName"
}
finally {
    if ($TranscriptStarted) {
        Stop-Transcript | Out-Null
    }
}


