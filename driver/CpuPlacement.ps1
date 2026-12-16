#requires -Version 5.1
function Import-CliRuntime([switch]$Desktop) {
    if ('ComsolCli.CpuGroups' -as [type]) { return }
    $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'CpuGroups.cs')) + [Environment]::NewLine +
        [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'ConsoleUi.cs')) + [Environment]::NewLine +
        [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'PerformanceLog.cs'))
    $refs = @('System.dll','System.Core.dll')
    if ($Desktop) {
        foreach ($file in 'TerminalTheme.cs','TerminalWindow.cs') {
            $source += [Environment]::NewLine + [IO.File]::ReadAllText((Join-Path $PSScriptRoot $file))
        }
        $refs += 'System.Drawing.dll','System.Windows.Forms.dll'
    }
    # Compile once per source revision. Loading the bytes leaves the cache file unlocked.
    if ($StateDir -and $PSVersionTable.PSEdition -eq 'Desktop') {
        $hash = [Security.Cryptography.SHA256]::Create()
        try { $key = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($source))).Replace('-','') }
        finally { $hash.Dispose() }
        $cache = Join-Path $StateDir 'runtime'
        $file = Join-Path $cache ($key + '.dll')
        try {
            if ([IO.File]::Exists($file)) {
                [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($file))
                if ('ComsolCli.Terminal' -as [type]) { return }
            }
        } catch { Write-Verbose $_.Exception.Message }
        $temp = Join-Path $cache ('TEMP_' + [guid]::NewGuid().ToString('N') + '.dll')
        try {
            [void][IO.Directory]::CreateDirectory($cache)
            $options = [CodeDom.Compiler.CompilerParameters]::new()
            $options.OutputAssembly = $temp
            $options.CompilerOptions = '/optimize+'
            $options.ReferencedAssemblies.AddRange([string[]]$refs)
            $compiler = [Microsoft.CSharp.CSharpCodeProvider]::new()
            try { $build = $compiler.CompileAssemblyFromSource($options, [string[]]@($source)) }
            finally { $compiler.Dispose() }
            if ($build.Errors.HasErrors) { throw ($build.Errors -join [Environment]::NewLine) }
            [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($temp))
            try {
                if ([IO.File]::Exists($file)) { [IO.File]::Replace($temp,$file,[Management.Automation.Language.NullString]::Value) }
                else { [IO.File]::Move($temp,$file) }
            } catch [IO.IOException] { Write-Verbose $_.Exception.Message }
            return
        } catch { Write-Verbose $_.Exception.Message }
        finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    }
    if ($Desktop) { Add-Type -TypeDefinition $source -ReferencedAssemblies $refs }
    else { Add-Type -TypeDefinition $source }
}

function Initialize-CpuGroups([switch]$Refresh) {
    Import-CliRuntime
    if ($StateDir -and ($Refresh -or -not $script:CpuConfigured)) {
        [ComsolCli.CpuGroups]::Configure((Join-Path $StateDir 'cpu-groups.conf'),[bool]$Refresh)
        $script:CpuConfigured = $true
    }
}

function Get-CpuBudget {
    try {
        Initialize-CpuGroups
        return [int](([ComsolCli.CpuGroups]::Topology() | Measure-Object Count -Sum).Sum)
    } catch { Write-Verbose $_.Exception.Message }
    return [Environment]::ProcessorCount
}

function Select-CpuGroup($groups, [int]$cores, $recent) {
    $choices = @(foreach ($g in $groups) {
        if ($g.Count -lt $cores) { continue }
        $remaining = [math]::Max(0, $g.Count - [int]$recent[[int]$g.Id])
        $free = [math]::Min($g.Idle, $remaining)
        [pscustomobject]@{ Group=$g; Size=$g.Count; Free=$free; Rate=$free / $g.Count; Remaining=$remaining; Id=$g.Id }
    })
    if (-not $choices.Count) { return }
    $largest = ($choices | Measure-Object Size -Maximum).Maximum
    $largeIdle = @($choices | Where-Object { $_.Size -eq $largest -and $_.Rate -gt 0.20 })
    $smallIdle = @($choices | Where-Object { $_.Size -lt $largest -and $_.Rate -gt 0.20 })
    if ($largeIdle.Count) { $choices = $largeIdle }
    elseif ($smallIdle.Count) { $choices = $smallIdle }
    else {
        $choices = @($choices | Where-Object { $_.Size -eq $largest })
        if (-not $choices.Count) { return }
    }
    # A fully reserved group is a last resort until its new worker shows up in the usage sample.
    $available = @($choices | Where-Object { $_.Remaining -gt 0 })
    if ($available.Count) { $choices = $available }
    $byFree = @{Expression='Free';Descending=$true}
    $bySize = @{Expression='Size';Descending=$true}
    $best = $choices | Sort-Object $byFree,$bySize,Id | Select-Object -First 1
    # Compare to one fixed reference, so enumerating groups in a different order cannot change the winner.
    $near = $choices | Where-Object { $_.Size -ge $best.Size -and $_.Rate + 0.05 + 1e-12 -ge $best.Rate }
    return ($near | Sort-Object $bySize,$byFree,Id | Select-Object -First 1).Group
}

function Get-CpuReservations($groups, $active, [string]$exclude) {
    $reserved = @{}
    $sizes = @{}
    foreach ($g in $groups) { $sizes[[int]$g.Id] = $g.Count }
    foreach ($other in $active) {
        if ($other.status -notin @('pending','running') -or ($exclude -and $other.jobDir -eq $exclude)) { continue }
        $id = $other.cpuGroup
        if ($null -eq $id) { $id = $other.requestedCpuGroup }
        if ($null -eq $id) { continue }
        $id = [int]$id
        if (-not $sizes.ContainsKey($id)) { continue }
        $amount = if ($other.cores -gt 0) { $other.cores } else { $sizes[$id] }
        $reserved[$id] += $amount
    }
    return $reserved
}

function Get-InitialCpuAssignments($groups, [int]$cores, [int]$count, $active = @()) {
    $largest = ($groups | Measure-Object Count -Maximum).Maximum
    $eligible = @($groups | Where-Object { $_.Count -ge $cores -and ($_.Idle / $_.Count) -gt 0.20 })
    if (-not $eligible.Count) {
        # All groups are busy: use the largest groups on this machine.
        $eligible = @($groups | Where-Object { $_.Count -ge [math]::Max([int]$largest,$cores) })
    }
    if (-not $eligible.Count) { throw '没有能容纳请求核数的 CPU 组。' }
    # Loading a large model can take minutes with little CPU use. Prefer groups
    # without a pending/running worker even when the sample still looks idle.
    $reserved = Get-CpuReservations $groups $active
    # Give each available group one worker before sharing the larger groups.
    $ranked = @($eligible | Sort-Object @{Expression='Count';Descending=$true},@{Expression='Idle';Descending=$true},Id)
    for ($i = 0; $i -lt $count; $i++) {
        $bestLoad = [double]::PositiveInfinity
        foreach ($g in $ranked) {
            $load = [double]$reserved[[int]$g.Id] / $g.Count
            if ($load -lt $bestLoad) { $best = $g; $bestLoad = $load }
        }
        $id = [int]$best.Id
        $reserved[$id] += $(if ($cores) { $cores } else { $best.Count })
        $id
    }
}

function Read-RequestedCpuGroup([int]$cores, [string]$title = '选择本批作业的处理器组（选定即启动）') {
    Initialize-CpuGroups
    $hasLoad = $true
    try { $topology = [ComsolCli.CpuGroups]::Sample() }
    catch { $hasLoad = $false; $topology = [ComsolCli.CpuGroups]::Topology() }
    $groups = @($topology | Where-Object { $_.Count -ge $cores })
    if (-not $groups.Count) {
        Write-Host ('  没有处理器组能容纳请求的 {0} 核。' -f $cores) -ForegroundColor Yellow
        return
    }
    $items = @($groups | ForEach-Object {
        $label = 'G{0} · {1} 逻辑处理器' -f $_.Id,$_.Count
        if ($hasLoad) { $label += ' · 空闲 {0:P0}' -f ($_.Idle / $_.Count) }
        $label
    }) + '取消本次作业'
    $pick = Read-Menu $title $items $items.Count -Quiet
    if ($pick -gt 0 -and $pick -le $groups.Count) { return [int]$groups[$pick - 1].Id }
}

function Start-CpuWorker($job, $start, [string]$log, $active) {
    $group = $null
    $worker = $null
    $detail = ''
    try {
        Initialize-CpuGroups
        if ($null -ne $job.requestedCpuGroup) {
            $group = [ComsolCli.CpuGroups]::Topology() | Where-Object { $_.Id -eq $job.requestedCpuGroup }
            if ($null -eq $group) { throw '该组在当前电脑上不可用' }
            if ($group.Count -lt $job.cores) { throw ('该组不足 {0} 核' -f $job.cores) }
            $source = if ($job.cpuMode -in @('initial-auto','batch-auto','stagger-auto')) { '自动指定' } else { '手动指定' }
            $label = 'G{0} · {1} · {2} 逻辑处理器' -f $group.Id,$source,$group.Count
        } elseif ([ComsolCli.CpuGroups]::Topology().Length -eq 1) {
            $label = 'G0 · 单组'
        } else {
            $groups = [ComsolCli.CpuGroups]::Sample()
            $recent = Get-CpuReservations $groups $active $job.jobDir
            $group = Select-CpuGroup $groups $job.cores $recent
            if ($null -eq $group) {
                if ($job.cpuMode -eq 'stagger-auto') { throw '没有符合规则的 CPU 组可供下一个作业使用' }
                $label = '系统调度 · 请求核数超过单组容量'
            }
            else {
                $label = 'G{0} · {1} 逻辑处理器 · 启动前空闲 {2:P0}' -f $group.Id,$group.Count,($group.Idle/$group.Count)
            }
        }
        if ($null -ne $group) {
            $worker = [ComsolCli.CpuGroups]::Start($group, $start.FilePath, ($start.ArgumentList -join ' '),
                $start.WorkingDirectory, $start.RedirectStandardOutput, $start.RedirectStandardError)
        }
    } catch {
        $detail = $_.Exception.GetBaseException().Message
        if ($null -ne $job.requestedCpuGroup -or $job.cpuMode -eq 'stagger-auto') {
            Set-JobProp $job 'cpuPlacement' $null
            Set-JobProp $job 'cpuGroup' $null
            $message = if ($null -ne $job.requestedCpuGroup) {
                '无法在指定的 G{0} 启动：{1}' -f $job.requestedCpuGroup,$detail
            } else { $detail }
            Set-JobProp $job 'cpuPlacementError' $message
            throw $message
        }
        $label = '系统调度 · 自动选组失败'
    }
    if (-not $worker) { $worker = Start-Process @start }
    if ($job.cpuMode -eq 'stagger-auto' -and $group -and -not $detail) {
        Set-JobProp $job 'requestedCpuGroup' ([int]$group.Id)
    }
    Set-JobProp $job 'cpuPlacement' $label
    $id = if ($group -and -not $detail) { [int]$group.Id }
    Set-JobProp $job 'cpuGroup' $id
    Set-JobProp $job 'cpuBoundUtc' ([datetime]::UtcNow.ToString('o'))
    try {
        $lines = @('', ('cpu=' + $label + ' ' + $detail).TrimEnd(), ('workerStartUtc=' + $job.cpuBoundUtc))
        if ($job.created) { $lines += 'submitted=' + $job.created }
        [IO.File]::AppendAllLines($log, [string[]]$lines)
    }
    catch { Write-Verbose $_.Exception.Message }
    return $worker
}

function New-CpuProbeExecutable([string]$dir) {
    # Compile once outside the selected group. Each worker only starts a small verifier.
    $entry = @"
public static class CpuProbeMain {
    public static int Main(string[] args) {
        try {
            Console.WriteLine(ComsolCli.CpuGroups.Verify(UInt16.Parse(args[0]), UInt64.Parse(args[1])));
            return 0;
        } catch (Exception error) {
            Console.Error.WriteLine(error.GetBaseException().Message);
            return 1;
        }
    }
}
"@
    $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'CpuGroups.cs'))
    $options = [CodeDom.Compiler.CompilerParameters]::new()
    $options.GenerateExecutable = $true
    $options.OutputAssembly = Join-Path $dir 'TEMP_cpu_probe.exe'
    $options.CompilerOptions = '/platform:x64 /optimize+'
    [void]$options.ReferencedAssemblies.Add('System.dll')
    $compiler = [Microsoft.CSharp.CSharpCodeProvider]::new()
    try {
        $result = $compiler.CompileAssemblyFromSource($options,[string[]]@($source + [Environment]::NewLine + $entry))
        if ($result.Errors.HasErrors) { throw ($result.Errors -join [Environment]::NewLine) }
        return $options.OutputAssembly
    } finally { $compiler.Dispose() }
}

function Invoke-CpuProbeRound($checks, [string]$probe, [string]$temp, [int]$attempt, [int]$timeoutMs) {
    $shell = Join-Path $PSHOME 'powershell.exe'
    $runner = Join-Path $PSScriptRoot 'Invoke-BatchSolve.ps1'
    $running = @()
    try {
        foreach ($check in $checks) {
            $g = $check.Group
            $check.Status = '失败'
            $check.Detail = ''
            $dir = Join-Path $temp ('G{0}_{1}_{2}' -f $g.Id,$check.Phase,$attempt)
            try {
                [void][IO.Directory]::CreateDirectory($dir)
                $argsText = '{0} {1}' -f $g.Id,$g.Mask
                if ($check.Phase -eq 'solve') {
                    $launch = Join-Path $dir 'launch-solve.txt'
                    [IO.File]::WriteAllLines($launch,[string[]]@(('comsolbatch=' + $probe), ('args=' + $argsText)))
                    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -LaunchFile "{1}"' -f $runner,$launch
                    $run = [ComsolCli.CpuGroups]::StartProbe($g,$shell,$arguments,$dir,$null,$null)
                } else {
                    $run = [ComsolCli.CpuGroups]::StartProbe($g,$probe,$argsText,$dir,(Join-Path $dir 'export.out'),(Join-Path $dir 'export.err'))
                }
                $running += [pscustomobject]@{ Check=$check; Dir=$dir; Run=$run; Timer=[Diagnostics.Stopwatch]::StartNew() }
            } catch { $check.Detail = $_.Exception.GetBaseException().Message }
        }
        # All workers are running already. A slow group does not delay starting the next one.
        foreach ($item in $running) {
            $check = $item.Check
            $phase = $check.Phase
            try {
                $remaining = [int][math]::Max(0L, [long]$timeoutMs - $item.Timer.ElapsedMilliseconds)
                if (-not $item.Run.Worker.WaitForExit($remaining)) {
                    $check.Status = '超时'
                    $check.Detail = ('{0:g} 秒' -f ($timeoutMs / 1000.0))
                    continue
                }
                $exitCode = $item.Run.Worker.ExitCode
                if ($exitCode -eq 0 -and $phase -eq 'solve') {
                    $exitCode = [int]::Parse([IO.File]::ReadAllText((Join-Path $item.Dir 'solve.exit')).Trim())
                }
                if ($exitCode -ne 0) {
                    $log = Join-Path $item.Dir ($phase + '.err')
                    $monitor = Join-Path $item.Dir 'solve.monitor-error'
                    if ($phase -eq 'solve' -and [IO.File]::Exists($monitor)) { $log = $monitor }
                    $message = if ([IO.File]::Exists($log)) { [IO.File]::ReadAllText($log).Trim() }
                    throw ('退出码 {0} {1}' -f $exitCode,$message).Trim()
                }
                $observed = [IO.File]::ReadAllText((Join-Path $item.Dir ($phase + '.out'))).Trim()
                if ($observed -cne ('G' + $check.Group.Id)) { throw ('探针回报组号不符 [' + $observed + ']') }
                $check.Status = '✓'
            } catch { $check.Detail = $_.Exception.GetBaseException().Message }
        }
    } finally {
        foreach ($item in $running) { $item.Run.Dispose() }
    }
}

function Test-CpuPlacement {
    Write-Host ('  CPU 自检 ' + $script:CliVersion)
    Initialize-CpuGroups -Refresh
    $groups = [ComsolCli.CpuGroups]::Sample()
    $selected = Select-CpuGroup $groups 0 @{}
    Write-Host ('  启动前  ' + (($groups | ForEach-Object {
        'G{0}  {1} × 空闲 {2:P1} ≈ {3:N1}' -f $_.Id,$_.Count,($_.Idle/$_.Count),$_.Idle
    }) -join '   |   '))
    Write-Host ('  自动选择  G' + $selected.Id)
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('TEMP_comsol_cpu_' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temp)
    try {
        $probe = New-CpuProbeExecutable $temp
        $checks = @(foreach ($g in $groups) {
            foreach ($phase in 'solve','export') { [pscustomobject]@{ Group=$g; Phase=$phase; Status=''; Detail='' } }
        })
        Write-Host ('  正在核对 {0} 组的求解和导出进程…' -f $groups.Count)
        Invoke-CpuProbeRound $checks $probe $temp 1 15000
        $delayed = @($checks | Where-Object Status -eq '超时')
        if ($delayed.Count) {
            $names = ($delayed | ForEach-Object { 'G{0}/{1}' -f $_.Group.Id,$_.Phase }) -join '、'
            Write-Host ('  重试 ' + $names + '（最多 30 秒）')
            Invoke-CpuProbeRound $delayed $probe $temp 2 30000
        }
        foreach ($g in $groups) {
            $pair = @($checks | Where-Object { $_.Group.Id -eq $g.Id })
            Write-Host ('  G{0}  求解子进程 {1}  导出进程 {2}' -f $g.Id,$pair[0].Status,$pair[1].Status)
        }
        $failed = @($checks | Where-Object Status -ne '✓')
        foreach ($check in $failed) { Write-Host ('  G{0}/{1}  {2}' -f $check.Group.Id,$check.Phase,$check.Detail) }
        if ($failed.Count) { throw ('{0}/{1} 项未通过' -f $failed.Count,$checks.Count) }
        Write-Host '  PASS  选组、组内掩码和实际运行位置已核对' -ForegroundColor Green
    } finally {
        $target = [IO.Path]::GetFullPath($temp)
        if ([IO.Path]::GetDirectoryName($target) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
            [IO.Path]::GetFileName($target) -match '^TEMP_comsol_cpu_[0-9a-f]{32}$') {
            for ($i = 0; $i -lt 6; $i++) {
                try { [IO.Directory]::Delete($target,$true); break }
                catch {
                    if ($i -eq 5) { Write-Warning ('临时探针目录仍被占用 ' + $target); break }
                    Start-Sleep -Milliseconds 200
                }
            }
        }
    }
}
