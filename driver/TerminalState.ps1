#requires -Version 5.1
# Per-user preferences and per-installation view state, independent of the scheduler.
function Write-TerminalJson($path, $value) {
    $temp = Join-Path ([IO.Path]::GetDirectoryName($path)) ('TEMP_' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $value -Depth 4), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp,$path,[Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temp,$path) }
    } finally { [IO.File]::Delete($temp) }
}

function New-TerminalSession {
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $id = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($ScriptDir.ToUpperInvariant()))).Replace('-','').Substring(0,16) }
    finally { $hash.Dispose() }
    $folder = Join-Path $StateDir ('tui-' + $id)
    [void][IO.Directory]::CreateDirectory($folder)
    [pscustomobject]@{
        Folder = $folder
        Dirs = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Leases = @{}
        Focus = ''
        Hub = $null
    }
}

# Claim a batch only while its viewing window is open. A crash also releases the handle.
function Open-TerminalBatch($session, [string]$id) {
    if ($id -notmatch '^[a-f0-9]{32}$') { return $false }
    if ($session.Leases.ContainsKey($id)) { return $true }
    try {
        $session.Leases[$id] = [IO.FileStream]::new((Join-Path $session.Folder ($id + '.lock')),
            'OpenOrCreate','ReadWrite','None',1,'DeleteOnClose')
        return $true
    } catch [IO.IOException] {
        if (($_.Exception.GetBaseException().HResult -band 0xffff) -notin @(32,33)) { throw }
        return $false
    }
}

function Save-TerminalSession($session, $ui, [string]$name='last', $hubState=$null) {
    $visible = [Collections.Generic.HashSet[string]]::new($session.Dirs, [StringComparer]::OrdinalIgnoreCase)
    $visible.ExceptWith($ui.Dismissed())
    Write-TerminalJson (Join-Path $session.Folder ($name + '.json')) @{
        Version=$script:CliVersion; Hub=$hubState; Dirs=[string[]]$visible; Focus=$ui.SelectedDir
    }
}

function Restore-TerminalSession($session, [string]$restart) {
    $explicit = $restart -match '^[0-9a-f]{32}$'
    if (-not $explicit) { $restart = 'last' }
    $path = Join-Path $session.Folder ($restart + '.json')
    $keep = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ([IO.File]::Exists($path)) {
        try {
            $saved = [IO.File]::ReadAllText($path) | ConvertFrom-Json
            if ($explicit) { $session.Hub=$saved.Hub }
            if ($explicit -or $saved.Version -ne $script:CliVersion) {
                $keep.UnionWith([string[]]$saved.Dirs)
                $session.Focus = $saved.Focus
            }
        } catch { Write-Verbose $_.Exception.Message }
    }
    $queue = @(Get-Queue)
    $legacy = $null
    $driverPath = Join-Path $ScriptDir 'driver'
    foreach ($row in $queue) {
        if ($row.driverDir -ne $driverPath -or $row.jobDir -match '[\\/]tui-[a-f0-9]{16}[\\/]workspaces[\\/]') { continue }
        $active = $row.status -in @('running','pending')
        if (-not $active -and -not $keep.Contains($row.jobDir)) { continue }
        # v1.23 had no origin field. Only an exact live -DispatchBatch command proves it came from that TUI.
        if (-not $row.tui -and -not $keep.Contains($row.jobDir)) {
            if ($null -ne $row.tui) { continue }
            if ($null -eq $legacy) {
                $legacy = @{}
                try {
                    $pattern = '(?i)-File\s+"' + [regex]::Escape((Join-Path $ScriptDir 'cli.ps1')) + '"\s+-DispatchBatch\s+([0-9a-f]{32})\s*$'
                    foreach ($proc in Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop) {
                        if ($proc.CommandLine -match $pattern) { $legacy[$Matches[1]] = $true }
                    }
                } catch { Write-Verbose $_.Exception.Message }
            }
            if (-not $legacy[[string]$row.cpuBatchId]) { continue }
        }
        if (Open-TerminalBatch $session $row.cpuBatchId) { [void]$session.Dirs.Add($row.jobDir) }
    }
    if ($explicit -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) }
}

# Never reorder the persisted queue: the CLI also accepts its original item numbers.
function Get-NewestTerminalJobs($jobs) {
    $ranked = @(for ($i = 0; $i -lt $jobs.Count; $i++) {
        $time = [datetimeoffset]::MinValue
        [void][datetimeoffset]::TryParse([string]$jobs[$i].created,[ref]$time)
        [pscustomobject]@{ Ticks=$time.UtcTicks; Position=$i; Job=$jobs[$i] }
    })
    # An older queue may omit timestamps. Ties use reverse submission order.
    $ranked | Sort-Object -Property Ticks,Position -Descending | ForEach-Object { $_.Job }
}

function Get-TerminalHistory {
    $ended = @(Get-Queue | Where-Object { $_.status -in @('done','failed','killed') -and $_.jobDir -notmatch '[\\/]tui-[a-f0-9]{16}[\\/]workspaces[\\/]' })
    foreach ($item in Get-NewestTerminalJobs $ended) { ConvertTo-TerminalRow $item }
}

# A queued solve can enter export after an in-place application update.
# Give the controller the exact launcher/classes validated at submission.
function Get-TerminalWorkerFiles([string]$driver, [bool]$solveOnly) {
    $files = @('Invoke-BatchSolve.ps1')
    if (-not $solveOnly) { $files += [IO.Directory]::GetFiles($driver,'ExportDriver*.class') | ForEach-Object { [IO.Path]::GetFileName($_) } }
    $content = [ordered]@{}
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($name in ($files | Sort-Object)) {
            $data = [IO.File]::ReadAllBytes((Join-Path $driver $name))
            $content[$name] = $data
            [void]$hash.TransformBlock($data,0,$data.Length,$data,0)
        }
        [void]$hash.TransformFinalBlock([byte[]]@(),0,0)
        $key = [BitConverter]::ToString($hash.Hash).Replace('-','')
    } finally { $hash.Dispose() }
    $dir = Join-Path $StateDir ("runtime\$key\driver")
    [void][IO.Directory]::CreateDirectory($dir)
    foreach ($name in $content.Keys) {
        $path = Join-Path $dir $name
        if ([IO.File]::Exists($path)) { continue }
        $tmp = Join-Path $dir ('TEMP_' + [guid]::NewGuid().ToString('N'))
        try {
            [IO.File]::WriteAllBytes($tmp,$content[$name])
            try { [IO.File]::Move($tmp,$path) }
            catch [IO.IOException] { if (-not [IO.File]::Exists($path)) { throw } }
        } finally { [IO.File]::Delete($tmp) }
    }
    return $dir
}
