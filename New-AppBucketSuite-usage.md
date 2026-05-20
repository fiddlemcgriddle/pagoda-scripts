# # New-AppBucketSuite.ps1 usage

## Syntax

```powershell
.\New-AppBucketSuite.ps1 -SuiteName <name> [options]
```

## Parameters

- `-SuiteName` (required): App suite bucket name.
- `-ToolsRoot` default `C:\Tools`
- `-LogRoot` default `C:\Library\Logs\SOPAdmin\AppBucket`
	<!--Add correct path vars for SOPAdmin logs-->
- `-WingetLinkRoot` default `%LOCALAPPDATA%\Microsoft\WinGet\Links`
- `-WingetPackageId` package identifier for manifests.
- `-OutputStyle` `Minimal|Normal|Detailed|Diagnostic`
- `-LaunchMode` `UseLinksOnly|ResolveTargetAndLaunch`
- `-SelectedTools` list of tool aliases.
- `-ToolLinkFileNameMap` hashtable for alias -> exact link filename.
- `-CreateGlobalBinShims`
- `-GlobalBinRoot`
- `-CreateStartMenuShortcuts`
- `-StartMenuRoot`
- `-CreateDesktopShortcuts`
- `-DesktopRoot`
- `-ForceRewrite`
- `-SkipReadme`
- `-SkipManifests`
- `-SkipInventory`
- `-SkipTranscript`
- `-EnablePathAllowListValidation`
- `-AllowedWingetLinkRootPrefixes`
- `-IncludeFileIntegrityInManifests`
- `-IncludeAuthenticodeInManifests`
- `-DryRunReportPath` write intended operations report.
- `-MaxTraversalDepth` reserved safety knob for future traversal operations.
- `-MaxDiscoveredItems` guard rail to stop runaway discovery.
- `-OpenFolder`
- Common PowerShell safety flags: `-WhatIf`, `-Confirm`, `-Verbose`

## Examples

### 1) Safe preview first (recommended)
```powershell
pwsh -File .\scripts\New-AppBucketSuite.ps1 \
  -SuiteName sysinternals \
  -SelectedTools procexp,procmon,autoruns,tcpview,rammap \
  -WhatIf \
  -DryRunReportPath C:\Temp\sysinternals-dryrun.json
```

### 2) Real run with logs + all convenience artifacts
```powershell
pwsh -File .\scripts\New-AppBucketSuite.ps1 \
  -SuiteName sysinternals \
  -CreateGlobalBinShims \
  -CreateStartMenuShortcuts \
  -CreateDesktopShortcuts \
  -IncludeFileIntegrityInManifests \
  -IncludeAuthenticodeInManifests \
  -OutputStyle Diagnostic
```

### 3) LibreOffice with alias overrides
```powershell
$map = @{ libreoffice = 'soffice.exe'; writer = 'swriter.exe'; calc = 'scalc.exe' }
pwsh -File .\scripts\New-AppBucketSuite.ps1 \
  -SuiteName libreoffice \
  -SelectedTools libreoffice,writer,calc \
  -ToolLinkFileNameMap $map
```

### 4) Hardened path validation
```powershell
pwsh -File .\scripts\New-AppBucketSuite.ps1 \
  -SuiteName nir \
  -EnablePathAllowListValidation \
  -AllowedWingetLinkRootPrefixes @($env:LOCALAPPDATA, 'D:\Portable\WinGetLinks')
```

## Testing checklist in PowerShell

1. **Parse check**
   ```powershell
   [void][System.Management.Automation.Language.Parser]::ParseFile('.\scripts\New-AppBucketSuite.ps1',[ref]$null,[ref]$null)
   ```
2. **WhatIf smoke test**
   ```powershell
   pwsh -File .\scripts\New-AppBucketSuite.ps1 -SuiteName test-suite -SelectedTools procexp -WhatIf
   ```
3. **Real run in temp root**
   ```powershell
   pwsh -File .\scripts\New-AppBucketSuite.ps1 -SuiteName test-suite -ToolsRoot C:\Temp\Tools
   ```
4. **Idempotency run** (run same command twice; second run should mostly report unchanged/skips).
