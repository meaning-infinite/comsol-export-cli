#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$sandbox = Join-Path $tempRoot ('TEMP_comsol_package_' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $sandbox 'source'
$deploy = Join-Path $sandbox '旧安装 CLI'
$previousLocal = $env:LOCALAPPDATA
try {
    $env:LOCALAPPDATA = Join-Path $sandbox 'local'
    [IO.Directory]::CreateDirectory($source) | Out-Null
    [IO.Directory]::CreateDirectory($deploy) | Out-Null
    $layout = Import-PowerShellDataFile -LiteralPath (Join-Path $repo 'release.psd1')
    foreach ($rel in @($layout.Files) + @($layout.Directories)) {
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $source -Recurse
    }
    & (Join-Path $source 'pack.ps1')
    $zip = (Get-ChildItem -LiteralPath (Join-Path $source 'dist') -Filter '*.zip').FullName
    $hash = (Get-FileHash $zip).Hash
    [IO.File]::WriteAllText((Join-Path $deploy 'update.ps1'), 'throw "legacy updater called"')
    [IO.File]::WriteAllText((Join-Path $deploy 'README.md'),'prior version')
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $source 'update.ps1') -Offline $zip -InstallDir $deploy
    if ($LASTEXITCODE -ne 0 -or (Get-FileHash $zip).Hash -ne $hash) { throw 'offline installation or archive retention failed' }
    foreach ($f in @($layout.Required) + @($layout.Files | Where-Object { $_ -ne 'update.bat' })) {
        if ((Get-FileHash -LiteralPath (Join-Path $deploy $f)).Hash -ne (Get-FileHash -LiteralPath (Join-Path $source $f)).Hash) { throw "not installed $f" }
    }
    $launcher = Join-Path $deploy 'update.bat'
    if (-not [IO.File]::Exists($launcher)) { $launcher += '.new' }
    if ((Get-FileHash $launcher).Hash -ne (Get-FileHash (Join-Path $source 'update.bat')).Hash) { throw 'launcher missing' }
    Write-Output 'PASS all required modules, assets, classes, documents and launcher installed; input ZIP is intact'
    $bad = Join-Path $sandbox 'incomplete.zip'
    Copy-Item -LiteralPath $zip -Destination $bad
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $pkg = [IO.Compression.ZipFile]::Open($bad,'Update')
    try {
        $entry = @($pkg.Entries | Where-Object { $_.FullName.Replace('\','/') -like '*/modules/image.psd1' })[0]
        $entry.Delete()
    } finally { $pkg.Dispose() }
    $readme=Join-Path $deploy 'README.md'
    [IO.File]::WriteAllText($readme,'sentinel')
    $ErrorActionPreference = 'Continue'
    $discard = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $deploy 'update.ps1') -Offline $bad 2>&1
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE -eq 0 -or [IO.File]::ReadAllText($readme) -ne 'sentinel' -or -not [IO.File]::Exists($bad)) {
        throw 'incomplete package was applied'
    }
    Write-Output 'PASS incomplete package rejected before changing installation'

    # Through the double-click entry, including paths with spaces and another working directory.
    $dist = [IO.Directory]::CreateDirectory((Join-Path $deploy 'dist')).FullName
    $bat = Join-Path $deploy 'update-offline.bat'
    function Invoke-Launcher {
        $start = [Diagnostics.ProcessStartInfo]::new($env:ComSpec,('/d /v:off /s /c ""{0}" <nul"' -f $bat))
        $start.UseShellExecute = $false
        $process = [Diagnostics.Process]::Start($start)
        try { $process.WaitForExit(); return $process.ExitCode } finally { $process.Dispose() }
    }
    if ((Invoke-Launcher) -eq 0) { throw 'empty dist was accepted' }
    $packageName = [IO.Path]::GetFileName($zip)
    $currentZip = Join-Path $dist $packageName
    Copy-Item -LiteralPath $zip -Destination $currentZip
    $old = Join-Path $dist 'COMSOL导出CLI_v1.9.99.zip'
    [IO.File]::WriteAllText($old,'older version uploaded later')
    [IO.File]::SetLastWriteTimeUtc($old,[datetime]::UtcNow.AddDays(1))
    [IO.File]::WriteAllText((Join-Path $dist 'unrelated.zip'),'unrelated file')
    [IO.File]::WriteAllText((Join-Path $deploy 'release.psd1'),'@{Files=@()}')
    [IO.File]::WriteAllText((Join-Path $deploy 'cli.ps1'), '$script:CliVersion = ''v1.9.99''')
    # Same BAT is running during replacement; cmd must return the installer result.
    [IO.File]::AppendAllText($bat,"`r`nrem Old copy`r`n")
    if ((Invoke-Launcher) -ne 0 -or (Get-FileHash $readme).Hash -ne (Get-FileHash (Join-Path $source 'README.md')).Hash -or
        (Get-FileHash $bat).Hash -ne (Get-FileHash (Join-Path $source 'update-offline.bat')).Hash -or
        (Get-FileHash $currentZip).Hash -ne $hash) { throw 'double-click upgrade failed' }
    Write-Output 'PASS automatic numeric version selection, launcher replacement and ZIP retention'
    [IO.File]::WriteAllText((Join-Path $deploy 'run.bat'),'previous launcher')
    [IO.File]::WriteAllText($readme,'locked document')
    $lock = [IO.File]::Open($readme,'Open','Read','Read')
    try { $lockedExit = Invoke-Launcher } finally { $lock.Dispose() }
    if ($lockedExit -eq 0 -or [IO.File]::ReadAllText((Join-Path $deploy 'run.bat')) -ne 'previous launcher') {
        throw 'a locked file did not roll back the earlier launcher change'
    }
    Write-Output 'PASS installation rolls back when a destination file is locked'
    $legacyZip = Join-Path $dist 'comsol-export-20261203123456-1234abcd.zip'
    Copy-Item -LiteralPath $currentZip -Destination $legacyZip
    [IO.File]::Delete($currentZip)
    if ((Invoke-Launcher) -ne 0 -or (Get-FileHash $readme).Hash -ne (Get-FileHash (Join-Path $source 'README.md')).Hash) {
        throw 'retry with timestamp-only package failed'
    }
    Write-Output 'PASS retry from timestamp-only package reads the embedded CLI version'
    [IO.File]::WriteAllText($readme,'sentinel')
    Copy-Item -LiteralPath $bad -Destination $legacyZip -Force
    if ((Invoke-Launcher) -eq 0 -or [IO.File]::ReadAllText($readme) -ne 'sentinel') { throw 'auto mode applied corrupt ZIP' }
    Write-Output 'PASS automatic update reports corrupt ZIP and preserves installed files'
} finally {
    $env:LOCALAPPDATA = $previousLocal
    $target = [IO.Path]::GetFullPath($sandbox)
    if ([IO.Path]::GetDirectoryName($target) -eq $tempRoot.TrimEnd('\') -and
        [IO.Path]::GetFileName($target) -like 'TEMP_comsol_package_*' -and [IO.Directory]::Exists($target)) {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
