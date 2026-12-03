#requires -Version 5.1
function Initialize-CpuGroups {
    if (-not ('ComsolCli.CpuGroups' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'CpuGroups.cs') }
}

function Get-CpuBudget {
    try {
        Initialize-CpuGroups
        if ([ComsolCli.CpuGroups]::GetActiveProcessorGroupCount() -gt 1) {
            return [int][ComsolCli.CpuGroups]::GetActiveProcessorCount([uint16]::MaxValue)
        }
    } catch { Write-Verbose $_.Exception.Message }
    return [Environment]::ProcessorCount
}

function Select-CpuGroup($groups, [int]$cores, $recent) {
    $best = $null
    $bestScore = -1.0
    foreach ($g in $groups) {
        if ($g.Count -lt $cores) { continue }
        # A just-created worker may still be loading. Count its reservation only until load becomes visible.
        $score = [math]::Min($g.Idle, [math]::Max(0, $g.Count - [int]$recent[[int]$g.Id]))
        if ($score -gt $bestScore -or ($score -eq $bestScore -and $g.Count -gt $best.Count)) {
            $best = $g
            $bestScore = $score
        }
    }
    return $best
}

function Start-CpuWorker($job, $start, [string]$log, $active) {
    $group = $null
    $worker = $null
    $detail = ''
    try {
        Initialize-CpuGroups
        if ([ComsolCli.CpuGroups]::GetActiveProcessorGroupCount() -eq 1) {
            $label = 'G0 · 单组'
        } else {
            $groups = [ComsolCli.CpuGroups]::Sample()
            $recent = @{}
            foreach ($other in $active) {
                if ($other.status -ne 'running' -or $other.jobDir -eq $job.jobDir -or $null -eq $other.cpuGroup -or
                    -not $other.cpuBoundUtc -or [datetime]::UtcNow -gt ([datetimeoffset]::Parse($other.cpuBoundUtc)).UtcDateTime.AddSeconds(10)) { continue }
                $id = [int]$other.cpuGroup
                $amount = if ($other.cores -gt 0) { $other.cores } else { $groups[$id].Count }
                $recent[$id] += $amount
            }
            $group = Select-CpuGroup $groups $job.cores $recent
            if ($null -eq $group) { $label = '系统调度 · 请求核数超过单组容量' }
            else {
                $worker = [ComsolCli.CpuGroups]::Start($group, $start.FilePath, ($start.ArgumentList -join ' '),
                    $start.WorkingDirectory, $start.RedirectStandardOutput, $start.RedirectStandardError)
                $label = 'G{0} · {1} 逻辑处理器 · 启动前空闲 {2:P0}' -f $group.Id,$group.Count,($group.Idle/$group.Count)
            }
        }
    } catch {
        $detail = $_.Exception.GetBaseException().Message
        $label = '系统调度 · 自动选组失败'
    }
    if (-not $worker) { $worker = Start-Process @start }
    Set-JobProp $job 'cpuPlacement' $label
    $id = if ($group -and -not $detail) { [int]$group.Id }
    Set-JobProp $job 'cpuGroup' $id
    Set-JobProp $job 'cpuBoundUtc' ([datetime]::UtcNow.ToString('o'))
    try { [IO.File]::AppendAllText($log, ("`r`ncpu=" + $label + ' ' + $detail).TrimEnd() + "`r`n") }
    catch { Write-Verbose $_.Exception.Message }
    return $worker
}

function Test-CpuPlacement {
    Initialize-CpuGroups
    $groups = [ComsolCli.CpuGroups]::Sample()
    $selected = Select-CpuGroup $groups 0 @{}
    $maxIdle = ($groups | Measure-Object -Property Idle -Maximum).Maximum
    if ($null -eq $selected -or $selected.Idle -lt $maxIdle) { throw '选中组与实测最大空闲算力不符' }
    $example = @([pscustomobject]@{Id=0;Count=64;Idle=0.0}, [pscustomobject]@{Id=1;Count=24;Idle=0.0},
                 [pscustomobject]@{Id=2;Count=64;Idle=63.9})
    if ((Select-CpuGroup $example 0 @{}).Id -ne 2) { throw '64+24+64 忙闲样例选组失败' }
    Write-Host ('  CPU 自检 ' + $script:CliVersion)
    Write-Host ('  启动前  ' + (($groups | ForEach-Object {
        'G{0}  {1} × 空闲 {2:P1} ≈ {3:N1}' -f $_.Id,$_.Count,($_.Idle/$_.Count),$_.Idle
    }) -join '   |   '))
    Write-Host ('  自动选择  G' + $selected.Id)
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('TEMP_comsol_cpu_' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temp)
    try {
        $shell = Join-Path $PSHOME 'powershell.exe'
        $probe = Join-Path $temp 'TEMP_probe.ps1'
        $probeCode = @(
            'param([string]$Source, [uint16]$Group, [string]$Mask)'
            '$ErrorActionPreference = ''Stop'''
            '[Console]::OutputEncoding = [Text.Encoding]::UTF8'
            'Add-Type -Path $Source'
            'try { [ComsolCli.CpuGroups]::Verify($Group,[uint64]::Parse($Mask)) }'
            'catch { [Console]::Error.WriteLine($_.Exception.GetBaseException().Message); exit 1 }'
        )
        [IO.File]::WriteAllLines($probe,$probeCode)
        $source = Join-Path $PSScriptRoot 'CpuGroups.cs'
        $runner = Join-Path $PSScriptRoot 'Invoke-BatchSolve.ps1'
        # Test every real group, selected one first. One short sleeping process at a time.
        foreach ($g in @($selected) + @($groups | Where-Object Id -ne $selected.Id)) {
            $argsText = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Source "{1}" -Group {2} -Mask {3}' -f $probe,$source,$g.Id,$g.Mask
            $out = Join-Path $temp 'probe.out'
            $err = Join-Path $temp 'probe.err'
            $launch = Join-Path $temp 'launch-solve.txt'
            [IO.File]::WriteAllText($launch, "comsolbatch=$shell`r`nargs=$argsText")
            [IO.File]::Delete((Join-Path $temp 'solve.exit'))
            foreach ($phase in 'solve','export') {
                if ($phase -eq 'solve') {
                    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $runner + '" -LaunchFile "' + $launch + '"'
                    $proc = [ComsolCli.CpuGroups]::Start($g,$shell,$arguments,$temp,$null,$null)
                    $observed = Join-Path $temp 'solve.out'
                } else {
                    $proc = [ComsolCli.CpuGroups]::Start($g,$shell,$argsText,$temp,$out,$err)
                    $observed = $out
                }
                try {
                    if (-not $proc.WaitForExit(30000)) {
                        & taskkill.exe /PID $proc.Id /T /F | Out-Null
                        throw "G$($g.Id) $phase 探针超时"
                    }
                    if ($proc.ExitCode -ne 0 -or ($phase -eq 'solve' -and [IO.File]::ReadAllText((Join-Path $temp 'solve.exit')).Trim() -ne '0') -or
                        [IO.File]::ReadAllText($observed).Trim() -cne ('G' + $g.Id)) {
                        $errorFile = if ($phase -eq 'solve') { Join-Path $temp 'solve.err' } else { $err }
                        $reason = if ([IO.File]::Exists($errorFile)) { [IO.File]::ReadAllText($errorFile).Trim() }
                        throw "G$($g.Id) $phase 探针未确认组号和掩码。$reason"
                    }
                } finally { $proc.Dispose() }
            }
            Write-Host ('  G{0}  求解子进程 ✓  导出进程 ✓' -f $g.Id)
        }
        Write-Host '  PASS  选组、组内掩码和实际运行位置已核对' -ForegroundColor Green
    } finally {
        $target = [IO.Path]::GetFullPath($temp)
        if ([IO.Path]::GetDirectoryName($target) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
            [IO.Path]::GetFileName($target) -match '^TEMP_comsol_cpu_[0-9a-f]{32}$') {
            Remove-Item -LiteralPath $target -Recurse -Force
        }
    }
}
