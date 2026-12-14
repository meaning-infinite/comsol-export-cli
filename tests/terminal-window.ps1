#requires -Version 5.1
# The same renderer used by the interactive window. No visible forms, installs or models.
$ErrorActionPreference='Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'driver/CpuPlacement.ps1')
Add-Type -AssemblyName System.Drawing
Import-CliRuntime -Desktop

$groups = @([ComsolCli.CpuGroup]@{Id=0;Count=64;Idle=63},[ComsolCli.CpuGroup]@{Id=1;Count=24;Idle=22},
            [ComsolCli.CpuGroup]@{Id=2;Count=64;Idle=61})
$ui = [ComsolCli.Terminal]::new('v9.8.7',$groups)
function Lines([int]$cols,[int]$rows) { $ui.Frame($cols,$rows) -replace '\x1b\[[0-9;]+m','' }
try {
    $ui.SetSample($groups)
    $ui.SetCatalog(@('L.mph'),@(),@('配方'))
    foreach ($rows in 12,15,18,21,24,32,50) {
        $view = @(Lines 112 $rows)
        $cpu = @(0..($rows-1) | Where-Object { $view[$_] -match 'CPU 组' })
        $footer = @(0..($rows-1) | Where-Object { $view[$_] -match 'F2 +设置' })
        if ($cpu.Count -ne 1 -or $footer.Count -ne 1 -or $cpu[0] -ne ($rows - 4 - [int]($rows -ge 21)) -or
            ($footer[0] - $cpu[0]) -notin @(2,3)) { throw "CPU is not pinned at $rows rows" }
    }
    Write-Output 'PASS CPU footer pinned at seven heights even with one model'
    $names = @(1..300 | ForEach-Object { "ITO_LN_ITO_20261215_长文件名_反向扫描_波长_$_.mph" })
    $recipes = @(1..300 | ForEach-Object { "配方_$_" })
    $ui.SetCatalog($names,@(),$recipes)
    $first = @(Lines 128 24)
    $tall = @(Lines 128 40)
    foreach ($column in '波长_', '配方_') {
        $growth = @($tall -match $column).Count - @($first -match $column).Count
        if ($growth -ne 16) { throw "List $column did not grow with the viewport" }
    }
    $ui.Key('End',0,$false,$false)
    if (-not ((Lines 128 18) -match '波长_300.mph') -or -not ((Lines 128 18) -match '300/300')) {throw 'Scroll position lost after resize'}
    $ui.Key('Tab',0,$false,$false)
    $ui.Key('W',0,$false,$false)
    foreach ($height in 18,40) {
        $frame = (Lines 128 $height) -join ' '
        if ($frame -notmatch '配方_300' -or $frame -notmatch '波长_300.mph') { throw 'Lost list cursor after resize' }
    }
    Write-Output 'PASS both lists expand by 16 rows and retain focus after resize'
    foreach ($case in @(@(1024,720,96),@(1366,728,120),@(1920,1040,96),@(1920,1040,120),
                       @(1920,1040,144),@(2560,1392,168),@(3840,2080,192))) {
        $size = [ComsolCli.Terminal]::InitialSize([Drawing.Size]::new($case[0],$case[1]))
        $w = $size.Width-20; $h = $size.Height-55
        $grid = [ComsolCli.Terminal+Grid]::new($case[2],$w,$h)
        try {
            $cols = [int][math]::Floor($w/$grid.CellWidth)
            $rows = [int][math]::Floor($h/$grid.CellHeight)
            if ($cols -lt 80 -or $rows -lt 20 -or $size.Width -gt $case[0] -or $size.Height -gt $case[1]) {throw "DPI fit $case"}
            $bitmap = $grid.Snapshot($ui,$cols,$rows)
            try {
                if ($bitmap.Width -gt $w -or $bitmap.Height -gt $h) { throw 'Clipped frame' }
                $view = Lines $cols $rows
                if (-not ($view -match 'COMSOL TUI') -or -not ($view -match 'CPU 组')) {throw 'Missing header or CPU'}
            } finally { $bitmap.Dispose() }
            Write-Output ("PASS {0}x{1} at {2}% = {3} columns x {4} rows, {5}px pitch" -f $case[0],$case[1],($case[2]/0.96),$cols,$rows,$grid.CellHeight)
        } finally { $grid.Dispose() }
    }
} finally { $ui.Dispose() }
