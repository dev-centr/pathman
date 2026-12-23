$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$binDir = Join-Path $root 'bin'
New-Item -ItemType Directory -Force -Path $binDir | Out-Null

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { throw "vswhere.exe not found; install Visual Studio C++ Build Tools." }
$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$vcvars = Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { throw "vcvars64.bat not found at $vcvars" }

$hookSrc = Join-Path $PSScriptRoot 'explorer_path_fix_hook.c'
$hostSrc = Join-Path $PSScriptRoot 'test_host.c'
$benchSrc = Join-Path $PSScriptRoot 'bench_hook.c'
$hookOut = Join-Path $binDir 'explorer-path-fix-hook.dll'
$hostOut = Join-Path $binDir 'test_host.exe'
$benchOut = Join-Path $binDir 'bench_hook.exe'

$cmd = "`"$vcvars`" >nul && cl /nologo /O2 /W4 /LD `"$hookSrc`" /Fe:`"$hookOut`" /Fo:`"$binDir\hook.obj`" user32.lib advapi32.lib && cl /nologo /O2 /W4 `"$hostSrc`" /Fe:`"$hostOut`" /Fo:`"$binDir\test_host.obj`" kernel32.lib && cl /nologo /O2 /W4 `"$benchSrc`" /Fe:`"$benchOut`" /Fo:`"$binDir\bench_hook.obj`" kernel32.lib user32.lib shell32.lib ole32.lib psapi.lib"
cmd.exe /c $cmd
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Remove-Item (Join-Path $binDir 'hook.obj'), (Join-Path $binDir 'test_host.obj'), (Join-Path $binDir 'bench_hook.obj'), (Join-Path $binDir 'explorer-path-fix-hook.lib'), (Join-Path $binDir 'explorer-path-fix-hook.exp') -ErrorAction SilentlyContinue
Write-Host "Built $hookOut, $hostOut, and $benchOut"
