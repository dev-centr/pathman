#Requires -Version 5.1
<#
.SYNOPSIS
  Install DevCentr Pathman GUI (D + dui + dew) and register `pathman-gui` via OpenShellOrg CLI Shims.

.DESCRIPTION
  Separate release artifact from the CLI (`DevCentr.Pathman`) and Explorer hook (`DevCentr.ExplorerPathFix`).
  Copies pathman-gui.exe, osh-shim.exe, register-osh-shim.ps1, and LICENSE to
  %LOCALAPPDATA%\Programs\DevCentr\PathmanGui (or %ProgramFiles%\DevCentr\PathmanGui for Machine scope),
  registers `pathman-gui` in the canonical shim directory (at top of PATH), creates a Start Menu
  shortcut, and launches Pathman GUI unless -NoLaunch or CI=true.
#>
[CmdletBinding()]
param(
    [string] $Prefix = "",
    [ValidateSet("User", "Local", "System", "Machine")]
    [string] $Scope = "User",
    [switch] $SkipPath,
    [switch] $NoLaunch,
    [string] $StubExe = ""
)

$ErrorActionPreference = "Stop"
$shimScope = if ($Scope -in @("System", "Machine")) { "Machine" } else { "User" }
if ([string]::IsNullOrWhiteSpace($Prefix)) {
    $Prefix = if ($shimScope -eq "Machine") {
        Join-Path $env:ProgramFiles "DevCentr\PathmanGui"
    } else {
        Join-Path $env:LOCALAPPDATA "Programs\DevCentr\PathmanGui"
    }
}

function Find-File([string]$Name) {
    $here = $PSScriptRoot
    $repoRoot = Split-Path $here -Parent
    foreach ($c in @((Join-Path $here $Name), (Join-Path $repoRoot $Name), (Join-Path (Get-Location) $Name))) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return (Resolve-Path $c).Path }
    }
    return $null
}

function Copy-IfDifferent([string]$Src, [string]$Dst) {
    if (-not $Src) { return }
    if ($Src.ToLowerInvariant() -ne [IO.Path]::GetFullPath($Dst).ToLowerInvariant()) {
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
    }
}

$guiSrc = Find-File "pathman-gui.exe"
if (-not $guiSrc) { throw "pathman-gui.exe not found next to install-gui.ps1, repo root, or cwd." }
$stubSrc = if ($StubExe -and (Test-Path -LiteralPath $StubExe)) { (Resolve-Path $StubExe).Path } else { Find-File "osh-shim.exe" }
if (-not $stubSrc) { throw "osh-shim.exe dispatcher stub not found (SH-3)." }
$regSrc = Find-File "register-osh-shim.ps1"
if (-not $regSrc) { throw "register-osh-shim.ps1 not found next to install-gui.ps1." }

New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
$installedGui = Join-Path $Prefix "pathman-gui.exe"
$installedStub = Join-Path $Prefix "osh-shim.exe"
$installedReg = Join-Path $Prefix "register-osh-shim.ps1"

Copy-IfDifferent $guiSrc $installedGui
Copy-IfDifferent $stubSrc $installedStub
Copy-IfDifferent $regSrc $installedReg
Copy-IfDifferent (Find-File "LICENSE") (Join-Path $Prefix "LICENSE")

$regArgs = @{
    Action         = "Register"
    Command        = "pathman-gui"
    TargetExe      = $installedGui
    StubExe        = $installedStub
    Owner          = "pathman-gui"
    Package        = "DevCentr.PathmanGui"
    PackageVersion = "0.3.0"
    Scope          = $shimScope
}
if ($SkipPath) { $regArgs["SkipPath"] = $true }
& $installedReg @regArgs

# Create Start Menu shortcut (best-effort)
try {
    $startMenu = if ($shimScope -eq "Machine") {
        Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs"
    } else {
        Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
    }
    $lnkPath = Join-Path $startMenu "Pathman GUI.lnk"
    $wsh = New-Object -ComObject WScript.Shell
    $sc = $wsh.CreateShortcut($lnkPath)
    $sc.TargetPath = $installedGui
    $sc.WorkingDirectory = $Prefix
    $sc.Description = "Pathman — Windows PATH & OpenShellOrg CLI Shim Manager"
    $sc.Save()
} catch { }

$uninstall = Join-Path $Prefix "uninstall-gui.ps1"
$uninstallBody = @(
    "#Requires -Version 5.1",
    '$ErrorActionPreference = "Stop"',
    '$Prefix = Split-Path -Parent $MyInvocation.MyCommand.Path',
    "`$shimScope = '$shimScope'",
    '$reg = Join-Path $Prefix "register-osh-shim.ps1"',
    'if (Test-Path -LiteralPath $reg) {',
    '    & $reg -Action Unregister -Command "pathman-gui" -Owner "pathman-gui" -Scope $shimScope',
    '}',
    'Remove-Item -LiteralPath $Prefix -Recurse -Force',
    'Write-Host "Removed $Prefix and unregistered pathman-gui shim."'
) -join "`n"
[IO.File]::WriteAllText($uninstall, $uninstallBody + "`n", [Text.UTF8Encoding]::new($false))

Write-Host "Installed Pathman GUI to $Prefix"

if ([Environment]::UserInteractive -and ($env:CI -ne "true") -and (-not $NoLaunch)) {
    Start-Process -FilePath $installedGui
}
