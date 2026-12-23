#requires -Version 5.1
# No TUI session, network or model is needed.
$ErrorActionPreference='Stop'
Add-Type -Path (Join-Path $PSScriptRoot '..\driver\SoftwareLog.cs') -ReferencedAssemblies System.dll,System.Core.dll,System.Web.Extensions.dll
$root=Join-Path ([IO.Path]::GetTempPath()) ('TEMP_software_'+[guid]::NewGuid().ToString('N'))
$log=Join-Path $root 'log'
[void][IO.Directory]::CreateDirectory($root)
try {
    # Block the output directory, allow recovery, then force size and age rotation.
    [IO.File]::WriteAllText($log,'unavailable')
    [ComsolCli.SoftwareLog]::Start($log,'test','v0.0.0')
    Start-Sleep -Milliseconds 600
    [IO.File]::Move($log,(Join-Path $root 'blocker'))
    [void][IO.Directory]::CreateDirectory($log)
    $today=[datetime]::UtcNow.ToString('yyyyMMdd')
    $active=Join-Path $log "software-$today.jsonl"
    $stream=[IO.File]::Create($active)
    try {$stream.SetLength(4MB)} finally {$stream.Dispose()}
    $other=Join-Path $log 'software-user.jsonl'
    [IO.File]::WriteAllText($other,'untouched')
    $old=Join-Path $log 'software-20200101.jsonl'
    [IO.File]::WriteAllText($old,'old')
    [IO.File]::SetLastWriteTimeUtc($old,[datetime]::UtcNow.AddDays(-21))
    foreach ($i in 1..9) {
        $path=Join-Path $log ('software-202601{0:00}.jsonl' -f $i)
        [IO.File]::WriteAllText($path,'fixture')
        [IO.File]::SetLastWriteTimeUtc($path,[datetime]::UtcNow.AddDays(-1))
    }
    [ComsolCli.SoftwareLog]::Failure('app.failure',[Exception]::new('SECRET-CONTENT'))
    [ComsolCli.SoftwareLog]::Tool('read_result','remote','private-name',$false,1.234)
    [ComsolCli.SoftwareLog]::Stop()
    $lines=Get-Content -LiteralPath $active -Encoding UTF8
    if ($lines -match 'SECRET-CONTENT|private-name') {throw 'untrusted data in software log'}
    $rows=@($lines | ForEach-Object {ConvertFrom-Json -InputObject $_})
    if ($rows.Count -ne 3 -or $rows[0].dropped_events -ne 1 -or $rows[0].severity -ne 'ERROR' -or
        $rows[1].duration_ms -ne 1.234 -or $rows[-1].event -ne 'process.stop'){throw 'log recovery'}
    if ((Test-Path $old) -or [IO.File]::ReadAllText($other) -ne 'untouched' -or
        @(Get-ChildItem $log -Filter 'software-2*.jsonl').Count -ne 8 -or
        @(Get-ChildItem $log -Filter "software-$today-*.jsonl").Count -ne 1){throw 'retention'}
    'PASS write failure isolation, recovery, redaction, rotation and retention'
} finally {
    [ComsolCli.SoftwareLog]::Stop()
    if ((Split-Path -Parent $root) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        (Split-Path -Leaf $root) -match '^TEMP_software_[0-9a-f]{32}$'){
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
