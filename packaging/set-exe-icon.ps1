#Requires -Version 5.1
<#
.SYNOPSIS
  Embed pathman.ico into pathman-gui.exe (PE resources) via electron/rcedit.
#>
param(
    [Parameter(Mandatory = $true)][string]$ExePath,
    [string]$IcoPath = "",
    [string]$RceditPath = ""
)

$ErrorActionPreference = "Stop"

function Resolve-Rcedit([string]$hint) {
    if ($hint -and (Test-Path -LiteralPath $hint -PathType Leaf)) { return (Resolve-Path $hint).Path }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "AgentWorkspace\utilities\rcedit\rcedit-x64.exe"),
        (Join-Path $env:USERPROFILE "AgentWorkspace\utilities\rcedit\rcedit-x64.exe"),
        (Join-Path $PSScriptRoot "rcedit-x64.exe")
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return (Resolve-Path $c).Path }
    }
    $dir = Join-Path $env:LOCALAPPDATA "AgentWorkspace\utilities\rcedit"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $dest = Join-Path $dir "rcedit-x64.exe"
    $url = "https://github.com/electron/rcedit/releases/download/v2.0.0/rcedit-x64.exe"
    Invoke-WebRequest -Uri $url -OutFile $dest
    return $dest
}

if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
    throw "Exe not found: $ExePath"
}
if (-not $IcoPath) {
    $IcoPath = Join-Path $PSScriptRoot "..\assets\icons\pathman.ico"
}
if (-not (Test-Path -LiteralPath $IcoPath -PathType Leaf)) {
    throw "Icon not found: $IcoPath"
}

$rcedit = Resolve-Rcedit $RceditPath
& $rcedit $ExePath --set-icon $IcoPath
if ($LASTEXITCODE -ne 0) {
    throw "rcedit failed with exit $LASTEXITCODE"
}
Write-Host "Set icon on $ExePath from $IcoPath"
