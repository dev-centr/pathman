<#
.SYNOPSIS
  Verifies FreeCLI CLI Output CO-21..CO-24 (console text encoding) for the installed path/pathman on Windows.
.DESCRIPTION
  For Windows PowerShell 5.1 and pwsh, in a fresh hidden console set to code
  page 437: runs the tool, reads the console screen buffer back, and checks the
  the em dash are intact and that the code page is still 437
  afterwards. Then checks redirected output (cmd.exe redirection and
  Start-Process redirection) is raw UTF-8 with no BOM. The PowerShell
  redirection (> and Out-File) result is reported as measured, because the host
  decodes native output itself.
.EXAMPLE
  powershell -File packaging\verify-console-encoding.ps1
#>
param(
    [string]$Exe = (Join-Path $env:USERPROFILE '.local\bin\path.exe'),
    [string[]]$ToolArgs = @('which', ('x' + [char]0x2014 + 'y')),
    [string]$Probe
)
$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)
if ($ToolArgs.Count -eq 1 -and $ToolArgs[0].Contains(',')) { $ToolArgs = $ToolArgs[0].Split(',') }

if ($Probe) {
    # Inner run: inside the fresh console.
    Add-Type -Namespace Con -Name Api -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32.dll", CharSet=CharSet.Unicode)] public static extern bool ReadConsoleOutputCharacterW(IntPtr h, System.Text.StringBuilder s, uint len, uint coord, out uint read);
'@
    $null = chcp 437
    Clear-Host
    & $Exe @ToolArgs
    $rows = [Console]::CursorTop
    $width = [Console]::BufferWidth
    $h = [Con.Api]::GetStdHandle(-11)
    $lines = New-Object System.Collections.Generic.List[string]
    for ($y = 0; $y -lt $rows; $y++) {
        $sb = New-Object System.Text.StringBuilder $width
        $n = [uint32]0
        $null = [Con.Api]::ReadConsoleOutputCharacterW($h, $sb, [uint32]$width, [uint32]($y -shl 16), [ref]$n)
        $lines.Add($sb.ToString().TrimEnd())
    }
    $cp = (chcp) -join ''
    $out = "HOST=$($PSVersionTable.PSVersion)`nCHCP_AFTER=$cp`n--SCREEN--`n" + ($lines -join "`n") + "`n"
    [IO.File]::WriteAllText($Probe, $out, $utf8)
    return
}

$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    if ($ok) { $mark = 'PASS' } else { $mark = 'FAIL'; $script:fail++ }
    Write-Output ("{0}  {1} {2}" -f $mark, $name, $detail)
}
$Exe = (Resolve-Path $Exe).Path
$box = [string][char]0x2014   # em dash echoed back by 'path which'
$gamma = [string][char]0x00D4 # first character of the code-page-437 mojibake for an em dash
foreach ($hostExe in 'powershell.exe', 'pwsh.exe') {
    if (-not (Get-Command $hostExe -ErrorAction SilentlyContinue)) { Write-Output "SKIP  $hostExe not found"; continue }
    $outFile = Join-Path $env:TEMP ("co-probe-" + [guid]::NewGuid().ToString('N') + '.txt')
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-Exe', ('"' + $Exe + '"'), '-ToolArgs', ($ToolArgs -join ','), '-Probe', ('"' + $outFile + '"'))
    $p = Start-Process $hostExe -ArgumentList $argList -WindowStyle Hidden -Wait -PassThru
    if (-not (Test-Path $outFile)) { Check "$hostExe console probe ran" $false "(exit $($p.ExitCode))"; continue }
    $txt = [IO.File]::ReadAllText($outFile, $utf8); Remove-Item $outFile
    $hostLine = ($txt -split "\r?\n")[0]
    Check "$hostExe console shows the em dash" ($txt.Contains($box)) $hostLine
    Check "$hostExe console has no code-page-437 mojibake" (-not $txt.Contains($gamma)) ''
    Check "$hostExe leaves the code page at 437" ($txt -match 'CHCP_AFTER=.*437') ''
}

# Redirected output: raw UTF-8, no BOM.
$f1 = Join-Path $env:TEMP 'co-cmd-redirect.txt'
$cmdLine = '""' + $Exe + '" ' + ($ToolArgs -join ' ') + ' > "' + $f1 + '""'
cmd.exe /c $cmdLine
$b = [IO.File]::ReadAllBytes($f1)
Check 'cmd.exe redirect has no BOM' (($b.Length -gt 3) -and -not ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)) "($($b.Length) bytes)"
$s = $utf8.GetString($b)
Check 'cmd.exe redirect is UTF-8 with the em dash and no U+FFFD' ($s.Contains($box) -and -not $s.Contains([string][char]0xFFFD)) ''
Check 'cmd.exe redirect uses LF line endings only' (-not $s.Contains("`r")) ''

$f2 = Join-Path $env:TEMP 'co-start-process.txt'
$null = Start-Process $Exe -ArgumentList $ToolArgs -RedirectStandardOutput $f2 -WindowStyle Hidden -Wait
$s2 = $utf8.GetString([IO.File]::ReadAllBytes($f2))
Check 'Start-Process -RedirectStandardOutput is UTF-8 with the em dash' ($s2.Contains($box)) ''

# PowerShell's own redirection: reported, not asserted (the host decodes native output).
$f3 = Join-Path $env:TEMP 'co-ps-redirect.txt'
& $Exe @ToolArgs > $f3
$raw = [IO.File]::ReadAllBytes($f3)
if ($raw.Length -ge 2 -and $raw[0] -eq 0xFF -and $raw[1] -eq 0xFE) { $kind = 'UTF-16LE'; $round = [Text.Encoding]::Unicode.GetString($raw) } else { $kind = 'bytes'; $round = $utf8.GetString($raw) }
Write-Output ("INFO  this host's '>' wrote $kind; the em dash intact: " + $round.Contains($box) + " (host $($PSVersionTable.PSVersion), [Console]::OutputEncoding.CodePage=$([Console]::OutputEncoding.CodePage))")
Remove-Item $f1, $f2, $f3 -ErrorAction SilentlyContinue
if ($fail) { Write-Output "$fail check(s) failed"; exit 1 } else { Write-Output 'all checks passed' }
