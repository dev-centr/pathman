#Requires -Version 5.1
<#
.SYNOPSIS
  Build DevCentr.Pathman and DevCentr.PathmanGui NSIS setup executables via Ibex.
#>
[CmdletBinding()]
param(
    [string] $Version = "",
    [string] $IbexExe = "",
    [string] $StubExe = "",
    [string] $OutDir = "dist"
)

$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
Push-Location $root
try {
    if (-not $Version) {
        $Version = ([IO.File]::ReadAllText((Join-Path $root "VERSION"))).Trim()
    }
    $Version = $Version.TrimStart("v")

    if (-not $IbexExe) {
        $cmd = Get-Command ibex.exe -ErrorAction SilentlyContinue
        if ($cmd) {
            $IbexExe = $cmd.Source
        } else {
            $cand = Join-Path (Split-Path $root -Parent) "ibex-install-builder\ibex.exe"
            if (Test-Path -LiteralPath $cand) { $IbexExe = (Resolve-Path $cand).Path }
        }
    }
    if (-not $IbexExe -or -not (Test-Path -LiteralPath $IbexExe)) {
        throw "ibex.exe not found. Pass -IbexExe or install DevCentr.Ibex."
    }

    if ($StubExe) {
        if (-not (Test-Path -LiteralPath $StubExe)) {
            throw "StubExe not found: $StubExe"
        }
        $env:OSH_SHIM_STUB = (Resolve-Path $StubExe).Path
    } elseif (-not $env:OSH_SHIM_STUB) {
        $localStub = Join-Path $root "osh-shim.exe"
        if (Test-Path -LiteralPath $localStub) {
            $env:OSH_SHIM_STUB = (Resolve-Path $localStub).Path
        }
    }

    $outFull = [IO.Path]::GetFullPath((Join-Path $root $OutDir))
    New-Item -ItemType Directory -Force -Path $outFull | Out-Null
    $utf8NoBom = [Text.UTF8Encoding]::new($false)

    $packages = @(
        @{
            Name     = "pathman"
            Manifest = "packaging\ibex\pathman\installer.kdl"
            OutFile  = "Pathman-$Version-windows-x64-setup.exe"
            Files    = @("pathman.exe", "path.exe", "pathman-where.exe", "profiles.sdl", "LICENSE", "VERSION")
        },
        @{
            Name     = "pathman-gui"
            Manifest = "packaging\ibex\pathman-gui\installer.kdl"
            OutFile  = "PathmanGui-$Version-windows-x64-setup.exe"
            Files    = @("pathman-gui.exe", "assets\icons\pathman.ico", "pathman.exe", "path.exe", "pathman-where.exe", "profiles.sdl", "LICENSE", "VERSION")
        },
        @{
            Name     = "explorer-path-fix"
            Manifest = "packaging\ibex\explorer-path-fix\installer.kdl"
            OutFile  = "ExplorerPathFix-$Version-windows-x64-setup.exe"
            Files    = @("explorer-fix\bin\explorer-path-fix.exe", "explorer-fix\bin\explorer-path-fix-hook.dll", "LICENSE", "VERSION")
        }
    )

    $guiExe = Join-Path $root "pathman-gui.exe"
    $icoFile = Join-Path $root "assets\icons\pathman.ico"
    $setIconScript = Join-Path $root "packaging\set-exe-icon.ps1"
    if ((Test-Path -LiteralPath $guiExe) -and (Test-Path -LiteralPath $icoFile) -and (Test-Path -LiteralPath $setIconScript)) {
        & $setIconScript -ExePath $guiExe -IcoPath $icoFile
    }

    foreach ($pkg in $packages) {
        $stage = Join-Path $outFull ("_stage-" + $pkg.Name)
        if (Test-Path -LiteralPath $stage) {
            Remove-Item -LiteralPath $stage -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $stage | Out-Null
        try {
            foreach ($f in $pkg.Files) {
                $src = Join-Path $root $f
                if (-not (Test-Path -LiteralPath $src)) {
                    throw "Missing build artifact for $($pkg.Name): $src"
                }
                Copy-Item -LiteralPath $src -Destination (Join-Path $stage (Split-Path $f -Leaf)) -Force
            }
            $kdlText = [IO.File]::ReadAllText((Join-Path $root $pkg.Manifest))
            $kdlText = $kdlText -replace 'version "[^"]+"', "version `"$Version`""
            $kdlText = $kdlText -replace 'outFile "[^"]+"', "outFile `"$($pkg.OutFile)`""
            [IO.File]::WriteAllText((Join-Path $stage "installer.kdl"), $kdlText, $utf8NoBom)

            Write-Host "Building $($pkg.OutFile) with Ibex..."
            & $IbexExe build $stage --plugin=nsis
            if ($LASTEXITCODE -ne 0) {
                throw "Ibex build failed for $($pkg.Name) (exit $LASTEXITCODE)"
            }
            $built = Join-Path $stage ("dist\" + $pkg.OutFile)
            if (-not (Test-Path -LiteralPath $built)) {
                throw "Expected installer not found: $built"
            }
            $dest = Join-Path $outFull $pkg.OutFile
            Copy-Item -LiteralPath $built -Destination $dest -Force
            $len = (Get-Item -LiteralPath $dest).Length
            Write-Host "Created $dest ($len bytes)"
        } finally {
            if (Test-Path -LiteralPath $stage) {
                Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
} finally {
    Pop-Location
}
