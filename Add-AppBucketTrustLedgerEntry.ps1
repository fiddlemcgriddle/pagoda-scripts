[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [Parameter(Mandatory)]
    [string]$AppName,

    [Parameter(Mandatory)]
    [string]$VersionLabel,

    [string]$Role = 'unknown',

    [string]$SourcePath,

    [string]$DestinationPath,

    [string]$Workflow = 'AppBucket',

    [string]$LedgerPath = 'C:\Library\Packages\manifests\trust\appbucket-trust-ledger.jsonl'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-ZoneIdentifier {
    param([Parameter(Mandatory)][string]$LiteralPath)

    $ZonePath = "$LiteralPath`:Zone.Identifier"

    try {
        if (Test-Path -LiteralPath $ZonePath) {
            return (Get-Content -LiteralPath $ZonePath -Raw -ErrorAction Stop)
        }
    }
    catch {
        return "Zone.Identifier read failed: $($_.Exception.Message)"
    }

    return $null
}

function Get-SafeAuthenticode {
    param([Parameter(Mandatory)][string]$LiteralPath)

    try {
        $Sig = Get-AuthenticodeSignature -LiteralPath $LiteralPath -ErrorAction Stop

        $Cert = $Sig.SignerCertificate

        return [ordered]@{
            status                = $Sig.Status.ToString()
            status_message        = $Sig.StatusMessage
            path                  = $Sig.Path
            signer_subject        = if ($Cert) { $Cert.Subject } else { $null }
            signer_issuer         = if ($Cert) { $Cert.Issuer } else { $null }
            signer_thumbprint     = if ($Cert) { $Cert.Thumbprint } else { $null }
            signer_serial_number  = if ($Cert) { $Cert.SerialNumber } else { $null }
            signer_not_before     = if ($Cert) { $Cert.NotBefore.ToString('o') } else { $null }
            signer_not_after      = if ($Cert) { $Cert.NotAfter.ToString('o') } else { $null }
            signature_type        = $Sig.SignatureType.ToString()
            is_os_binary          = $Sig.IsOSBinary
        }
    }
    catch {
        return [ordered]@{
            status = 'SignatureReadFailed'
            error  = $_.Exception.Message
        }
    }
}

function Get-SafeFileVersionInfo {
    param([Parameter(Mandatory)][string]$LiteralPath)

    try {
        $Item = Get-Item -LiteralPath $LiteralPath -ErrorAction Stop
        $V = $Item.VersionInfo

        return [ordered]@{
            company_name      = $V.CompanyName
            file_description  = $V.FileDescription
            file_version      = $V.FileVersion
            product_name      = $V.ProductName
            product_version   = $V.ProductVersion
            original_filename = $V.OriginalFilename
            internal_name     = $V.InternalName
            legal_copyright   = $V.LegalCopyright
            language          = $V.Language
        }
    }
    catch {
        return [ordered]@{
            error = $_.Exception.Message
        }
    }
}

if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw "Trust ledger target is not a file: $Path"
}

$LedgerDir = Split-Path -Path $LedgerPath -Parent
New-Item -ItemType Directory -Force -Path $LedgerDir | Out-Null

$Item = Get-Item -LiteralPath $Path -Force

$Sha256 = Get-FileHash -LiteralPath $Path -Algorithm SHA256
$Sha1   = Get-FileHash -LiteralPath $Path -Algorithm SHA1

# MD5 is not security-trustworthy, but it can still help compare legacy vendor manifests.
$Md5 = Get-FileHash -LiteralPath $Path -Algorithm MD5

$Record = [ordered]@{
    schema              = 'appbucket.trustledger.v1'
    recorded_local      = (Get-Date).ToString('s')
    recorded_utc        = (Get-Date).ToUniversalTime().ToString('o')
    workflow            = $Workflow

    app_name            = $AppName
    version_label       = $VersionLabel
    role                = $Role

    path                = $Item.FullName
    source_path         = $SourcePath
    destination_path    = $DestinationPath

    file = [ordered]@{
        name            = $Item.Name
        extension       = $Item.Extension
        directory       = $Item.DirectoryName
        length          = $Item.Length
        creation_time   = $Item.CreationTime.ToString('o')
        last_write_time = $Item.LastWriteTime.ToString('o')
        last_access_time = $Item.LastAccessTime.ToString('o')
        attributes      = $Item.Attributes.ToString()
    }

    hashes = [ordered]@{
        sha256          = $Sha256.Hash
        sha1            = $Sha1.Hash
        md5             = $Md5.Hash
    }

    authenticode        = Get-SafeAuthenticode -LiteralPath $Path
    version_info        = Get-SafeFileVersionInfo -LiteralPath $Path
    zone_identifier     = Get-ZoneIdentifier -LiteralPath $Path
}

$Json = $Record | ConvertTo-Json -Depth 12 -Compress

# Append-only write.
Add-Content -LiteralPath $LedgerPath -Value $Json -Encoding UTF8

Write-Host "Appended trust ledger entry:" -ForegroundColor Green
Write-Host "  $LedgerPath" -ForegroundColor Gray
Write-Host "  $Path" -ForegroundColor Gray
Write-Host "  SHA256: $($Sha256.Hash)" -ForegroundColor Cyan

# Also return the object to pipeline for inspection if called directly.
[pscustomobject]$Record
