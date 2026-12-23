#Requires -Version 5.1
<#
.SYNOPSIS
    Installs Pester 5.7.1 for the current user from the PowerShell Gallery package, after a SHA-512 check of the package.

.DESCRIPTION
    Install-Module trusts the repository for every download. This script downloads the one package that the workflows use,
    compares its SHA-512 with the value that is pinned here (the PackageHash of the Gallery metadata for Pester 5.7.1), and
    only then unpacks it into the module folder of the user. A package with another hash is deleted and nothing is
    installed. A change of the pinned version needs a new hash and a new size from the Gallery metadata.

.PARAMETER PackagePath
    A package file that is already on the disk. The download is skipped; the hash check is not.

.PARAMETER ModuleRoot
    The module folder that receives Pester\<Version>. The default is the module folder of the current user for this host.

.PARAMETER Sha512
    The expected SHA-512 of the package as base64 text. The default is the pin for Pester 5.7.1.
#>
[CmdletBinding()]
param(
    [string]$Version = '5.7.1',
    [string]$Sha512 = 'TZlqSN2UgW0mtOnmk1ro5sy8Gfg5DqOCY0XxIeHOKufM4WNptRfBkM6tBev/AxI/gmarvTVWBK3V8SnCTc8oAg==',
    [long]$MaxBytes = 5242880,
    [string]$PackagePath = '',
    [string]$ModuleRoot = ''
)

$ErrorActionPreference = 'Stop'

if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw ('"{0}" is not a version.' -f $Version) }
if (-not $ModuleRoot) {
    $documents = [Environment]::GetFolderPath('MyDocuments')
    if ($PSVersionTable.PSVersion.Major -ge 6) { $ModuleRoot = Join-Path $documents 'PowerShell\Modules' }
    else { $ModuleRoot = Join-Path $documents 'WindowsPowerShell\Modules' }
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('pester-package-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $work -Force)
try {
    $zip = Join-Path $work ('Pester.{0}.zip' -f $Version)
    if ($PackagePath) {
        Copy-Item -LiteralPath $PackagePath -Destination $zip -Force
    }
    else {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing -Uri ('https://www.powershellgallery.com/api/v2/package/Pester/{0}' -f $Version) -OutFile $zip -TimeoutSec 120
    }
    if ((Get-Item -LiteralPath $zip).Length -gt $MaxBytes) { throw 'The Pester package is over the size limit.' }

    $sha = [System.Security.Cryptography.SHA512]::Create()
    $stream = [System.IO.File]::OpenRead($zip)
    try { $actual = [Convert]::ToBase64String($sha.ComputeHash($stream)) }
    finally { $stream.Dispose(); $sha.Dispose() }
    if ($actual -cne $Sha512) { throw ('The SHA-512 of the Pester package is {0}, not the pinned value. Nothing was installed.' -f $actual) }

    $target = Join-Path (Join-Path $ModuleRoot 'Pester') $Version
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
    [void](New-Item -ItemType Directory -Path $target -Force)
    Expand-Archive -LiteralPath $zip -DestinationPath $target -Force
    foreach ($leftover in '_rels', 'package', '[Content_Types].xml') {
        $item = Join-Path $target $leftover
        if (Test-Path -LiteralPath $item) { Remove-Item -LiteralPath $item -Recurse -Force }
    }
    $manifest = Join-Path $target 'Pester.psd1'
    if (-not (Test-Path -LiteralPath $manifest)) { throw 'The Pester package has no Pester.psd1.' }
    Write-Host ('Pester {0} installed to {1} (package SHA-512 checked).' -f $Version, $target)
}
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
