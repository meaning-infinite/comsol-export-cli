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
    $ico = Join-Path $repo 'assets/comsol-tui.ico'
    $ui.LoadIcon($ico)
    $iconStream = [IO.File]::Open($ico,'Open','Read','None')
    $iconStream.Dispose()
    foreach ($pixel in 16,20,24,32,40,48,64) {
        $icon = [Drawing.Icon]::new($ico,$pixel,$pixel)
        try { if ($icon.Width -ne $pixel -or $icon.Height -ne $pixel) { throw "No $pixel px taskbar icon" } }
        finally { $icon.Dispose() }
    }
    Write-Output 'PASS small and large taskbar icons load without retaining a file lock'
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
        $size = [Drawing.Size]::new($case[0],$case[1])
        $w = $size.Width; $h = $size.Height
        $grid = [ComsolCli.Terminal+Grid]::new($case[2],$w,$h)
        try {
            $cols = [int][math]::Floor($w/$grid.CellWidth)
            $rows = [int][math]::Floor($h/$grid.CellHeight)
            if ($cols -lt 80 -or $rows -lt 20) {throw "DPI fit $case"}
            $bitmap = $grid.Snapshot($ui,$cols,$rows)
            try {
                if ($bitmap.Width -gt $w -or $bitmap.Height -gt $h) { throw 'Clipped frame' }
                $view = Lines $cols $rows
                if (-not ($view -match 'COMSOL 控制中台') -or -not ($view -match 'CPU 组')) {throw 'Missing header or CPU'}
            } finally { $bitmap.Dispose() }
            Write-Output ("PASS {0}x{1} at {2}% = {3} columns x {4} rows, {5}px pitch" -f $case[0],$case[1],($case[2]/0.96),$cols,$rows,$grid.CellHeight)
        } finally { $grid.Dispose() }
    }
    $grid = [ComsolCli.Terminal+Grid]::new(96,1280,720)
    $bitmap = [Drawing.Bitmap]::new(112*$grid.CellWidth,24*$grid.CellHeight)
    $g = [Drawing.Graphics]::FromImage($bitmap)
    [string[]]$previous = $null
    try {
        $null = $grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        $change = $grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        if (-not $change.IsEmpty) { throw 'Idle frame changed' }
        $groups[1].Idle=0
        $ui.SetSample($groups)
        $change = $grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        if ($change.Height -ne 2*$grid.CellHeight -or $change.Y -ne 19*$grid.CellHeight) { throw "CPU invalidation $change" }
        Write-Output 'PASS idle frame skips drawing and updated CPU sample repaints only two rows'
        foreach ($keyName in 'P','F2','Escape','N','G') {
            $ui.Key($keyName,0,$false,$false)
            if ($keyName -eq 'N') {
                if ($ui.Next(0).Kind -ne 'Refresh') { throw 'Missing workspace request' }
                $ui.Notify('')
            }
            if ($keyName -eq 'G') {
                if ($ui.Next(0).Kind -ne 'ListArchive') { throw 'Missing archive request' }
                $ui.SetArchive(@('first.mph','second.mph'))
            }
            $change = $grid.PaintFrame($ui,$g,112,24,[ref]$previous)
            if ($change.Height -ne $bitmap.Height) { throw "Stale page after $keyName" }
        }
        Write-Output 'PASS page changes repaint the full navigation and body'
        function Invoke-GridClick([int]$column,[int]$row) {
            $type = $ui.GetType()
            $inputEvent = [Activator]::CreateInstance($type.GetNestedType('Input','NonPublic'))
            $inputEvent.Type = 2
            $inputEvent.Repeat = 1
            $inputEvent.MouseX = $column
            $inputEvent.MouseY = $row
            $type.GetMethod('Mouse',[Reflection.BindingFlags]'Instance,NonPublic').Invoke($ui,@($inputEvent))
        }
        Invoke-GridClick 37 1
        if ($ui.ViewingArchive -or $ui.Watching -or $ui.Next(0).Kind -ne 'Refresh') { throw 'Workspace tab missed' }
        $ui.Notify('')
        Invoke-GridClick 37 1
        if ($ui.Next(0).Kind -ne 'Refresh') { throw 'Clicking active workspace did not reload it' }
        $ui.Notify('')
        Invoke-GridClick 56 1
        if (-not $ui.Watching) { throw 'Progress tab missed' }
        $ui.SetJobs(@([ComsolCli.UiJob]@{Dir='test';Status='running';Name='busy';Group=1;Stage='求解';Pct=35}))
        $ui.SetSample($groups)
        $null=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        $groups[1].Idle=24
        $ui.SetSample($groups)
        $change=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        $lines=$previous -replace '\x1b\[[0-9;]+m',''
        if ($change.Height -ne 2*$grid.CellHeight -or -not ($lines -match 'G1 24核 [^%]+ 0%') -or
            -not ($lines -match 'G1 +作业 -- 核')) { throw 'Group-only change leaked into worker load or did not repaint' }
        $viewState=$ui.GetType().GetField('workspace','Instance,NonPublic').GetValue($ui)
        $viewState.sampleTick=[long]0
        $null=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        if (-not (($previous -join '') -match '总占用 --%')) { throw 'Stale group reading still displayed' }
        Write-Output 'PASS progress repaints CPU without input or focus, worker readout stays separate and stale readings expire'
        Invoke-GridClick 75 1
        if (-not $ui.ViewingArchive -or $ui.Next(0).Kind -ne 'ListArchive') { throw 'Archive tab missed' }
        $ui.SetArchive(@('first.mph','second.mph'))
        $null = $grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        Invoke-GridClick 18 6
        $ui.Key('Enter',0,$false,$false)
        $ui.Key('Y',0,$false,$false)
        $cmd = $ui.Next(0)
        if ($cmd.Kind -ne 'Restore' -or $cmd.Models.Count -ne 1 -or $cmd.Models[0] -ne 1) { throw 'Archive click picked the wrong file' }
        $ui.SetArchive(@())
        $ui.Key('N',0,$false,$false)
        if ($ui.Next(0).Kind -ne 'Refresh') { throw 'N did not refresh after leaving archive' }
        $ui.Notify('')
        Write-Output 'PASS all three tab hit targets and archive row selection'
        function Read-GridField([string]$name) { $ui.GetType().GetField($name,'Instance,NonPublic').GetValue($ui) }
        $hostDevice=[ComsolCli.DeviceInfo]@{Id='local';Name='此电脑';Online=$true}
        $left=[ComsolCli.DeviceInfo]@{Id='left';Name='计算甲';Online=$true;Controller=$true;Paired=$true;Version='v3.1.0'}
        $right=[ComsolCli.DeviceInfo]@{Id='right';Name='计算乙';Online=$true;Controller=$true;Paired=$true}
        $ui.SetDevices(@($hostDevice,$left,$right))
        $null=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        $button=(Read-GridField inset)+(Read-GridField deviceButtonX)+1
        Invoke-GridClick $button 1
        $null=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        if (!(Read-GridField deviceMenu)) { throw 'Title did not open device picker' }
        $row=(Read-GridField deviceY)+(Read-GridField deviceStep)
        $col=(Read-GridField inset)+(Read-GridField deviceX)+8
        $ui.SetDevices(@($hostDevice,$right,$left))
        Invoke-GridClick $col $row
        if ($ui.Next(0)) { throw 'Stale pointer target after reordering' }
        $null=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        $change=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        if (!$change.IsEmpty) { throw 'Idle picker repainted' }
        $left.Version='v3.2.0'
        $ui.SetDevices(@($hostDevice,$right,$left))
        $change=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        if ($change.IsEmpty -or ($previous -join '') -notmatch 'v3\.2\.0' -or ($previous -join '') -notmatch '版本未知') {
            throw 'Changing only a peer version did not repaint live and unknown versions'
        }
        Invoke-GridClick $col $row
        $cmd=$ui.Next(0)
        if ($cmd.Kind -ne 'Switch' -or $cmd.DeviceId -ne 'right') { throw 'Pointer selected the wrong device' }
        $null=$ui.SwitchDevice($cmd.DeviceId)
        $ui.SetCatalog(@('right.mph'),@(),@('测试'))
        $ui.SetFileTransfer($true)
        $ui.Key('F2',0,$false,$false)
        $null=$grid.PaintFrame($ui,$g,112,24,[ref]$previous)
        $col=(Read-GridField inset)+(Read-GridField settingsX)+(Read-GridField settingsSide)+6
        Invoke-GridClick $col ((Read-GridField settingY)+7*(Read-GridField settingStep))
        $cmd=$ui.Next(0)
        if ($cmd.Kind -ne 'ReceiveFile' -or $cmd.DeviceId -ne 'right') { throw 'Transfer row missed its target' }
        $ui.Notify('')
        $null=$ui.SwitchDevice('local')
        $ui.Key('D',0,$false,$true)
        $ui.GetType().GetField('windowHint','Instance,NonPublic').SetValue($ui,'还原')
        foreach($size in @(@(42,12),@(64,15),@(78,18),@(112,24))) {
            $shot=$grid.Snapshot($ui,$size[0],$size[1])
            $shot.Dispose()
        }
        $ui.Key('Escape',0,$false,$false)
        Write-Output 'PASS device pointer targets, stale rows, idle and compact layouts, manual transfers'
    } finally { $g.Dispose(); $bitmap.Dispose(); $grid.Dispose() }
    if ([Environment]::UserInteractive) {
        # Construct the real form without showing it or switching focus on the desktop.
        Add-Type -AssemblyName System.Windows.Forms
        $screen = [Windows.Forms.Screen]::PrimaryScreen
        $type = $ui.GetType().GetNestedType('Window','NonPublic')
        $form = [Activator]::CreateInstance($type,@($ui,$screen))
        try {
            $form.Render()
            $key = $type.GetMethod('OnKeyDown',[Reflection.BindingFlags]'Instance,NonPublic')
            $custom = $type.GetField('appIcon','Instance,NonPublic').GetValue($form)
            if (-not $custom -or $form.Icon.Handle -ne $custom.Handle -or -not $form.ShowInTaskbar) {
                throw 'The taskbar window must use the app icon'
            }
            Write-Output 'PASS taskbar window uses the custom icon'
            $f11 = [Windows.Forms.Keys]::F11
            $hint = $ui.GetType().GetField('windowHint','Instance,NonPublic')
            for ($step = 0; $step -lt 3; $step++) {
                if ($step) { $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new($f11))) }
                if ($form.FormBorderStyle -ne 'Sizable' -or -not $form.ControlBox) { throw 'Native window controls missing' }
                if ($step -ne 1) {
                    if ($form.WindowState -ne 'Maximized' -or $hint.GetValue($ui) -ne '还原') { throw 'Expected native maximize' }
                } elseif ($form.WindowState -ne 'Normal' -or $form.Width -ge $screen.WorkingArea.Width -or
                          $form.Height -ge $screen.WorkingArea.Height -or $hint.GetValue($ui) -ne '最大化') {
                    throw 'F11 did not restore the window'
                }
            }
            $form.WindowState = 'Normal'
            $form.Render()
            if ($hint.GetValue($ui) -ne '最大化') { throw 'Restore via title bar left stale F11 hint' }
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new($f11)))
            if ($form.WindowState -ne 'Maximized') { throw 'F11 ignored native window state' }
            if ($ui.Next(0)) { throw 'F11 must never send a job command' }
            Write-Output 'PASS native maximize, F11 restore, title bar state and keyboard hints'
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::D -bor [Windows.Forms.Keys]::Control)))
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::R)))
            $editor=$type.GetField('editor','Instance,NonPublic').GetValue($form)
            $editor.Text='实验'+[char]10+'室'
            if ($editor.Text -match '[\r\n]') { throw 'Control character allowed in desktop editor' }
            $editor.Text='甲'*25
            if ($editor.Text.Length -gt 24) { throw 'Overlong name retained' }
            $editor.Text='中文输入 A'
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::Return)))
            $cmd=$ui.Next(0)
            if ($cmd.Kind -ne 'Rename' -or $cmd.Name -ne '中文输入 A' -or $cmd.DeviceId -ne 'local') { throw 'Desktop editor lost Chinese text' }
            $ui.Notify('')
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::Escape)))
            Write-Output 'PASS native text control accepts Chinese input and rejects control characters and overlong names'
            $enter = [Windows.Forms.Keys]::Return
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new($enter -bor [Windows.Forms.Keys]::Control)))
            $request = $ui.Next(0)
            if ($request.Kind -ne 'Submit' -or -not $request.StayOnCreate) { throw 'Control key lost by the Windows form' }
            $ui.Submitted('a',$true,1)
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new($enter)))
            if ($ui.Next(0) -or $ui.Watching) { throw 'Duplicate Windows form submit' }
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::Space)))
            $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new($enter)))
            $request = $ui.Next(0)
            if ($request.Kind -ne 'Submit' -or $request.StayOnCreate) { throw 'Enter did not submit' }
            if ($ui.CanInstall()) { throw 'Installation interrupted an outstanding submission' }
            $ui.Submitted('b',$false,1)
            Write-Output 'PASS Windows Ctrl+Enter, repeat protection and Enter'
            $ui.SetLink(11,'已连接','空闲',@(),@(),-1,$true,'ready')
            $closing=$type.GetMethod('OnFormClosing',[Reflection.BindingFlags]'Instance,NonPublic')
            foreach ($phase in 'restore','install') {
                if ($phase -eq 'restore') { $ui.BeginDeviceRestore() }
                elseif (!$ui.ReserveInstall()) { throw 'Idle connected UI failed update reservation' }
                $eventArgs=[Windows.Forms.FormClosingEventArgs]::new([Windows.Forms.CloseReason]::UserClosing,$false)
                $closing.Invoke($form,@($eventArgs))
                $key.Invoke($form,@([Windows.Forms.KeyEventArgs]::new([Windows.Forms.Keys]::F3)))
                Invoke-GridClick 56 1
                if (!$eventArgs.Cancel -or $ui.Next(0)) { throw "Desktop lock failed during $phase" }
                if ($phase -eq 'restore') { $null=$ui.RestoreDevice('local') }
            }
            Write-Output 'PASS desktop close and interaction guards during target restore and installation'
        } finally { $form.Dispose() }
    }
} finally { $ui.Dispose() }
