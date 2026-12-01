#Requires -Version 5.1
<#
.SYNOPSIS
  Install DevCentr Pathman and register `pathman` + `path` via OpenShellOrg CLI Shims (SH-1..SH-17).

.DESCRIPTION
  - Copies pathman.exe, path.exe, osh-shim.exe, profiles.sdl, LICENSE, and register-osh-shim.ps1
    into the private install prefix (default: %LOCALAPPDATA%\Programs\DevCentr\Pathman).
  - Detects and removes any legacy per-app Pathman PATH entry from Registry PATH.
  - Registers `pathman` and `path` in the canonical shim directory (%USERPROFILE%\.local\bin
    for User scope, %ProgramData%\osh\bin for Machine scope).
  - Detects and corrects unprioritized base and `auto` shim directories in Registry PATH
    so they are always placed at positions 0 and 1 (highest priority) and never truncated.
  - Runs `pathman extend sync` (unless -SkipExtend) to auto-shim overflowed PATH binaries.
#>
[CmdletBinding()]
param(
    [string] $Prefix = "",
    [ValidateSet("User", "Local", "System", "Machine")]
    [string] $Scope = "User",
    [switch] $SkipPath,
    [switch] $SkipExtend,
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

$pathmanSrc = Find-File "pathman.exe"
if (-not $pathmanSrc) { throw "pathman.exe not found next to install.ps1, repo root, or cwd." }
$pathSrc = Find-File "path.exe"
$stubSrc = if ($StubExe -and (Test-Path -LiteralPath $StubExe)) { (Resolve-Path $StubExe).Path } else { Find-File "osh-shim.exe" }
if (-not $stubSrc) { throw "osh-shim.exe dispatcher stub not found (SH-3)." }
$regSrc = Find-File "register-osh-shim.ps1"
if (-not $regSrc) { throw "register-osh-shim.ps1 not found next to install.ps1." }

New-Item -ItemType Directory -Force -Path $Prefix | Out-Null
$installedPathman = Join-Path $Prefix "pathman.exe"
if ($pathmanSrc.ToLowerInvariant() -ne [IO.Path]::GetFullPath($installedPathman).ToLowerInvariant()) {
    Copy-Item -LiteralPath $pathmanSrc -Destination $installedPathman -Force
}

$installedPath = Join-Path $Prefix "path.exe"
if ($pathSrc -and ($pathSrc.ToLowerInvariant() -ne [IO.Path]::GetFullPath($installedPath).ToLowerInvariant())) {
    Copy-Item -LiteralPath $pathSrc -Destination $installedPath -Force
}

$installedStub = Join-Path $Prefix "osh-shim.exe"
if ($stubSrc.ToLowerInvariant() -ne [IO.Path]::GetFullPath($installedStub).ToLowerInvariant()) {
    Copy-Item -LiteralPath $stubSrc -Destination $installedStub -Force
}

$installedReg = Join-Path $Prefix "register-osh-shim.ps1"
if ($regSrc.ToLowerInvariant() -ne [IO.Path]::GetFullPath($installedReg).ToLowerInvariant()) {
    Copy-Item -LiteralPath $regSrc -Destination $installedReg -Force
}

foreach ($extra in @("profiles.sdl", "LICENSE")) {
    $src = Find-File $extra
    if ($src) {
        $dst = Join-Path $Prefix $extra
        if ($src.ToLowerInvariant() -ne [IO.Path]::GetFullPath($dst).ToLowerInvariant()) {
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
    }
}

$uninstall = Join-Path $Prefix "uninstall.ps1"
$uninstallBody = @(
    "#Requires -Version 5.1",
    '$ErrorActionPreference = "Stop"',
    '$Prefix = Split-Path -Parent $MyInvocation.MyCommand.Path',
    "`$shimScope = '$shimScope'",
    '$reg = Join-Path $Prefix "register-osh-shim.ps1"',
    'if (Test-Path -LiteralPath $reg) {',
    '    & $reg -Action Unregister -Command "pathman" -Owner "pathman" -Scope $shimScope',
    '    & $reg -Action Unregister -Command "path" -Owner "pathman" -Scope $shimScope',
    '}',
    'Remove-Item -LiteralPath $Prefix -Recurse -Force',
    'Write-Host "Removed $Prefix and unregistered pathman/path CLI shims."'
) -join "`n"
[IO.File]::WriteAllText($uninstall, $uninstallBody + "`n", [Text.UTF8Encoding]::new($false))

Remove-LegacyPathEntry -Dir $Prefix -TargetScope $shimScope

# Register pathman + path shims AND detect/correct any unprioritized base/auto shim PATH entries
$commonReg = @("-Action", "Register", "-StubExe", $installedStub, "-Owner", "pathman", "-Package", "DevCentr.Pathman", "-Scope", $shimScope)
if ($SkipPath) { $commonReg += "-SkipPath" }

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

Write-Host "Installed Pathman to $Prefix"
& $installedPathman status
