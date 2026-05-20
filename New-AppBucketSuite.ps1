#Requires -Version 7.0
<#
PAGODA_SCRIPT_META:
  id: New-AppBucketSuite
  title: New AppBucket Suite Scaffold
  status: candidate
  lifecycle: active
  owner: Rob
  system: Pagoda
  shell: PowerShell 7.x
  canonical_path: C:\Library\Scripts\tooling\AppBucket\current\New-AppBucketSuite.ps1
  domain_tags:
    - dev
    - 0t
    - sy
  role: suite_bucket_scaffolder
  modifies_files: true
  supports_whatif: true
  junction_policy: do_not_traverse_by_default
  logs_to: C:\Logs\SOP_Admin\AppBucket
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$SuiteName,

    [string]$ToolsRoot = 'C:\Tools',
    [string]$LogRoot = 'C:\Logs\SOP_Admin\AppBucket',
    [string]$WingetLinkRoot = (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'),
    [string]$WingetPackageId = 'Microsoft.Sysinternals.Suite',

    [ValidateSet('Minimal', 'Normal', 'Detailed', 'Diagnostic')]
    [string]$OutputStyle = 'Detailed',

    [ValidateSet('UseLinksOnly', 'ResolveTargetAndLaunch')]
    [string]$LaunchMode = 'UseLinksOnly',

    [string[]]$SelectedTools = @('procexp', 'procmon', 'autoruns', 'tcpview', 'rammap'),
    [hashtable]$ToolLinkFileNameMap = @{},

    [switch]$CreateGlobalBinShims,
    [string]$GlobalBinRoot = 'C:\Tools\bin',

    [switch]$CreateStartMenuShortcuts,
    [string]$StartMenuRoot = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\AppBucket",

    [switch]$CreateDesktopShortcuts,
    [string]$DesktopRoot = "$env:USERPROFILE\Desktop",

    [switch]$ForceRewrite,
    [switch]$SkipReadme,
    [switch]$SkipManifests,
    [switch]$SkipInventory,
    [switch]$SkipTranscript,

    [switch]$EnablePathAllowListValidation,
    [string[]]$AllowedWingetLinkRootPrefixes = @($env:LOCALAPPDATA),

    [switch]$IncludeFileIntegrityInManifests,
    [switch]$IncludeAuthenticodeInManifests,

    [string]$DryRunReportPath,

    [int]$MaxTraversalDepth = 2,
    [int]$MaxDiscoveredItems = 500,

    [switch]$OpenFolder
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$ScriptVersion = '2.0.0'

$SuiteRoot    = Join-Path $ToolsRoot "apps\$SuiteName"
$LauncherRoot = Join-Path $SuiteRoot 'launchers'
$ShimRoot     = Join-Path $SuiteRoot 'shims'
$ShortcutRoot = Join-Path $SuiteRoot 'shortcuts'
$ManifestRoot = Join-Path $SuiteRoot 'manifests'
$DocsRoot     = Join-Path $SuiteRoot 'docs'
$MetaRoot     = Join-Path $SuiteRoot '_meta'
$SuiteLogRoot = Join-Path $SuiteRoot 'logs'
$AppRoot      = Join-Path $SuiteRoot 'app'
$ManagedRoot  = Join-Path $AppRoot 'managed\winget'

$RunLog = Join-Path $LogRoot "New-AppBucketSuite_$SuiteName`_$Stamp.log"
$SessionLog = New-Object System.Collections.Generic.List[object]
$Failures = New-Object System.Collections.Generic.List[string]
$Warnings = New-Object System.Collections.Generic.List[string]
$PlannedOperations = New-Object System.Collections.Generic.List[object]

function Write-Banner {
    param([string]$Text)
    Write-Host ''
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
    Write-Host ("  " + $Text) -ForegroundColor Cyan
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
}

function Write-Ui {
    param(
        [string]$Message,
        [ValidateSet('Info', 'Ok', 'Warn', 'Error', 'Action', 'Debug')]
        [string]$Level = 'Info',
        [int]$Indent = 0
    )

    $prefix = (' ' * ($Indent * 2))
    $stamp = (Get-Date).ToString('HH:mm:ss')

    switch ($Level) {
        'Info'   { $icon = '[i]';  $color = 'Cyan' }
        'Ok'     { $icon = '[+]';  $color = 'Green' }
        'Warn'   { $icon = '[!]';  $color = 'Yellow' }
        'Error'  { $icon = '[x]';  $color = 'Red' }
        'Action' { $icon = '[>]';  $color = 'Magenta' }
        'Debug'  { $icon = '[d]';  $color = 'DarkGray' }
    }

    if ($OutputStyle -in @('Detailed', 'Diagnostic') -or $Level -in @('Warn', 'Error', 'Ok')) {
        Write-Host "$prefix$icon [$stamp] $Message" -ForegroundColor $color
    }

    $SessionLog.Add([pscustomobject]@{ Time = $stamp; Level = $Level; Message = $Message })
}

function Write-StepProgress {
    param(
        [string]$Activity,
        [string]$Status,
        [int]$Current,
        [int]$Total,
        [int]$Id = 1
    )

    $safeTotal = [Math]::Max($Total, 1)
    $percent = [Math]::Min([Math]::Floor(($Current / $safeTotal) * 100), 100)
    Write-Progress -Id $Id -Activity $Activity -Status $Status -PercentComplete $percent
}

function New-DirectorySafe {
    param([string]$Path)

    $PlannedOperations.Add([pscustomobject]@{ Type='mkdir'; Path=$Path; Reason='Create directory' })
    if ($PSCmdlet.ShouldProcess($Path, 'Create directory')) {
        if (-not (Test-Path -LiteralPath $Path)) {
            New-Item -ItemType Directory -Force -Path $Path | Out-Null
            Write-Ui "Created directory: $Path" -Level Ok -Indent 1
        }
        else {
            Write-Ui "Directory already exists (idempotent): $Path" -Level Info -Indent 1
        }
    }
}

function Set-ContentSafe {
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [string]$Value,
        [ValidateSet('UTF8', 'ASCII')] [string]$Encoding = 'UTF8',
        [string]$Reason = 'Write file'
    )

    $exists = Test-Path -LiteralPath $Path
    $same = $false

    if ($exists) {
        try {
            $current = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
            $same = ($current -eq $Value)
        }
        catch {
            $Warnings.Add("Unable to compare existing content for $Path : $($_.Exception.Message)")
        }
    }

    if ($same -and -not $ForceRewrite) {
        Write-Ui "Unchanged file skipped (idempotent): $Path" -Level Info -Indent 2
        return
    }

    $PlannedOperations.Add([pscustomobject]@{ Type='write'; Path=$Path; Reason=$Reason })
    if ($PSCmdlet.ShouldProcess($Path, $Reason)) {
        Set-Content -LiteralPath $Path -Value $Value -Encoding $Encoding
        Write-Ui "Wrote file: $Path" -Level Ok -Indent 2
    }
}

function ConvertTo-SafeFileName { param([string]$Name) return ($Name -replace '[^\w\.-]', '_') }

function Test-SafeTarget {
    param([string]$TargetPath)
    if (-not $TargetPath) { return $false }

    try {
        if ($TargetPath.Length -gt 32000) { return $false }
        $item = Get-Item -LiteralPath $TargetPath -ErrorAction Stop
        if ($item.PSIsContainer) { return $false }
        return $true
    }
    catch { return $false }
}


function Test-PathPrefixAllowed {
    param([string]$PathToCheck, [string[]]$AllowedPrefixes)
    foreach ($prefix in $AllowedPrefixes) {
        if ([string]::IsNullOrWhiteSpace($prefix)) { continue }
        if ($PathToCheck.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-FileIntegrityMetadata {
    param([string]$Path)
    $result = [ordered]@{}
    if (-not (Test-Path -LiteralPath $Path)) { return $result }
    try { $h = Get-FileHash -LiteralPath $Path -Algorithm SHA256; $result.sha256 = $h.Hash } catch {}
    try { $i = Get-Item -LiteralPath $Path; $result.length = $i.Length } catch {}
    return $result
}

function New-LauncherScript {
    param([string]$ToolName, [string]$LinkPath, [string]$LauncherPath)

    $defaultResolve = '$LaunchMode'
    $launcherContent = @"
#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments)]
    [string[]]`$Arguments,
    [switch]`$ResolveTarget
)
`$DefaultResolve = '$defaultResolve'

Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'

`$Exe = '$LinkPath'
if (-not (Test-Path -LiteralPath `$Exe)) {
    throw "Launcher target not found: `$Exe"
}

`$Item = Get-Item -LiteralPath `$Exe
if ((`$ResolveTarget -or `$DefaultResolve -eq 'ResolveTargetAndLaunch') -and `$Item.LinkType -and `$Item.Target) {
    if (Test-Path -LiteralPath `$Item.Target) {
        Start-Process -FilePath `$Item.Target -ArgumentList `$Arguments
        exit 0
    }
}

Start-Process -FilePath `$Exe -ArgumentList `$Arguments
"@

    Set-ContentSafe -Path $LauncherPath -Value $launcherContent -Encoding UTF8 -Reason "Create launcher for $ToolName"
}

function New-CmdShim {
    param([string]$ToolName, [string]$LauncherPath, [string]$ShimPath)

    $shimContent = @"
@echo off
pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "$LauncherPath" %*
"@

    Set-ContentSafe -Path $ShimPath -Value $shimContent -Encoding ASCII -Reason "Create CMD shim for $ToolName"
}

function New-Shortcut {
    param([string]$ShortcutPath, [string]$TargetPath, [string]$WorkingDirectory, [string]$Description)

    if ($PSCmdlet.ShouldProcess($ShortcutPath, 'Create Windows shortcut')) {
        $Shell = New-Object -ComObject WScript.Shell
        $Shortcut = $Shell.CreateShortcut($ShortcutPath)
        $Shortcut.TargetPath = $TargetPath
        $Shortcut.WorkingDirectory = $WorkingDirectory
        $Shortcut.Description = $Description
        $Shortcut.Save()
        Write-Ui "Shortcut created: $ShortcutPath" -Level Ok -Indent 2
    }
}

function New-ToolManifest {
    param([pscustomobject]$Tool, [string]$ManifestPath, [string]$LauncherPath, [string]$ShimPath, [string]$ShortcutPath)

    $integrityLines = ''
    if ($IncludeFileIntegrityInManifests) {
        $meta = Get-FileIntegrityMetadata -Path $Tool.LinkPath
        if ($meta.Contains('sha256')) { $integrityLines += "sha256: $($meta.sha256)`n" }
        if ($meta.Contains('length')) { $integrityLines += "file_size: $($meta.length)`n" }
    }
    if ($IncludeAuthenticodeInManifests) {
        try {
            $sig = Get-AuthenticodeSignature -FilePath $Tool.LinkPath
            $integrityLines += "authenticode_status: $($sig.Status)`n"
            if ($sig.SignerCertificate) { $integrityLines += "signer_subject: $($sig.SignerCertificate.Subject)`n" }
        } catch { $integrityLines += "authenticode_status: unavailable`n" }
    }

    $manifest = @"
tool: $($Tool.ToolName)
suite: $SuiteName
status: active
payload_model: winget_managed
launch_model: pagoda_wrapper
winget_package_id: $WingetPackageId
link_path: $($Tool.LinkPath)
resolved_target: $($Tool.Target)
launcher: $LauncherPath
shim: $ShimPath
shortcut: $ShortcutPath
generated: $((Get-Date).ToString('s'))
script_version: $ScriptVersion
$integrityLines"@

    Set-ContentSafe -Path $ManifestPath -Value $manifest -Encoding UTF8 -Reason "Create manifest for $($Tool.ToolName)"
}

if (-not $SkipTranscript) {
    New-DirectorySafe -Path $LogRoot
    Start-Transcript -Path $RunLog -Force | Out-Null
}

try {
    Write-Banner "AppBucket Suite Scaffold :: $SuiteName"
    Write-Ui "Version: $ScriptVersion" -Level Info
    Write-Ui "Mode: $OutputStyle | LaunchMode: $LaunchMode" -Level Info

    $pathsToCreate = @($SuiteRoot,$LauncherRoot,$ShimRoot,$ShortcutRoot,$ManifestRoot,$DocsRoot,$MetaRoot,$SuiteLogRoot,$AppRoot,$ManagedRoot)
    if ($CreateGlobalBinShims) { $pathsToCreate += $GlobalBinRoot }
    if ($CreateStartMenuShortcuts) { $pathsToCreate += $StartMenuRoot }
    if ($CreateDesktopShortcuts) { $pathsToCreate += $DesktopRoot }

    for ($i = 0; $i -lt $pathsToCreate.Count; $i++) {
        Write-StepProgress -Activity 'Creating folder structure' -Status $pathsToCreate[$i] -Current ($i + 1) -Total $pathsToCreate.Count -Id 1
        New-DirectorySafe -Path $pathsToCreate[$i]
    }
    Write-Progress -Id 1 -Activity 'Creating folder structure' -Completed

    if (-not (Test-Path -LiteralPath $WingetLinkRoot)) {
        throw "WinGet links root not found: $WingetLinkRoot"
    }

    if ($EnablePathAllowListValidation) {
        if (-not (Test-PathPrefixAllowed -PathToCheck $WingetLinkRoot -AllowedPrefixes $AllowedWingetLinkRootPrefixes)) {
            throw "WingetLinkRoot is outside allowed prefixes. Root: $WingetLinkRoot Allowed: $($AllowedWingetLinkRootPrefixes -join ', ')"
        }
    }

    Write-Ui 'Discovering tool link entries...' -Level Action

    $discovered = foreach ($tool in $SelectedTools) {
        $candidates = @()
        if ($ToolLinkFileNameMap.ContainsKey($tool)) { $candidates += (Join-Path $WingetLinkRoot $ToolLinkFileNameMap[$tool]) }
        $candidates += @( (Join-Path $WingetLinkRoot "$tool.exe"), (Join-Path $WingetLinkRoot "$tool`64.exe"), (Join-Path $WingetLinkRoot "$tool`32.exe") )

        $match = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $match) {
            $msg = "Tool not found in WinGet links: $tool"
            Write-Ui $msg -Level Warn -Indent 1
            $Warnings.Add($msg)
            continue
        }

        $item = Get-Item -LiteralPath $match
        [pscustomobject]@{ ToolName=$tool; LinkPath=$item.FullName; LinkType=$item.LinkType; Target=$item.Target; Exists=$true }
    }

    if (-not $discovered -or $discovered.Count -eq 0) {
        throw 'No selected tools were discovered. Adjust SelectedTools / ToolLinkFileNameMap / WingetLinkRoot.'
    }

    if ($discovered.Count -gt $MaxDiscoveredItems) {
        throw "Safety stop: discovered count ($($discovered.Count)) exceeds MaxDiscoveredItems ($MaxDiscoveredItems)."
    }

    for ($j = 0; $j -lt $discovered.Count; $j++) {
        $tool = $discovered[$j]
        Write-StepProgress -Activity 'Scaffolding tools' -Status $tool.ToolName -Current ($j + 1) -Total $discovered.Count -Id 2

        $safeName = ConvertTo-SafeFileName $tool.ToolName
        $launcherPath = Join-Path $LauncherRoot "$safeName.ps1"
        $shimPath = Join-Path $ShimRoot "$safeName.cmd"
        $shortcutPath = Join-Path $ShortcutRoot "$safeName.lnk"
        $manifestPath = Join-Path $ManifestRoot "$safeName.manifest.yaml"

        Write-Ui "Scaffolding tool: $($tool.ToolName)" -Level Action -Indent 1

        New-LauncherScript -ToolName $tool.ToolName -LinkPath $tool.LinkPath -LauncherPath $launcherPath
        New-CmdShim -ToolName $tool.ToolName -LauncherPath $launcherPath -ShimPath $shimPath
        New-Shortcut -ShortcutPath $shortcutPath -TargetPath $shimPath -WorkingDirectory $SuiteRoot -Description "$SuiteName launcher for $($tool.ToolName)"

        if ($CreateStartMenuShortcuts) {
            New-Shortcut -ShortcutPath (Join-Path $StartMenuRoot "$safeName.lnk") -TargetPath $shimPath -WorkingDirectory $SuiteRoot -Description "$SuiteName launcher for $($tool.ToolName)"
        }

        if ($CreateDesktopShortcuts) {
            New-Shortcut -ShortcutPath (Join-Path $DesktopRoot "$safeName.lnk") -TargetPath $shimPath -WorkingDirectory $SuiteRoot -Description "$SuiteName launcher for $($tool.ToolName)"
        }

        if (-not $SkipManifests) {
            New-ToolManifest -Tool $tool -ManifestPath $manifestPath -LauncherPath $launcherPath -ShimPath $shimPath -ShortcutPath $shortcutPath
        }

        if ($CreateGlobalBinShims) {
            $globalShimPath = Join-Path $GlobalBinRoot "$safeName.cmd"
            if ($PSCmdlet.ShouldProcess($globalShimPath, "Create global bin shim for $($tool.ToolName)")) {
                Copy-Item -LiteralPath $shimPath -Destination $globalShimPath -Force
                Write-Ui "Global shim created: $globalShimPath" -Level Ok -Indent 2
            }
        }
    }
    Write-Progress -Id 2 -Activity 'Scaffolding tools' -Completed

    if (-not $SkipManifests) {
        $suiteManifestPath = Join-Path $ManifestRoot 'suite.manifest.yaml'
        $toolYaml = ($discovered | ForEach-Object { "  - name: $($_.ToolName)`n    link: $($_.LinkPath)`n    target: $($_.Target)" }) -join "`n"

        $suiteManifest = @"
suite: $SuiteName
status: active
bucket_type: suite
payload_model: winget_managed
launch_model: pagoda_wrappers
suite_root: $SuiteRoot
winget_package_id: $WingetPackageId
winget_links_root: $WingetLinkRoot
generated: $((Get-Date).ToString('s'))
script_version: $ScriptVersion
tools:
$toolYaml
"@
        Set-ContentSafe -Path $suiteManifestPath -Value $suiteManifest -Encoding UTF8 -Reason 'Create suite manifest'
    }

    if (-not $SkipReadme) {
        $readmePath = Join-Path $DocsRoot 'README.md'
        $toolList = ($discovered | ForEach-Object { "- `$($_.ToolName)`: `$($_.LinkPath)`" }) -join "`n"
        $readme = @"
# $SuiteName

Pagoda AppBucket suite scaffold generated by New-AppBucketSuite.ps1.

## Features
- Idempotent writes (skips unchanged files unless -ForceRewrite).
- -WhatIf support via SupportsShouldProcess.
- Optional Start Menu / Desktop shortcuts.
- Optional global bin shims.
- Tool name -> link filename override map.

## Canonical paths
- Suite root: $SuiteRoot
- Launchers: $LauncherRoot
- Shims: $ShimRoot
- Shortcuts: $ShortcutRoot
- Manifests: $ManifestRoot

## Selected tools
$toolList

## Safety notes
- Script does **not** recursively copy payload trees.
- Script does **not** traverse junction/reparse trees.
- Use WinGet link entries as pointers; payload ownership remains external.
"@
        Set-ContentSafe -Path $readmePath -Value $readme -Encoding UTF8 -Reason 'Create README'
    }

    if (-not $SkipInventory) {
        $inventoryPath = Join-Path $MetaRoot "inventory_$Stamp.json"
        $inventory = [pscustomobject]@{
            suite = $SuiteName
            generated = (Get-Date).ToString('s')
            scriptVersion = $ScriptVersion
            outputStyle = $OutputStyle
            tools = $discovered
            warnings = $Warnings
            failures = $Failures
        }
        $json = $inventory | ConvertTo-Json -Depth 8
        Set-ContentSafe -Path $inventoryPath -Value $json -Encoding UTF8 -Reason 'Create JSON inventory'
    }

    if ($DryRunReportPath) {
        $planned = [pscustomobject]@{ suite=$SuiteName; generated=(Get-Date).ToString('s'); whatIf=$WhatIfPreference; operations=$PlannedOperations }
        $planned | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $DryRunReportPath -Encoding UTF8
        Write-Ui "Dry-run report written: $DryRunReportPath" -Level Ok
    }

    Write-Banner 'Scaffold completed successfully'
    Write-Ui "Suite root : $SuiteRoot" -Level Ok
    Write-Ui "Launchers  : $LauncherRoot" -Level Ok
    Write-Ui "Shims      : $ShimRoot" -Level Ok
    Write-Ui "Shortcuts  : $ShortcutRoot" -Level Ok
    if (-not $SkipTranscript) { Write-Ui "Run log    : $RunLog" -Level Ok }

    if ($Warnings.Count -gt 0) {
        Write-Ui "Warnings: $($Warnings.Count)" -Level Warn
        $Warnings | ForEach-Object { Write-Ui $_ -Level Warn -Indent 1 }
    }

    if ($OpenFolder -and -not $WhatIfPreference) {
        if ($PSCmdlet.ShouldProcess($SuiteRoot, 'Open suite root folder')) {
            explorer $SuiteRoot
        }
    }
}
catch {
    $Failures.Add($_.Exception.Message)
    Write-Ui "Fatal error: $($_.Exception.Message)" -Level Error
    throw
}
finally {
    if (-not $SkipTranscript) {
        Stop-Transcript | Out-Null
    }
}
