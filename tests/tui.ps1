#requires -Version 5.1
# Headless tests use the same event handler and rows as the Windows console.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$source = [IO.File]::ReadAllText((Join-Path $repo 'driver/CpuGroups.cs')) + [Environment]::NewLine +
    [IO.File]::ReadAllText((Join-Path $repo 'driver/ConsoleUi.cs'))
Add-Type -TypeDefinition $source
function Assert($test, $name) { if (-not $test) { throw $name }; Write-Output "PASS $name" }
function Press([ConsoleKey]$key, [char]$ch=0, [switch]$Shift, [switch]$Ctrl) {
    $ui.Key($key, $ch, $Shift.IsPresent, $Ctrl.IsPresent)
}
function Frame([int]$w=80,[int]$h=24) {
    ($ui.Frame($w,$h) -replace '\x1b\[[0-9;]+m','') -join [Environment]::NewLine
}

$groups = @([ComsolCli.CpuGroup]@{Id=0;Count=16;Idle=8},[ComsolCli.CpuGroup]@{Id=1;Count=8;Idle=1})
$ui = [ComsolCli.Terminal]::new('v9.8.7', $groups)
try {
    $names = @(1..5000 | ForEach-Object { "模型_$_.mph" })
    $ui.SetCatalog($names,@('solved/A.mph'),@('配方一','配方二','配方三'))
    $ui.SetSample($groups)
    $first = Frame
    Assert ($first -match '(?m)^ COMSOL.*v9\.8\.7\r?$' -and $first -match '总占用 63%' -and
        $first -match 'G0 16核 +50%' -and $first -match 'G1 8核 +88%') 'version and weighted CPU levels'
    Press D0 '0'
    Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0) -and (Frame) -match '编号越界') 'out-of-range input cannot submit another model'
    Press Escape
    Press W
    $last = Frame
    Assert ($last -match '5000/5000' -and $last -match '模型_5000.mph' -and $last -notmatch '模型_1.mph') 'first to last and scrolling'
    Press DownArrow
    Press Spacebar
    Press PageDown
    Press Spacebar
    Press Tab
    Press UpArrow
    Assert ((Frame) -match '配方 +3/3') 'recipe list wraps with the same controls'
    Press Spacebar
    Press S
    Press Spacebar
    Press Tab
    Press W
    Press Enter
    $cmd = $ui.Next(100)
    Assert ($cmd.Kind -eq 'Submit' -and ($cmd.Models -join ',') -eq '0,13' -and
        ($cmd.Recipes -join ',') -eq '0,2' -and $cmd.Groups[0] -eq 1) 'space multi-selection, paging and CPU group wrap'
    $ui.Notify('',$true)
    $running = [ComsolCli.UiJob]@{Name='测试';Dir='one';Status='running';Group=0;Stage='求解 1/1'
        Elapsed=93720;Pct=62;Eta=120;At=[datetime]'2026-12-14 23:59';Detail='运行'}
    $ui.SetJobs(@($running))
    $progress = Frame
    Assert ($progress -match '62%' -and $progress -match '1d 2h 2m' -and $progress -match '~2m  @00:01⁺¹' -and
        $progress -match 'v9\.8\.7' -and $progress -match 'G0 +50%' -and $progress -notmatch 'min') 'phase meter, d h m, midnight forecast, CPU and right-aligned version'
    Press K
    $running.Dir = 'two'
    $ui.SetJobs(@($running))
    Press Y
    Assert ($ui.Next(100).JobDir -eq 'one') 'a changed queue cannot redirect a termination'
    $ui.Notify('',$false)
    Press N
    Press M
    Press Tab
    Assert ((Frame) -notmatch '配方' -and (Frame) -match '> CPU 组') 'solve-only skips recipes with Tab'
    Press Enter
    $cmd = $ui.Next(100)
    Assert ($cmd.Mode -eq 1 -and $cmd.Recipes.Count -eq 0) 'solve-only carries no export selection'
    $ui.Notify('',$true)
    Press N
    Press M
    Assert ((Frame) -match 'solved/A.mph') 'saved models first for export only'
    Press D1 '1'
    Press OemComma ','
    Press D3 '3'
    Press Enter
    Press A
    Press Enter -Ctrl
    $cmd = $ui.Next(100)
    Assert ($cmd.Mode -eq 2 -and ($cmd.Models -join ',') -eq '0,2' -and ($cmd.Recipes -join ',') -eq '0,1,2') 'number lists, select all, direct submit'
    $ui.Notify('',$true)
    Press N
    $ui.SetCatalog(@(),@(),@())
    Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0) -and (Frame 47 13) -match '没有可用模型') 'empty list cannot submit at narrow width'
} finally { $ui.Dispose() }

$folder = Join-Path ([IO.Path]::GetTempPath()) ('TEMP_comsol_cache_' + [guid]::NewGuid().ToString('N'))
$file = Join-Path $folder 'cpu-groups.conf'
try {
    [void][IO.Directory]::CreateDirectory($folder)
    [IO.File]::WriteAllLines($file,@(('v1 ' + [Environment]::MachineName),'0 3 0000000000000007'))
    [ComsolCli.CpuGroups]::Configure($file,$false)
    Assert ([ComsolCli.CpuGroups]::Topology()[0].Count -eq 3) 'startup reads machine-specific cached groups'
    [ComsolCli.CpuGroups]::Configure($file,$true)
    $detected = [ComsolCli.CpuGroups]::Topology()
    Assert ([IO.File]::ReadAllLines($file).Length -eq 1+$detected.Length -and
        $detected[0].Count -eq [ComsolCli.CpuGroups]::GetActiveProcessorCount(0)) 'explicit refresh stores detected group topology'
} finally {
    [IO.File]::Delete($file)
    [IO.Directory]::Delete($folder,$false)
}
