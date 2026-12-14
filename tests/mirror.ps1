#requires -Version 5.1
# Verify route selection and the Git blob check with a private, deterministic network fixture.
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repoRoot 'update.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($fn in $ast.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$Repo = 'owner/test'
$Branch = 'master'
$commit = 'a' * 40
$Source = ''
$before = $env:TEMP
$root = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$box = Join-Path $root ('TEMP_tui_mirror_' + [guid]::NewGuid().ToString('N'))
function New-Payload($path,[string]$data) {
    $zip = [IO.Compression.ZipFile]::Open($path,'Create')
    try {
        foreach ($item in @(@{Name='cli.ps1';Text=$data},@{Name='empty';Text=''})) {
            $stream = $zip.CreateEntry("test-$commit/" + $item.Name).Open()
            $bytes = [Text.Encoding]::ASCII.GetBytes($item.Text)
            try { $stream.Write($bytes,0,$bytes.Length) } finally { $stream.Dispose() }
        }
    } finally { $zip.Dispose() }
}
function Invoke-RestMethod($Uri,$Headers,[switch]$UseBasicParsing,$TimeoutSec) {
    if ($Uri -like '*/commits/master') { return @{sha=$commit} }
    if ($Uri -ne "https://api.github.com/repos/owner/test/git/trees/${commit}?recursive=1") { throw 'Unexpected API URL' }
    $tree
}
function Invoke-WebRequest($Uri,$Headers,$OutFile,[switch]$UseBasicParsing,$TimeoutSec) {
    $calls.Add($Uri)
    if ($Uri -match '^https://(ghfast.top|ghproxy.net)/') {
        if ($Headers.Authorization) { $script:leak = $true }
        [IO.File]::Copy($script:reply,$OutFile,$true)
    } else { [IO.File]::WriteAllText($OutFile,('a'*1200)) }
}
try {
    [void][IO.Directory]::CreateDirectory($box)
    $env:TEMP = $box
    $good = Join-Path $box 'valid.zip'
    $bad = Join-Path $box 'corrupt.zip'
    New-Payload $good 'abc'
    New-Payload $bad 'abd'
    $tree = @{truncated=$false;tree=@(
        @{type='blob';path='cli.ps1';size=3;mode='100644';sha='f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f'},
        @{type='blob';path='empty';size=0;mode='100644';sha='e69de29bb2d1d6434b8b29ae775ad8c2e48c5391'}
    )}
    if (-not (Test-CommitArchive $good $commit $tree) -or (Test-CommitArchive $bad $commit $tree)) { throw 'Archive verification failed' }
    Write-Output 'PASS Git identities verified, same-size tampering rejected'
    $calls = [Collections.Generic.List[string]]::new()
    $PreferMirror = $false
    $script:reply = $good
    $path = Get-Package 'fixture'
    if ($calls.Count -ne 1 -or $calls[0] -notlike 'https://codeload.github.com/*') { throw 'Unexpected mirror access in direct mode' }
    Write-Output 'PASS direct mode bypasses all mirrors'
    $calls.Clear()
    $PreferMirror = $true
    $path = Get-Package 'fixture'
    if ($calls.Count -ne 1 -or $calls[0] -notlike "https://ghfast.top/*$commit.zip" -or $script:leak) { throw 'Mirror routing or headers' }
    Write-Output 'PASS mirror first, pinned archive, no token sent to third parties'
    $calls.Clear()
    $script:reply = $bad
    $path = Get-Package 'fixture'
    if ($calls.Count -ne 3 -or $calls[-1] -notlike 'https://codeload.github.com/*' -or $script:leak) { throw 'Bad mirror fallback' }
    Write-Output 'PASS corrupted mirror responses fall back to GitHub'
} finally {
    $env:TEMP = $before
    $target = [IO.Path]::GetFullPath($box)
    if ([IO.Path]::GetDirectoryName($target) -eq $root -and [IO.Path]::GetFileName($target) -like 'TEMP_tui_mirror_*') {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
