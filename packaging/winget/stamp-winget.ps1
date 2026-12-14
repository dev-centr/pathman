#Requires -Version 5.1
<#
.SYNOPSIS
  Generate the DevCentr.Pathman winget manifests for a published GitHub Release.

.DESCRIPTION
  The version comes from the root VERSION file (skill version-source) unless -Version is given.
  The installer hash is computed from the real release asset, never hand-edited.
  Writing the manifests is NOT a submission to microsoft/winget-pkgs.

.EXAMPLE
  pwsh -File packaging/winget/stamp-winget.ps1
  winget validate --manifest packaging/winget/pathman
#>
[CmdletBinding()]
param(
    [string] $Version = "",
    [string] $Repo = "dev-centr/pathman",
    [string] $OutDir = ""
)
$ErrorActionPreference = "Stop"
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not $Version) { $Version = ([IO.File]::ReadAllText((Join-Path $root "VERSION"))).Trim() }
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot "pathman" }
$schema = "1.28.0"
$tag = "v$Version"
$asset = "pathman-$Version-windows-x64.zip"
$url = "https://github.com/$Repo/releases/download/$tag/$asset"

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("pathman-winget-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    $zip = Join-Path $tmp $asset
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip
    $sha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToUpperInvariant()
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

$releaseDateLine = ""
try {
    $rel = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$Repo/releases/tags/$tag"
    $releaseDateLine = "ReleaseDate: " + ([datetime]$rel.published_at).ToUniversalTime().ToString("yyyy-MM-dd") + [char]10
} catch { }

$installer = @'
# yaml-language-server: $schema=https://aka.ms/winget-manifest.installer.@@SCHEMA@@.schema.json
PackageIdentifier: DevCentr.Pathman
PackageVersion: @@VERSION@@
InstallerLocale: en-US
Platform:
  - Windows.Desktop
MinimumOSVersion: 10.0.17763.0
InstallerType: zip
NestedInstallerType: portable
NestedInstallerFiles:
  - RelativeFilePath: pathman.exe
    PortableCommandAlias: pathman
  - RelativeFilePath: path.exe
    PortableCommandAlias: path
UpgradeBehavior: install
@@RELEASEDATE@@Installers:
  - Architecture: x64
    InstallerUrl: @@URL@@
    InstallerSha256: @@SHA@@
ManifestType: installer
ManifestVersion: @@SCHEMA@@
'@
$locale = @'
# yaml-language-server: $schema=https://aka.ms/winget-manifest.defaultLocale.@@SCHEMA@@.schema.json
PackageIdentifier: DevCentr.Pathman
PackageVersion: @@VERSION@@
PackageLocale: en-US
Publisher: DevCentr
PublisherUrl: https://devcentr.org/
PublisherSupportUrl: https://github.com/@@REPO@@/issues
Author: DevCentr
PackageName: Pathman
PackageUrl: https://github.com/@@REPO@@
License: MIT
LicenseUrl: https://github.com/@@REPO@@/blob/main/LICENSE
Copyright: Copyright (c) DevCentr
ShortDescription: Windows PATH manager with overflow CLI shim extender and live truncation diagnostics.
Description: Pathman is a Windows PATH management CLI. It lists and edits the Registry PATH, reports truncation and shim-priority health, extends PATH through FreeCLI CLI shims, and fixes the PowerShell where alias. It installs the pathman and path commands.
Moniker: pathman
Tags:
  - cli
  - environment
  - path
  - shim
  - windows
ReleaseNotesUrl: https://github.com/@@REPO@@/releases/tag/@@TAG@@
ManifestType: defaultLocale
ManifestVersion: @@SCHEMA@@
'@
$versionManifest = @'
# yaml-language-server: $schema=https://aka.ms/winget-manifest.version.@@SCHEMA@@.schema.json
PackageIdentifier: DevCentr.Pathman
PackageVersion: @@VERSION@@
DefaultLocale: en-US
ManifestType: version
ManifestVersion: @@SCHEMA@@
'@

function Expand-Template([string]$Body) {
    $Body.Replace('@@SCHEMA@@', $schema).Replace('@@VERSION@@', $Version).Replace('@@URL@@', $url).Replace('@@SHA@@', $sha).Replace('@@REPO@@', $Repo).Replace('@@TAG@@', $tag).Replace('@@RELEASEDATE@@', $releaseDateLine)
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$enc = New-Object Text.UTF8Encoding($false)
function Write-Manifest([string]$Name, [string]$Body) {
    $text = (Expand-Template $Body) -replace "\r\n", [string][char]10
    [IO.File]::WriteAllText((Join-Path $OutDir $Name), $text.TrimEnd() + [char]10, $enc)
}
Write-Manifest "DevCentr.Pathman.installer.yaml" $installer
Write-Manifest "DevCentr.Pathman.locale.en-US.yaml" $locale
Write-Manifest "DevCentr.Pathman.yaml" $versionManifest
Write-Host "Wrote DevCentr.Pathman $Version manifests to $OutDir (schema $schema, sha256 $sha)"
Write-Host "Next: winget validate --manifest $OutDir"
