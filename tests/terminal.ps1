#requires -Version 5.1
# Run the real launcher and CLI argument handling against a private, headless terminal fixture.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$driver = Join-Path $repo 'driver'
$tokens=$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $driver 'Start-Cli.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw $errors[0] }
foreach ($fn in $ast.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$box=Join-Path $temp ('TEMP_comsol_font_'+[guid]::NewGuid().ToString('N'))
$savedLocal=$env:LOCALAPPDATA
$savedProfile=$env:WT_PROFILE_ID
try {
    $env:LOCALAPPDATA=$box
    $env:WT_PROFILE_ID=''
    $fixture=Join-Path $box '路径 with spaces'
    $privateDriver=Join-Path $fixture 'driver'
    [void][IO.Directory]::CreateDirectory($privateDriver)
    foreach ($name in 'Start-Cli.ps1','terminal-profile.json') { [IO.File]::Copy((Join-Path $driver $name),(Join-Path $privateDriver $name)) }
    $script:LauncherFile=Join-Path $privateDriver 'Start-Cli.ps1'
    $script:ProfileFile=Join-Path $privateDriver 'terminal-profile.json'
    $script:PowerShellExe=Join-Path $PSHOME 'powershell.exe'
    $profile=(Get-Content -LiteralPath $script:ProfileFile -Raw -Encoding UTF8 | ConvertFrom-Json).profiles[0]
    $script:expectedId=$profile.guid
    Install-CliFontProfile $box
    $fragment=Join-Path $box 'Microsoft\Windows Terminal\Fragments\ComsolExportCli\terminal-profile.json'
    if ($profile.font.face -cne 'Consolas, SimHei' -or (Get-FileHash $fragment).Hash -ne (Get-FileHash $script:ProfileFile).Hash) { throw 'Unexpected font profile' }
    [IO.File]::AppendAllText($fragment," ")
    $hash=(Get-FileHash $fragment).Hash
    Install-CliFontProfile $box
    if ((Get-FileHash $fragment).Hash -ne $hash) { throw 'Existing profile overwritten' }
    Write-Output 'PASS application font stack and idempotent user profile registration'

    [IO.File]::WriteAllText((Join-Path $fixture 'cli.ps1'),@'
$state=@{argv=@($args); cwd=(Get-Location).ProviderPath}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'receipt.json'),(ConvertTo-Json $state -Compress))
exit 3
'@,[Text.Encoding]::UTF8)
    # cmd's /c pause is a builtin; simple words must reach the command interpreter literally.
    $probe=Start-CliProgram $env:ComSpec @('/d','/c','exit','7')
    try { $probe.WaitForExit(); if ($probe.ExitCode -ne 7) { throw 'Console built-in arguments changed' } }
    finally { $probe.Dispose() }
    function Get-FontTerminal { 'fixture' }
    function Start-CliProgram([string]$exe,[string[]]$arguments) {
        $profileAt=[array]::IndexOf($arguments,'-p')
        if ($exe -ne 'fixture' -or $profileAt -lt 0 -or $arguments[$profileAt+1] -ne $script:expectedId) { throw 'Incorrect profile selection' }
        $start=[Diagnostics.ProcessStartInfo]::new($script:PowerShellExe,
            ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -ComsolTerminalPipe {1}' -f $script:LauncherFile,$arguments[-1]))
        $start.UseShellExecute=$false
        $start.CreateNoWindow=$true
        $start.RedirectStandardInput=$true
        $start.EnvironmentVariables['WT_PROFILE_ID']=$script:returnedId
        $proc=[Diagnostics.Process]::Start($start)
        $proc.StandardInput.Close()
        return $proc
    }
    $receipt=Join-Path $fixture 'receipt.json'
    $script:returnedId='{00000000-0000-0000-0000-000000000000}'
    $refused=Open-CliFontWindow @('-Mode','watch')
    if ($null -ne $refused -or [IO.File]::Exists($receipt)) { throw 'Unmatched terminal dispatched a job' }
    $script:returnedId=$script:expectedId
    $values=@('-Models','D:\模型 with space\','-Recipe','a;b & c','quote"here','')
    $code=Open-CliFontWindow $values
    $got=Get-Content -LiteralPath $receipt -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($code -ne 3 -or $got.cwd -cne (Get-Location).ProviderPath -or $got.argv.Count -ne $values.Count) { throw 'Exit code, directory or argument count changed' }
    for ($i=0;$i -lt $values.Count;$i++) { if ($got.argv[$i] -cne $values[$i]) { throw "Changed argument $i" } }
    Write-Output 'PASS profile handoff, working directory, literal arguments and CLI exit code'
} finally {
    $env:LOCALAPPDATA=$savedLocal
    $env:WT_PROFILE_ID=$savedProfile
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($box)) -eq $temp -and
        [IO.Path]::GetFileName($box) -like 'TEMP_comsol_font_*' -and [IO.Directory]::Exists($box)) {
        Remove-Item -LiteralPath $box -Recurse -Force
    }
}
