#Requires -Version 5.1
<#
.SYNOPSIS
  Generate DevCentr.Pathman and DevCentr.PathmanGui winget manifests (schema 1.28.0)
  for a published GitHub Release with Ibex NSIS setup executables.

.DESCRIPTION
  Version comes from the root VERSION file (skill version-source) unless -Version is given.
  Installer SHA-256 hashes are computed from the real published release assets.
  Writing the manifests is NOT a submission to microsoft/winget-pkgs.

.EXAMPLE
  pwsh -File packaging/winget/stamp-winget.ps1 -Version 0.4.0
  winget validate --manifest packaging/winget/pathman
  winget validate --manifest packaging/winget/pathman-gui
#>
[CmdletBinding()]
param(
    [string] $Version = "",
    [string] $Repo = "dev-centr/pathman"
)
$ErrorActionPreference = "Stop"
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not $Version) { $Version = ([IO.File]::ReadAllText((Join-Path $root "VERSION"))).Trim() }
$Version = $Version.TrimStart("v")
$schema = "1.28.0"
$tag = "v$Version"

$releaseDateLine = ""
try {
    $rel = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$Repo/releases/tags/$tag"
    $releaseDateLine = "ReleaseDate: " + ([datetime]$rel.published_at).ToUniversalTime().ToString("yyyy-MM-dd") + [char]10
} catch { }

function Get-AssetSha256([string]$AssetName) {
    $url = "https://github.com/$Repo/releases/download/$tag/$AssetName"
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("pathman-winget-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        $file = Join-Path $tmp $AssetName
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file
        return (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToUpperInvariant()
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$enc = New-Object Text.UTF8Encoding($false)
function Write-Manifest([string]$Dir, [string]$Name, [string]$Body) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $text = $Body -replace "\r\n", [string][char]10
    [IO.File]::WriteAllText((Join-Path $Dir $Name), $text.TrimEnd() + [char]10, $enc)
}

$specs = @(
    @{
        Id          = "DevCentr.Pathman"
        Dir         = Join-Path $PSScriptRoot "pathman"
        Name        = "Pathman"
        Moniker     = "pathman"
        Asset       = "Pathman-$Version-windows-x64-setup.exe"
        ShortDesc   = "Windows PATH manager with overflow CLI shim extender and live truncation diagnostics."
        Description = "Pathman is a Windows PATH management CLI. It lists and edits the Registry PATH, reports truncation and shim-priority health, extends PATH through FreeCLI CLI shims, and fixes the PowerShell where alias. It installs the pathman and path commands via an Ibex NSIS installer."
        Commands    = @("pathman", "path")
        Tags        = @("cli", "environment", "path", "shim", "windows")
    },
    @{
        Id          = "DevCentr.PathmanGui"
        Dir         = Join-Path $PSScriptRoot "pathman-gui"
        Name        = "Pathman GUI"
        Moniker     = "pathman-gui"
        Asset       = "PathmanGui-$Version-windows-x64-setup.exe"
        ShortDesc   = "Desktop GUI (D + dui + dew) and bundled CLI for Windows PATH management, overflow CLI shims, and truncation diagnostics."
        Description = "Pathman GUI is a native Windows desktop application built with D, dui, and dew using ClearType GDI rendering. It bundles the full Pathman CLI (pathman and path commands), visualizes 4,094-character PATH headroom, manages overflow FreeCLI CLI shims, resolves duplicate conflicts, and patches the PowerShell where alias via an Ibex NSIS installer."
        Commands    = @("pathman-gui", "pathman", "path")
        Tags        = @("cli", "environment", "gui", "path", "shim", "windows")
    }
)

foreach ($spec in $specs) {
    $url = "https://github.com/$Repo/releases/download/$tag/$($spec.Asset)"
    $sha = Get-AssetSha256 $spec.Asset
    $cmdBlock = ($spec.Commands | ForEach-Object { "  - $_" }) -join "`n"
    $tagBlock = ($spec.Tags | ForEach-Object { "  - $_" }) -join "`n"

    $installer = @"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.installer.$schema.schema.json
PackageIdentifier: $($spec.Id)
PackageVersion: $Version
InstallerLocale: en-US
Platform:
  - Windows.Desktop
MinimumOSVersion: 10.0.17763.0
InstallerType: nullsoft
Scope: user
Commands:
$cmdBlock
UpgradeBehavior: install
${releaseDateLine}Installers:
  - Architecture: x64
    InstallerUrl: $url
    InstallerSha256: $sha
ManifestType: installer
ManifestVersion: $schema
"@

    $locale = @"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.defaultLocale.$schema.schema.json
PackageIdentifier: $($spec.Id)
PackageVersion: $Version
PackageLocale: en-US
Publisher: DevCentr
PublisherUrl: https://devcentr.org/
PublisherSupportUrl: https://github.com/$Repo/issues
Author: DevCentr
PackageName: $($spec.Name)
PackageUrl: https://github.com/$Repo
License: MIT
LicenseUrl: https://github.com/$Repo/blob/main/LICENSE
Copyright: Copyright (c) DevCentr
ShortDescription: $($spec.ShortDesc)
Description: $($spec.Description)
Moniker: $($spec.Moniker)
Tags:
$tagBlock
ReleaseNotesUrl: https://github.com/$Repo/releases/tag/$tag
ManifestType: defaultLocale
ManifestVersion: $schema
"@

    $versionManifest = @"
# yaml-language-server: `$schema=https://aka.ms/winget-manifest.version.$schema.schema.json
PackageIdentifier: $($spec.Id)
PackageVersion: $Version
DefaultLocale: en-US
ManifestType: version
ManifestVersion: $schema
"@

    Write-Manifest $spec.Dir "$($spec.Id).installer.yaml" $installer
    Write-Manifest $spec.Dir "$($spec.Id).locale.en-US.yaml" $locale
    Write-Manifest $spec.Dir "$($spec.Id).yaml" $versionManifest
    Write-Host "Wrote $($spec.Id) $Version manifests to $($spec.Dir) (schema $schema, sha256 $sha)"
}
Write-Host "Next: winget validate --manifest packaging/winget/pathman && winget validate --manifest packaging/winget/pathman-gui"
