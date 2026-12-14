#Requires -Version 5.1
<#
.SYNOPSIS
  Install DevCentr Pathman, register `pathman` + `path` via FreeCLI CLI Shims,
  patch PowerShell's broken `where` alias, and launch a fresh terminal showing the welcome guide.

.DESCRIPTION
  - Copies pathman.exe, path.exe, osh-shim.exe, pathman-where.exe, profiles.sdl, LICENSE,
    and register-osh-shim.ps1 into the private install prefix
    (default: %LOCALAPPDATA%\Programs\DevCentr\Pathman).
  - Detects and removes any legacy per-app Pathman PATH entry from Registry PATH.
  - Registers `pathman` and `path` in the canonical shim directory (%USERPROFILE%\.local\bin
    for User scope, %ProgramData%\osh\bin for Machine scope).
  - Detects and corrects unprioritized base and `auto` shim directories in Registry PATH
    so they sit at positions 0 and 1 (highest priority) and never get truncated.
  - Runs `pathman extend sync` (unless -SkipExtend) to auto-shim overflowed PATH binaries.
  - Patches Windows PowerShell 5.1 and PowerShell 7 (`pwsh`) profiles so `where <cmd>`
    resolves executables natively while preserving `<items> | where { ... }` pipelines
    (unless -SkipWherePatch). Pass -MachineWhereHook (or elevated -Scope Machine) to also
    install the cross-shell `%ProgramData%\osh\bin\where.exe` wrapper.
  - Opens a new interactive terminal window running `pathman` so you immediately see the
    colorized welcome screen, core features, and `path` shortcut guidance in a refreshed shell
    (unless -NoLaunch or CI=true).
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
    $candidates = @(
        (Join-Path $here $Name),
        (Join-Path $repoRoot $Name),
        (Join-Path (Get-Location) $Name)
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return (Resolve-Path $c).Path }
    }
    return $null
}

function Remove-LegacyPathEntry([string]$Dir, [string]$TargetScope) {
    $isMachine = ($TargetScope -eq "Machine")
    $hive = if ($isMachine) { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
    $subKey = if ($isMachine) { "SYSTEM\CurrentControlSet\Control\Session Manager\Environment" } else { "Environment" }
    try {
        $key = $hive.OpenSubKey($subKey, $true)
        if (-not $key) { return }
        try {
            $kind = $key.GetValueKind("Path")
            $cur = [string]$key.GetValue("Path", "", [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $want = [Environment]::ExpandEnvironmentVariables($Dir.Trim()).TrimEnd('\').ToLowerInvariant()
            $parts = @($cur -split ";" | Where-Object { $_.Trim() -ne "" })
            $kept = @($parts | Where-Object {
                [Environment]::ExpandEnvironmentVariables($_.Trim()).TrimEnd('\').ToLowerInvariant() -ne $want
            })
            if ($kept.Count -ne $parts.Count) {
                $key.SetValue("Path", ($kept -join ";"), $kind)
                Write-Host "Removed legacy per-app $TargetScope PATH entry: $Dir"
            }
        } finally { $key.Close() }
    } catch { }
}

function Copy-IfDifferent([string]$Src, [string]$Dst) {
    if (-not $Src) { return }
    if ($Src.ToLowerInvariant() -ne [IO.Path]::GetFullPath($Dst).ToLowerInvariant()) {
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
    }
}

$pathmanSrc = Find-File "pathman.exe"
if (-not $pathmanSrc) { throw "pathman.exe not found next to install.ps1, repo root, or cwd." }
$pathSrc = Find-File "path.exe"
$whereWrapSrc = Find-File "pathman-where.exe"
$stubSrc = if ($StubExe -and (Test-Path -LiteralPath $StubExe)) { (Resolve-Path $StubExe).Path } else { Find-File "osh-shim.exe" }
if (-not $stubSrc) { throw "osh-shim.exe dispatcher stub not found (SH-3)." }
$regSrc = Find-File "register-osh-shim.ps1"
if (-not $regSrc) { throw "register-osh-shim.ps1 not found next to install.ps1." }

New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
$installedPathman = Join-Path $Prefix "pathman.exe"
$installedPath = Join-Path $Prefix "path.exe"
$installedStub = Join-Path $Prefix "osh-shim.exe"
$installedReg = Join-Path $Prefix "register-osh-shim.ps1"
$installedWhereWrap = Join-Path $Prefix "pathman-where.exe"

Copy-IfDifferent $pathmanSrc $installedPathman
Copy-IfDifferent $pathSrc $installedPath
Copy-IfDifferent $stubSrc $installedStub
Copy-IfDifferent $regSrc $installedReg
Copy-IfDifferent $whereWrapSrc $installedWhereWrap

foreach ($extra in @("profiles.sdl", "LICENSE")) {
    Copy-IfDifferent (Find-File $extra) (Join-Path $Prefix $extra)
}

$uninstall = Join-Path $Prefix "uninstall.ps1"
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
    '    & $reg -Action Unregister -Command "pathman" -Owner "pathman" -Scope $shimScope',
    '    & $reg -Action Unregister -Command "path" -Owner "pathman" -Scope $shimScope',
    '}',
    'Remove-Item -LiteralPath $Prefix -Recurse -Force',
    'Write-Host "Removed $Prefix, unregistered pathman/path CLI shims, and cleaned where-patch."'
) -join "`n"
[IO.File]::WriteAllText($uninstall, $uninstallBody + "`n", [Text.UTF8Encoding]::new($false))

Remove-LegacyPathEntry -Dir $Prefix -TargetScope $shimScope

# Product version comes from the shipped binary (built from the VERSION file), never a literal here.
$productVersion = ((& $installedPathman --version) -split '\s+')[-1]
if ($productVersion -notmatch '^\d+\.\d+\.\d+') { throw "Could not read the version from $installedPathman --version" }

# Register pathman + path shims AND detect/correct any unprioritized base/auto shim PATH entries
$commonReg = @{
    Action         = "Register"
    StubExe        = $installedStub
    Owner          = "pathman"
    Package        = "DevCentr.Pathman"
    PackageVersion = $productVersion
    Scope          = $shimScope
}
if ($SkipPath) { $commonReg["SkipPath"] = $true }

& $installedReg @commonReg -Command "pathman" -TargetExe $installedPathman
if (Test-Path -LiteralPath $installedPath) {
    & $installedReg @commonReg -Command "path" -TargetExe $installedPath
}

if (-not $SkipPath) {
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" +
        [Environment]::GetEnvironmentVariable("Path", "User")
}

if (-not $SkipExtend) {
    $syncArgs = @("extend", "sync", "--scope=$($shimScope.ToLowerInvariant())", "--stub=$installedStub")
    if ($SkipPath) { $syncArgs += "--no-path" }
    & $installedPathman @syncArgs
}

if (-not $SkipWherePatch) {
    $wpArgs = @("where-patch", "install")
    if ($MachineWhereHook -or ($shimScope -eq "Machine")) {
        $wpArgs += "--machine"
    }
    & $installedPathman @wpArgs
}

Write-Host "Installed Pathman to $Prefix"

# Open a fresh interactive terminal running `pathman` (welcome + core features + `path` guidance)
$isInteractive = [Environment]::UserInteractive -and ($env:CI -ne "true") -and (-not $NoLaunch)
if ($isInteractive) {
    $shellExe = (Get-Command pwsh.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -First 1)
    if (-not $shellExe) {
        $shellExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    }
    $wt = (Get-Command wt.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -First 1)
    try {
        if ($wt) {
            Start-Process -FilePath $wt -ArgumentList @("--title", "Pathman Welcome", $shellExe, "-NoExit", "-Command", "pathman")
        } else {
            Start-Process -FilePath $shellExe -ArgumentList @("-NoExit", "-Command", "pathman")
        }
    } catch {
        Write-Warning "Could not launch welcome terminal automatically: $_"
        & $installedPathman
    }
}
