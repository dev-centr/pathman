#Requires -Version 5.1
<#
.SYNOPSIS
  Install DevCentr Pathman GUI + bundled CLI (`pathman-gui`, `pathman`, `path`) via FreeCLI CLI Shims.

.DESCRIPTION
  Complete desktop edition packaging the D + dui + dew GUI (`pathman-gui.exe`) together with the
  full Pathman CLI (`pathman.exe`, `path.exe`, `pathman-where.exe`, `osh-shim.exe`).
  - Installs to %LOCALAPPDATA%\Programs\DevCentr\Pathman (or %ProgramFiles%\DevCentr\Pathman for Machine scope).
  - Registers `pathman-gui`, `pathman`, and `path` in the canonical shim directory at top of PATH.
  - Detects and repairs unprioritized base and `auto` shim PATH entries.
  - Runs `pathman extend sync` (unless -SkipExtend) and installs the PowerShell `where` patch (unless -SkipWherePatch).
  - Creates a Start Menu shortcut for Pathman GUI and launches it unless -NoLaunch or CI=true.
#>
[CmdletBinding()]
param(
    [string] $Prefix = "",
    [ValidateSet("User", "Local", "System", "Machine")]
    [string] $Scope = "User",
    [switch] $SkipPath,
    [switch] $SkipExtend,
    [switch] $SkipWherePatch,
    [switch] $MachineWhereHook,
    [switch] $NoLaunch,
    [string] $StubExe = ""
)

$ErrorActionPreference = "Stop"
$shimScope = if ($Scope -in @("System", "Machine")) { "Machine" } else { "User" }
if ([string]::IsNullOrWhiteSpace($Prefix)) {
    $Prefix = if ($shimScope -eq "Machine") {
        Join-Path $env:ProgramFiles "DevCentr\Pathman"
    } else {
        Join-Path $env:LOCALAPPDATA "Programs\DevCentr\Pathman"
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
$pathmanSrc = Find-File "pathman.exe"
$pathSrc = Find-File "path.exe"
$whereWrapSrc = Find-File "pathman-where.exe"
$stubSrc = if ($StubExe -and (Test-Path -LiteralPath $StubExe)) { (Resolve-Path $StubExe).Path } else { Find-File "osh-shim.exe" }
if (-not $stubSrc) { throw "osh-shim.exe dispatcher stub not found (SH-3)." }
$regSrc = Find-File "register-osh-shim.ps1"
if (-not $regSrc) { throw "register-osh-shim.ps1 not found next to install-gui.ps1." }

New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
$installedGui = Join-Path $Prefix "pathman-gui.exe"
$installedPathman = Join-Path $Prefix "pathman.exe"
$installedPath = Join-Path $Prefix "path.exe"
$installedWhereWrap = Join-Path $Prefix "pathman-where.exe"
$installedStub = Join-Path $Prefix "osh-shim.exe"
$installedReg = Join-Path $Prefix "register-osh-shim.ps1"

Copy-IfDifferent $guiSrc $installedGui
Copy-IfDifferent $pathmanSrc $installedPathman
Copy-IfDifferent $pathSrc $installedPath
Copy-IfDifferent $whereWrapSrc $installedWhereWrap
Copy-IfDifferent $stubSrc $installedStub
Copy-IfDifferent $regSrc $installedReg
foreach ($extra in @("profiles.sdl", "LICENSE")) {
    Copy-IfDifferent (Find-File $extra) (Join-Path $Prefix $extra)
}

# Product version comes from the bundled binary (built from the VERSION file), never a literal here.
$productVersion = ((& $installedPathman --version) -split '\s+')[-1]
if ($productVersion -notmatch '^\d+\.\d+\.\d+') { throw "Could not read the version from $installedPathman --version" }

# Register `pathman-gui`, plus bundled `pathman` and `path` CLI shims at top of PATH
$guiReg = @{
    Action         = "Register"
    Command        = "pathman-gui"
    TargetExe      = $installedGui
    StubExe        = $installedStub
    Owner          = "pathman-gui"
    Package        = "DevCentr.PathmanGui"
    PackageVersion = $productVersion
    Scope          = $shimScope
}
if ($SkipPath) { $guiReg["SkipPath"] = $true }
& $installedReg @guiReg

$cliReg = @{
    Action         = "Register"
    StubExe        = $installedStub
    Owner          = "pathman"
    Package        = "DevCentr.Pathman"
    PackageVersion = $productVersion
    Scope          = $shimScope
}
if ($SkipPath) { $cliReg["SkipPath"] = $true }
if (Test-Path -LiteralPath $installedPathman) {
    & $installedReg @cliReg -Command "pathman" -TargetExe $installedPathman
}
if (Test-Path -LiteralPath $installedPath) {
    & $installedReg @cliReg -Command "path" -TargetExe $installedPath
}

if (-not $SkipPath) {
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
        [Environment]::GetEnvironmentVariable("Path", "User")
}

if ((Test-Path -LiteralPath $installedPathman) -and (-not $SkipExtend)) {
    $syncArgs = @("extend", "sync", "--scope=$($shimScope.ToLowerInvariant())", "--stub=$installedStub")
    if ($SkipPath) { $syncArgs += "--no-path" }
    & $installedPathman @syncArgs
}

if ((Test-Path -LiteralPath $installedPathman) -and (-not $SkipWherePatch)) {
    $wpArgs = @("where-patch", "install")
    if ($MachineWhereHook -or ($shimScope -eq "Machine")) { $wpArgs += "--machine" }
    & $installedPathman @wpArgs
}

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
    $sc.Description = "Pathman - Windows PATH & FreeCLI CLI Shim Manager"
    $sc.Save()
} catch { }

$uninstall = Join-Path $Prefix "uninstall-gui.ps1"
$uninstallBody = @(
    "#Requires -Version 5.1",
    '$ErrorActionPreference = "Stop"',
    '$Prefix = Split-Path -Parent $MyInvocation.MyCommand.Path',
    "`$shimScope = '$shimScope'",
    '$pm = Join-Path $Prefix "pathman.exe"',
    'if (Test-Path -LiteralPath $pm) {',
    '    $wpArgs = @("where-patch", "uninstall")',
    '    if ($shimScope -eq "Machine") { $wpArgs += "--machine" }',
    '    try { & $pm @wpArgs } catch { }',
    '}',
    '$reg = Join-Path $Prefix "register-osh-shim.ps1"',
    'if (Test-Path -LiteralPath $reg) {',
    '    & $reg -Action Unregister -Command "pathman-gui" -Owner "pathman-gui" -Scope $shimScope',
    '    & $reg -Action Unregister -Command "pathman" -Owner "pathman" -Scope $shimScope',
    '    & $reg -Action Unregister -Command "path" -Owner "pathman" -Scope $shimScope',
    '}',
    'Remove-Item -LiteralPath $Prefix -Recurse -Force',
    'Write-Host "Removed $Prefix and unregistered pathman-gui/pathman/path shims."'
) -join "`n"
[IO.File]::WriteAllText($uninstall, $uninstallBody + "`n", [Text.UTF8Encoding]::new($false))

Write-Host "Installed Pathman GUI + CLI to $Prefix"

if ([Environment]::UserInteractive -and ($env:CI -ne "true") -and (-not $NoLaunch)) {
    Start-Process -FilePath $installedGui
}
