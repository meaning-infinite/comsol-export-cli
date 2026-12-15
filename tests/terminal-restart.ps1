#requires -Version 5.1
# Verify the real cmd.exe handoff, with two short stand-ins for consecutive UI processes.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$root = Join-Path $base ('TEMP_tui_restart_' + [guid]::NewGuid().ToString('N'))
$app = Join-Path $root '工具 with spaces'
$driver = Join-Path $app 'driver'
$oldRestore = $env:COMSOL_EXPORT_RESTORE
try {
    $env:COMSOL_EXPORT_RESTORE = $null
    [void][IO.Directory]::CreateDirectory($driver)
    $bat = Join-Path $app 'run.bat'
    $launch = Join-Path $driver 'Launch.bat'
    Copy-Item -LiteralPath (Join-Path $repo 'run.bat') -Destination $bat
    Copy-Item -LiteralPath (Join-Path $repo 'driver/Launch.bat') -Destination $launch
    $test = @'
$ErrorActionPreference = 'Stop'
$ticket = $env:COMSOL_TUI_LAUNCHER
if ($ticket -notmatch '^[0-9a-f]{32}$') { throw 'Missing launcher ticket' }
$receipt = Join-Path $PSScriptRoot 'previous.txt'
$arguments = $args -join '|'
if (-not [IO.File]::Exists($receipt)) {
    [IO.File]::WriteAllLines($receipt,@($ticket,$PID,$arguments))
    # Move the byte offset of the line after powershell.exe, as an in-place update would.
    $file = Join-Path $PSScriptRoot 'driver\Launch.bat'
    $contents = [IO.File]::ReadAllText($file)
    [IO.File]::WriteAllText($file,"@rem Updated launcher on disk`r`n" + $contents,[Text.Encoding]::ASCII)
    exit 75
}
$previous = [IO.File]::ReadAllLines($receipt)
if ($env:COMSOL_EXPORT_RESTORE -ne $previous[0] -or $ticket -eq $previous[0]) { throw 'Lost or reused a ticket' }
if (Get-Process -Id ([int]$previous[1]) -ErrorAction SilentlyContinue) { throw 'Old client still running' }
if ($arguments -ne $previous[2] -or $arguments -ne '-Models|路径 with spaces|-Console') { throw 'Changed arguments' }
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'ready.txt'),$ticket)
exit 0
'@
    [IO.File]::WriteAllText((Join-Path $app 'cli.ps1'),$test,[Text.Encoding]::UTF8)
    $log = @('' | & $bat -Models '路径 with spaces' -Console 2>&1)
    if ($LASTEXITCODE -ne 0 -or -not [IO.File]::Exists((Join-Path $app 'ready.txt'))) {
        throw "Restart failed with $LASTEXITCODE $log"
    }
    Write-Output 'PASS replaced launcher restarts once after old client exits, retaining arguments and session'
} finally {
    $env:COMSOL_EXPORT_RESTORE = $oldRestore
    $dir = [IO.Path]::GetFullPath($root)
    if ([IO.Path]::GetDirectoryName($dir) -eq $base -and [IO.Path]::GetFileName($dir) -match '^TEMP_tui_restart_[0-9a-f]{32}$' -and
        [IO.Directory]::Exists($dir)) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
