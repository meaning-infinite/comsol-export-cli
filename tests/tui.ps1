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
    if ($key -eq 'N') {
        if ($ui.Next(0).Kind -ne 'Refresh') { throw 'Workspace shortcut must request a refresh' }
        $ui.Notify('')
    }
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
    Assert ($first -match 'COMSOL 控制中台' -and $first -match '(?m)v9\.8\.7\r?$' -and $first -match '总占用 63%' -and
        $first -match 'G0 16核 .*50%' -and $first -match 'G1 8核 .*88%') 'raised title, version and weighted CPU levels'
    Assert ($first -match 'N +工作区 +P +作业进度 +G +模型归档' -and (Frame 42 12) -match 'N +工作区 +P +进度 +G +归档') 'three tabs with compact labels in narrow consoles'
    Press F2
    Press F3
    Assert ($ui.Next(0).Kind -eq 'Add') 'F3 adds a device from settings'
    $ui.Notify('')
    $ui.SetLink(12,'联机','核对清单',@('拒绝接收','选择接收目录'),@('结果.csv'),-1,$true)
    Assert ((Frame 42 12) -match '结果.csv' -and !$ui.ReserveInstall()) 'narrow transfer preview and defer updates'
    Press Tab
    Press Enter
    $decision=$ui.Next(0)
    Assert ($decision.Kind -eq 'Link' -and $decision.Mode -eq 12 -and $decision.Groups[0] -eq 1) 'confirm only the displayed request'
    $ui.Notify('')
    $ui.SetLink(13,'联机','已断开',@(),@(),-1,$false)
    Press Escape
    Assert ((Frame) -match '自动更新') 'return to settings'
    Press Escape
    Press G
    Assert ($ui.Next(0).Kind -eq 'ListArchive') 'load archived files only on demand'
    $ui.SetArchive(@('old.mph','two.mph','three.mph'))
    Press End; Press Spacebar; Press Home; Press Spacebar; Press Enter
    Assert ((Frame) -match '恢复 2 项到工作区' -and -not $ui.Next(0)) 'restoration requires confirmation'
    Press Y
    $restore = $ui.Next(0)
    Assert ($restore.Kind -eq 'Restore' -and ($restore.Models -join ',') -eq '0,2') 'restore only the selected entries'
    $ui.SetArchive(@())
    Press Enter
    Assert ((Frame) -match '暂无' -and -not $ui.Next(0)) 'empty archive cannot submit a job or restore'
    Press F5
    Assert ($ui.Next(0).Kind -eq 'ListArchive') 'F5 targets the archive page'
    $ui.SetArchive(@())
    Press Escape
    Assert ((Frame) -match '模型_1.mph') 'archive escape returns to the workspace'
    Press P
    $ui.SetJobs(@(),1234,1222)
    Assert ((Frame) -match '本窗口暂无作业' -and (Frame) -match '累计提交 1234' -and (Frame) -match '历史 1222') 'empty session still reports shared counts'
    Press N
    $paint = $ui.Frame(80,24) -join ''
    Assert ($paint.Contains('48;2;29;44;67m') -and $paint.Contains('48;2;27;65;64m') -and
        $paint.Contains('48;2;21;43;48m')) 'section, cursor and selected item have distinct backgrounds'
    $pageRows = [regex]::Matches($first,'模型_\d+\.mph').Count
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
    Assert ($cmd.Kind -eq 'Submit' -and ($cmd.Models -join ',') -eq ("0," + $pageRows) -and
        ($cmd.Recipes -join ',') -eq '0,2' -and $cmd.Groups[0] -eq 1) 'space multi-selection, paging and CPU group wrap'
    $ui.Submitted('one')
    $running = [ComsolCli.UiJob]@{Name='测试';Dir='one';Status='running';Group=0;Stage='求解 1/1'
        Elapsed=93720;Pct=62;Eta=120;At=[datetime]'2026-12-14 23:59';Detail='运行'}
    $done = @(1..32 | ForEach-Object {
        [ComsolCli.UiJob]@{Name="已完成_$_"; Dir="done$_"; Status='done'; Stage='求解完成'; Pct=100; Elapsed=123; Detail="solved/$_.mph"}
    })
    $pending = [ComsolCli.UiJob]@{Name='等待模型'; Dir='ready'; Status='pending'; Stage='排队'}
    $all = @($running,$pending)+$done
    $ui.SetJobs($all)
    $progress = Frame
    Assert ($progress -match '运行 1 +排队 1 +完成 32' -and $progress -match '等待模型' -and
        $progress -match '已完成_1 ' -and $progress -notmatch '最近记录|100%|Del ' -and
        $progress -match 'K +终止') 'mixed jobs keep the order of the snapshot, completed jobs have no progress bar'
    Assert ($progress -match '62%' -and $progress -match '1d 2h 2m' -and $progress -match '~2m  @00:01⁺¹' -and
        $progress -match 'v9\.8\.7' -and $progress -match 'G0 +作业 -- 核' -and $progress -match '采样 \d\d:\d\d:\d\d' -and
        $progress -notmatch 'min') 'phase meter, midnight forecast and sample time without attributing the entire group to the job'
    $running.RoughEta = $true
    $ui.SetJobs($all)
    Assert ((Frame 42 12) -match '粗估 2m  @00:01⁺¹') 'a rough estimate and its end time fit a narrow running card'
    $running.RoughEta = $false
    Press Delete
    Press S
    Press Delete
    Press K
    Press Y
    Assert ((Frame) -match '› 排队 +等待模型' -and (Frame) -match '1 +排队 1 +完成 32' -and $null -eq $ui.Next(0)) 'Delete ignores live and pending jobs, K ignores pending jobs'
    Press H
    Assert ($ui.Next(0).Kind -eq 'History') 'history is read only on demand'
    $ui.SetHistory($done)
    Press End; Press Delete; Press K; Press Y
    Assert ((Frame) -match '历史记录 +32/32' -and (Frame) -match '已完成_32 ' -and $null -eq $ui.Next(0)) 'history scrolls and cannot dismiss or terminate jobs'
    Press H
    Assert ((Frame) -match '› 排队 +等待模型') 'leaving history restores the focused job'
    Press F2
    Assert ((Frame) -match '自动检测在线更新' -and (Frame) -match '自动检测离线更新') 'F2 exposes update preferences'
    Press Enter
    Assert ($ui.Next(0).Kind -eq 'Check') 'manual check is the default action'
    $ui.Notify('')
    Press W; Press Spacebar
    $archive = $ui.Next(0)
    Assert ($archive.Kind -eq 'Toggle' -and $archive.Mode -eq 4 -and (Frame) -match '自动归档已求解完成的模型 +关') 'archive defaults to off'
    $ui.SetUpdates($false,$true,$true,'未检测','','',$false,$false,$false,$true)
    $ui.Notify('')
    Assert ((Frame) -match '自动归档已求解完成的模型 +开') 'archive preference is visible'
    Press W; Press Spacebar
    $route = $ui.Next(0)
    Assert ($route.Kind -eq 'Toggle' -and $route.Mode -eq 3 -and (Frame) -match 'GitHub 直连') 'mirror preference occupies a separate settings row'
    $ui.SetUpdates($false,$true,$true,'未检测','','',$false,$false,$true)
    $ui.Notify('')
    Assert ((Frame) -match '镜像优先') 'settings report the selected download route'
    Press W; Press Spacebar
    $toggle = $ui.Next(0)
    Assert ($toggle.Kind -eq 'Toggle' -and $toggle.Mode -eq 2) 'toggle offline checks by keyboard'
    $ui.Notify('')
    Press Escape
    $ui.SetUpdates($false,$true,$true,'已跳过','10.20.30','离线包',$false,$false)
    Assert ((Frame) -match 'F2 更新 v10.20.30') 'available update is visible on the progress page'
    Press F2; Press Enter
    Assert ($ui.Next(0).Kind -eq 'Install') 'F2 with an available update focuses install'
    $ui.Notify('')
    $ui.SetUpdates($false,$true,$true,'已跳过','10.20.30','更新中',$true,$true)
    Press Q; Press Enter
    Assert ($null -eq $ui.Next(0)) 'installation excludes duplicate requests and premature quit'
    $ui.SetUpdates($false,$true,$true,'未检测','','',$false,$false)
    Press Escape
    Assert ((Frame 90 40) -notmatch '发送文件到计算端') 'temporary file transfer entries stay hidden until enabled'
    Press F2
    $ui.SetFileTransfer($true)
    Assert ((Frame 90 40) -match '发送文件到计算端' -and (Frame 90 40) -match '接收计算端文件') 'two manual file transfer entries appear in settings'
    Press Down
    Press Enter
    $send=$ui.Next(0)
    Assert ($send -and $send.Kind -eq 'SendFile') 'send-file settings row emits a manual command'
    $ui.Notify('')
    Press Down
    Press Enter
    $receive=$ui.Next(0)
    Assert ($receive -and $receive.Kind -eq 'ReceiveFile') 'receive-file settings row emits a manual command'
    $ui.Notify('')
    Press Down
    Press Enter
    $wrapToggle=$ui.Next(0)
    Assert ($wrapToggle -and $wrapToggle.Kind -eq 'Toggle' -and $wrapToggle.Mode -eq 0) 'settings navigation skips hidden install and wraps through transfer rows'
    $ui.Notify('')
    Press Up
    $ui.SetFileTransfer($false)
    Assert ((Frame 90 40) -notmatch '发送文件到计算端' -and (Frame 90 40) -match '› .*立即检查') 'hiding transfer rows moves focus to the last visible entry'
    Press Enter
    $check=$ui.Next(0)
    Assert ($check -and $check.Kind -eq 'Check') 'hidden transfer focus cannot leave a stale command'
    $ui.Notify('')
    Press Escape
    Press S
    Press K
    Press Y
    Assert ((Frame) -match 'Del +移除' -and (Frame) -notmatch 'K +终止' -and $null -eq $ui.Next(0)) 'a completed row only offers local removal'
    Press Delete
    $ui.SetJobs($all)
    Press N; Press P
    Assert ((Frame) -notmatch '已完成_1 |最近记录' -and (Frame) -match '› 求解完成 +已完成_2 ' -and
        (Frame) -match '完成 31' -and $null -eq $ui.Next(0)) 'removal survives a refresh and page changes without a command'
    Press U
    Assert ((Frame) -match '› 求解完成 +已完成_1 ' -and (Frame) -match 'solved/1.mph') 'undo restores a dismissed row at the original position'
    Press End
    Assert ((Frame) -match '已完成_32 ' -and (Frame) -match '34/34') 'scroll past the former history limit'
    $null = Frame 42 12
    Assert ((Frame 94 60) -match '等待模型' -and (Frame 94 60) -match '已完成_32 ') 'a larger window refills the last page'
    Press S
    Assert ((Frame) -match '› 求解 1/1') 'wrap back to the first running card'
    Press K
    Press Delete
    Assert ($null -eq $ui.Next(0) -and (Frame) -notmatch '确认终止') 'Delete cancels a kill prompt'
    Press K
    $next = [ComsolCli.UiJob]@{Name='测试';Dir='two';Status='running';Stage='求解 1/1'}
    $ui.SetJobs(@($next))
    Press Y
    $target = $ui.Next(100)
    Assert ($target.Kind -eq 'Kill' -and $target.JobDir -eq 'one') 'a changed queue cannot redirect a termination'
    $ui.Notify('')
    $finish = [ComsolCli.UiJob]@{Dir='two';Name='本轮结果';Status='done';Stage='求解完成'}
    $ui.SetJobs(@($finish) + $done)
    Assert ((Frame) -match '› 求解完成 +本轮结果' -and (Frame) -match '完成 33') 'completion keeps the row and focus'
    $ui.Submitted('done32')
    $ui.SetJobs(@($finish)+$done)
    Assert ((Frame) -match '› 求解完成 +已完成_32' -and (Frame) -match '完成 33') 'focus the new batch, retain earlier submissions'
    $ui.SetJobs(@($finish))
    Press Delete
    Assert ((Frame) -match '本窗口暂无作业' -and (Frame) -match 'U 撤销') 'last removal shows an empty list with undo'
    Press U
    Assert ((Frame) -match '本轮结果') 'undo works on the empty page'
    $killed = [ComsolCli.UiJob]@{Name='已停止';Dir='stop';Status='killed';Stage='已终止';SourceName='旧模型.mph'}
    $ui.SetJobs(@($killed),102,101)
    Assert ((Frame) -match 'Del +移除' -and (Frame) -match 'R +归档') 'killed job offers dismissal and source archive'
    Press Delete
    $ui.SetJobs(@($killed),102,101)
    Assert ((Frame) -match '本窗口暂无作业' -and (Frame) -match '累计提交 102' -and (Frame) -match '历史 101' -and
        $null -eq $ui.Next(0)) 'dismissal survives refresh and does not alter either shared count'
    Press U
    Assert ((Frame) -match '已终止 +已停止') 'undo brings the killed job back'
    Press R
    $ui.SetJobs(@($finish))
    Press Y
    $archive = $ui.Next(0)
    Assert ($archive.Kind -eq 'Archive' -and $archive.JobDir -eq 'stop') 'archive confirmation retains its original job'
    $ui.Notify('')
    $failed = [ComsolCli.UiJob]@{Name='未完成';Dir='err';Status='failed';Stage='失败';Detail='模拟报错'}
    $ui.SetJobs(@($failed))
    Press Delete; Press K; Press Y
    Assert ((Frame) -match '模拟报错' -and $null -eq $ui.Next(0)) 'failed jobs retain diagnostics without offering removal or kill'
    Press N
    Assert ((Frame) -match '模型 +已选 0' -and (Frame) -match '配方 +已选 2') 'new submission clears only model selections'
    Press Enter; Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0) -and (Frame) -match '请重新选择模型') 'Enter and Ctrl+Enter cannot repeat a submission'
    Press M
    Press Spacebar
    Press Tab
    Assert ((Frame) -notmatch '配方' -and (Frame) -match 'CPU 组' -and (Frame) -match '› G1') 'solve-only skips recipes with Tab'
    Press Enter
    $cmd = $ui.Next(100)
    Assert ($cmd.Mode -eq 1 -and $cmd.Recipes.Count -eq 0) 'solve-only carries no export selection'
    $ui.Submitted('next')
    Press N
    Press M
    Assert ((Frame) -match 'solved/A.mph') 'saved models first for export only'
    Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0)) 'switching to export does not reuse the submitted model'
    Press D1 '1'
    Press OemComma ','
    Press D3 '3'
    Press Tab
    Press A
    Press Enter -Ctrl
    $cmd = $ui.Next(100)
    Assert ($cmd.Mode -eq 2 -and ($cmd.Models -join ',') -eq '0,2' -and ($cmd.Recipes -join ',') -eq '0,1,2') 'number lists, select all, direct submit'
    Assert ($cmd.StayOnCreate) 'Ctrl+Enter tags the request to remain on the creation page'
    $ui.Submitted('next',$cmd.StayOnCreate,2)
    Assert (-not $ui.Watching -and (Frame) -match '已提交 2 个作业' -and (Frame) -match '模型 +已选 0' -and
        (Frame) -match '配方 +已选 3' -and $ui.SelectedDir -eq 'next') 'stay on create, clear only the models and retain the last job for monitoring'
    Press Enter; Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0)) 'neither submit key can reuse the previous selection'
    Press S
    Press Enter
    Press Enter -Ctrl
    $next = $ui.Next(100)
    Assert ($next.Kind -eq 'Submit' -and -not $next.StayOnCreate -and $next.Recipes.Count -eq 3 -and
        $next.Groups[0] -eq 1 -and $null -eq $ui.Next(0)) 'plain Enter submits from models with the same recipe and group, once'
    $ui.Submitted('latest',$next.StayOnCreate,1)
    Assert ($ui.Watching) 'plain Enter switches to progress after publication'
    Press N
    $ui.SetCatalog(@('same.mph'),@(),@('配方'))
    Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0) -and (Frame) -match '模型 +已选 0') 'refresh after submission cannot rearm a model'
    Press Spacebar
    Press Enter -Ctrl
    $firstTry = $ui.Next(100)
    $ui.Notify('模拟提交失败')
    Press Enter -Ctrl
    $retry = $ui.Next(100)
    Assert ($firstTry.Kind -eq 'Submit' -and $retry.Kind -eq 'Submit' -and
        ($retry.Models -join ',') -eq '0') 'failed submission keeps the selection for retry'
    $ui.Notify('')
    $ui.SetCatalog(@(),@(),@())
    Press Enter -Ctrl
    Assert ($null -eq $ui.Next(0) -and (Frame 47 13) -match '没有可用模型') 'empty list cannot submit at narrow width'
} finally { $ui.Dispose() }

# Check each starting pane and number input before Tab commits the selection.
foreach ($pane in 0,1,2) {
    foreach ($stay in $false,$true) {
        $ui = [ComsolCli.Terminal]::new('v9.8.7',$groups)
        try {
            $ui.SetCatalog(@('a.mph','b.mph'),@(),@('one','two'))
            Press D2 '2'
            if ($pane -gt 0) { Press Tab; Press D2 '2' }
            if ($pane -eq 2) { Press Tab; Press S }
            Assert ($null -eq $ui.Next(0)) 'Tab commits the typed selection without queueing'
            Press Enter -Ctrl:$stay
            $request = $ui.Next(100)
            Assert ($request.Kind -eq 'Submit' -and $request.StayOnCreate -eq $stay -and
                ($request.Models -join ',') -eq '1' -and $request.Recipes[0] -eq [int]($pane -gt 0) -and
                $request.Groups.Count -eq [int]($pane -eq 2)) "Submit directly from pane $pane with Ctrl=$stay"
            $ui.Submitted('job',$request.StayOnCreate,1)
            if ($stay) {
                Press S; Press Enter
                $again = $ui.Next(100)
                Assert ($again.Kind -eq 'Submit' -and $again.Models[0] -eq 0 -and
                    $again.Recipes[0] -eq $request.Recipes[0]) 'Continuous submission returns focus to the model list'
            } else { Assert $ui.Watching 'Enter opens progress' }
        } finally { $ui.Dispose() }
    }
}

# All frames must leave the last terminal column unused, including small remote windows.
foreach ($set in @(@{Cpu=@([ComsolCli.CpuGroup]@{Id=0;Count=16;Idle=14.56})},
                   @{Cpu=$groups + @([ComsolCli.CpuGroup]@{Id=2;Count=32;Idle=0})})) {
    $ui = [ComsolCli.Terminal]::new('v9.8.7',$set.Cpu)
    try {
        $ui.SetCatalog($names,@(),@('测试配方一','测试配方二'))
        $ui.SetSample($set.Cpu)
        $ui.SetJobs(@($running,$pending)+$done)
        if ($set.Cpu.Count -eq 1) {
            Press Tab; Press Tab
            $cpu = @((Frame 136 30) -split '\r?\n' | Where-Object { $_ -match 'CPU 组' })[0]
            Assert ($cpu -match 'CPU 组 +› 自动 +G0 16核 .+9%' -and $cpu.Length -lt 65 -and
                [regex]::Matches((Frame 136 30),'9%').Count -eq 1) 'single-group selector stays compact with one CPU reading'
        }
        $ui.SetUpdates($false,$true,$true,'已跳过','10.20.30','离线包',$false,$false)
        foreach ($view in 'N','P','End','Home','H','F2','G') {
            Press $view
            if ($view -eq 'H') { $null = $ui.Next(0); $ui.SetHistory($done) }
            if ($view -eq 'G') { $null = $ui.Next(0); $ui.SetArchive($names) }
            foreach ($width in 42,47,68,80,138) {
                foreach ($height in 12,15,16,17,19,22,23,24,40) {
                    $frame = $ui.Frame($width,$height) -replace '\x1b\[[0-9;]+m',''
                    if ($frame.Count -ne $height) { throw "Row count $view $width x $height" }
                    foreach ($row in $frame) {
                        if (($row -replace '[\u2e80-\ua4cf\uff01-\uff60]','  ').Length -gt $width) { throw "Overflow $view $width x $height [$row]" }
                    }
                }
            }
        }
    } finally { $ui.Dispose() }
}
Write-Output 'PASS edit, mixed progress, history and settings layouts at 45 sizes on one and three CPU groups'

# Address jobs and device administration independently, including duplicate model names.
$ui=[ComsolCli.Terminal]::new('v3.0.0',$groups)
try {
    $ui.SetCatalog(@('local.mph'),@(),@('local recipe'))
    $ui.SetSample($groups)
    $local=[ComsolCli.DeviceInfo]@{Id='local';Name='随身电脑';Online=$true}
    $a=[ComsolCli.DeviceInfo]@{Id='a';Name='光学 A';Online=$true;Paired=$true;Controller=$true;Latency='8 ms'}
    $b=[ComsolCli.DeviceInfo]@{Id='b';Name='光学 B';Online=$true;Paired=$true;Controller=$true}
    $other=[ComsolCli.DeviceInfo]@{Id='client';Name='控制室';Online=$true;Paired=$true;Pending=$true}
    $ui.SetDevices(@($local,$a,$b,$other))
    Press D -Ctrl
    Press DownArrow
    $view=Frame 128 24
    Assert ($view -match '✓ 随身电脑' -and $view -match '› +光学 A' -and $view -match '控制端 +待确认' -and
        $view -match '待确认 1' -and $ui.ActiveDeviceId -eq 'local') 'focus, checked workspace and pending controller are separate'
    $ui.SetDevices(@($local,$b,$a,$other))
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'Switch' -and $cmd.DeviceId -eq 'a' -and $ui.SwitchDevice($cmd.DeviceId)) 'a reordered list keeps the selected device ID'
    $ui.SetCatalog(@('shared.mph','second.mph'),@(),@('recipe A'))
    $ui.SetRemoteCpu(@([ComsolCli.CpuGroup]@{Id=0;Count=3;Idle=2}))
    Press DownArrow
    Press D -Ctrl
    Press UpArrow
    Press F4
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'Manage' -and $cmd.Mode -eq 4 -and $cmd.DeviceId -eq 'b') 'route access follows focus'
    $ui.Notify('')
    $ui.SetLink(3,'线路','选择',@('线路一'),@(),-1,$true,'routes')
    Press F6
    $cmd=$ui.Next(0)
    Assert ($cmd.DeviceId -eq 'b' -and $cmd.Mode -eq 5 -and $ui.ManagedDeviceId -eq 'b' -and
        $ui.ActiveDeviceId -eq 'a' -and (Frame 96 18) -match '光学 B') 'permissions stay on the managed device'
    $ui.Notify('')
    $ui.SetLink(4,'远程连接','确认',@('断开'),@(),-1,$true,'ready')
    Press Escape
    Assert (!$ui.ManagedDeviceId -and (Frame 90 18) -match '✓ 光学 A') 'return to list preserves the workspace tick'
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.DeviceId -eq 'b' -and $ui.SwitchDevice($cmd.DeviceId) -and (Frame 90 18) -notmatch 'recipe A|shared.mph|3核') 'empty second workspace cannot reuse the first catalog or CPU'
    $ui.SetCatalog(@('shared.mph'),@(),@('recipe B'))
    $ui.SetFileTransfer($true)
    Press F2
    Assert ((Frame 92 18) -match '发送文件到计算端 +· +光学 B') 'settings show the transfer destination'
    Press DownArrow
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'SendFile' -and $cmd.DeviceId -eq 'b' -and $cmd.Remote) 'manual upload carries its own destination'
    $ui.Notify('')
    $b.Online=$false
    $ui.SetDevices(@($local,$b,$a,$other))
    Assert ((Frame 92 18) -notmatch '发送文件到计算端' -and !$ui.SwitchDevice('b') -and $ui.ActiveDeviceId -eq 'b') 'offline workspace does not redirect transfers'
    Press Escape
    Press Enter
    Assert (!$ui.Next(0) -and (Frame 42 12) -match '离线') 'stale catalog cannot submit while offline'
    $null=$ui.SwitchDevice('a')
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.DeviceId -eq 'a' -and $cmd.Models[0] -eq 1 -and $cmd.Sample[0].Count -eq 3 -and
        $ui.LocalSample[0].Count -eq 16) 'per-ID cursor and samples restored, host sample unchanged'
    $ui.Notify('')
    $ui.ForgetDevice('b')
    $b.Online=$true
    $ui.SetDevices(@($local,$a,$b,$other))
    Assert ($ui.SwitchDevice('b') -and (Frame) -notmatch 'recipe B') 'forgetting a peer evicts its workspace cache'
    $null=$ui.SwitchDevice('local')
    Press D -Ctrl
    Press R
    Press Q 'Q'
    Press A '中'
    Press B '台'
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'Rename' -and $cmd.Name -ceq 'Q中台' -and $cmd.DeviceId -eq 'local') 'rename accepts Chinese and never interprets Q as quit'
    $ui.Notify('')
    Press DownArrow
    Press R
    foreach ($ch in '随身电脑'.ToCharArray()) { $ui.Key('Packet',$ch,$false,$false) }
    Press Enter
    Assert (!$ui.Next(0) -and (Frame 42 12) -match '名称已使用') 'duplicate names stay in editor'
    Press Escape
    $list=@($local,$a,$b,$other)+@(1..30 | ForEach-Object {
        [ComsolCli.DeviceInfo]@{Id="id$_";Name=(('光'*22)+$_);Paired=$true;Detail='等待连接';Latency='23 ms'}
    })
    $ui.SetDevices($list)
    Press End
    foreach ($width in 42,47,53,57,65,76,80,90,118,168) {
        foreach ($height in 12,15,17,24,40) {
            $rows=$ui.Frame($width,$height) -replace '\x1b\[[0-9;]+m',''
            if ($rows.Count -ne $height -or ($rows -join '') -notmatch '34 / 34') { throw "Device pagination at $width x $height" }
            foreach ($row in $rows) {
                if (($row -replace '[\u2e80-\ua4cf\uff01-\uff60]','  ').Length -gt $width) { throw "Device overflow $width x $height [$row]" }
            }
        }
    }
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'Manage' -and $cmd.DeviceId -eq 'id30' -and $ui.ActiveDeviceId -eq 'local') 'multi-page offline entry opens only that connection'
    $ui.Notify('')
    Press F3
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'Add' -and !$cmd.DeviceId -and !$ui.ManagedDeviceId) 'add never reuses a previously managed identity'
} finally { $ui.Dispose() }

# Restart uses a stable destination even if the previous compute host is still offline.
$ui=[ComsolCli.Terminal]::new('v3.2.0',$groups)
try {
    $ui.BeginDeviceRestore()
    $ui.SetCatalog(@('local.mph'),@(),@('local recipe'))
    $ui.Notify('')
    $local=[ComsolCli.DeviceInfo]@{Id='local';Name='本机';Online=$true;Version='v3.2.0'}
    $peer=[ComsolCli.DeviceInfo]@{Id='peer';Name='远端甲';Paired=$true;Controller=$true;Version='v3.1.0'}
    $old=[ComsolCli.DeviceInfo]@{Id='old';Name='旧控制端';Online=$true;Paired=$true}
    $ui.SetDevices(@($local,$peer,$old))
    foreach($key in 'Enter','F3','F4','F6','Q') { Press $key }
    Assert (!$ui.Next(0) -and !$ui.CanInstall() -and (Frame) -match '正在恢复计算目标') 'startup prevents local input before restoring the destination'
    Assert ($ui.RestoreDevice('peer') -and $ui.ActiveDeviceId -eq 'peer' -and $ui.Remote -and
        (Frame) -notmatch 'local.mph' -and (Frame) -match '等待自动重连') 'offline restore keeps the paired compute target'
    Press Enter
    Press F5
    Assert (!$ui.Next(0) -and !$ui.SwitchDevice('peer')) 'offline restored workspace cannot submit or bypass normal switch rules'
    Press D -Ctrl
    foreach ($width in 42,54,80,130) {
        $view=Frame $width 18
        Assert ($view -match '本机 +v3\.2\.0' -and $view -match '✓ 远端甲 +v3\.1\.0' -and
            $view -match '旧控制端 +版本未知' -and $view -match '中台 v3\.1\.0') "version and unknown peer at $width columns"
    }
    $peer.Version='v3.2.1'
    $ui.SetDevices(@($local,$peer,$old))
    Assert ((Frame 42 12) -match '中台 v3\.2\.1') 'version-only updates invalidate the selected row'
    Press Escape
    $peer.Online=$true
    $ui.SetDevices(@($local,$peer,$old))
    $ui.SetCatalog(@('peer.mph'),@(),@('peer recipe'))
    Press Enter
    $cmd=$ui.Next(0)
    Assert ($cmd.Kind -eq 'Submit' -and $cmd.DeviceId -eq 'peer' -and $cmd.Remote -and !$ui.CanInstall()) 'reconnected submission stays on the original host and defers auto-install'
    $ui.Notify('')
    $null=$ui.SwitchDevice('local')
    foreach($id in 'missing','old') {
        $ui.BeginDeviceRestore()
        Assert (!$ui.RestoreDevice($id) -and !$ui.CanInstall()) "missing or controller-only destination requires reselection ($id)"
        Press Escape
        Press Enter
        Assert (!$ui.Next(0) -and (Frame) -match '请先确认计算目标') 'canceling target selection never arms local submission'
        Press Enter
        Assert ($ui.ActiveDeviceId -eq 'local' -and $ui.CanInstall()) 'explicit local selection releases the guard'
    }
    $ui.SetUpdates($false,$true,$true,'已跳过','3.3.0','离线包',$false,$false)
    $ui.SetLink(11,'已连接','空闲',@(),@(),-1,$true,'ready')
    Press F2
    Assert ($ui.CanInstall() -and $ui.CanInstall() -and (Frame 42 12) -match '短暂重启后自动重连') 'idle paired links allow updates and show reconnect behavior'
    $ui.SetLink(12,'传输','处理文件',@(),@(),35,$true,'busy')
    Press Enter
    Assert (!$ui.Next(0) -and !$ui.CanInstall() -and !$ui.ReserveInstall() -and (Frame 42 12) -match '传输中') 'transfer defers manual and automatic installs with a reason'
    $ui.SetLink(13,'已连接','空闲',@(),@(),-1,$true,'ready')
    $old.Pending=$true
    $ui.SetDevices(@($local,$peer,$old))
    Press Enter
    Assert (!$ui.Next(0) -and !$ui.CanInstall() -and (Frame) -match '待确认请求') 'other device pending confirmation also defers install'
    $old.Pending=$false
    $ui.SetDevices(@($local,$peer,$old))
    Press Enter
    Assert ($ui.Next(0).Kind -eq 'Install' -and !$ui.CanInstall()) 'an idle live link no longer blocks manual installation'
    $ui.Notify('')
    Press Escape
    Press D -Ctrl
    Press R
    Assert (!$ui.CanInstall()) 'auto-install respects in-progress rename'
    Press Escape
    Press Escape
    Press D1 '1'
    Assert (!$ui.CanInstall()) 'unfinished model index input defers restart'
    Press Escape
    Press Spacebar
    Assert (!$ui.CanInstall()) 'background installation cannot discard a marked model'
    Press Spacebar
    Assert ($ui.CanInstall() -and $ui.ReserveInstall() -and !$ui.ReserveInstall()) 'install reservation is exclusive even when connected'
    foreach($key in 'Q','F3','F4','F6','Enter','G','P','H') { Press $key }
    Assert (!$ui.Next(0) -and !$ui.Watching -and !$ui.ManagedDeviceId) 'installation blocks navigation, pairing, routes, permissions, submission and quit'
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

# Check membership before opening any log, including the first visit to an empty window.
. (Join-Path $repo 'driver/ConsoleUi.ps1')
$script:reads = 0
$script:logReads = 0
function Get-Queue {
    $script:reads++
    [pscustomobject]@{jobDir='legacy'; status='done'}
    [pscustomobject]@{jobDir='from-cli'; cpuBatchId='foreign'; status='running'}
    [pscustomobject]@{jobDir='first'; cpuBatchId='a'; status='done'; mode='solve-only'; solvedFile='a.mph';created='2026-12-15T21:00:00+08:00'}
    [pscustomobject]@{jobDir='second'; cpuBatchId='a'; status='running';created='2026-12-16T12:00:00+08:00'
        pid=3456; workerStartUtc='2026-12-16T04:00:01.0000000Z'}
    [pscustomobject]@{jobDir='other-window'; cpuBatchId='b'; status='pending'}
    [pscustomobject]@{jobDir='third'; cpuBatchId='c'; status='pending';waitReason='等待核数';created='2026-12-16T02:00:00Z'}
}
function Get-JobName($item) { '同名模型' }
function Get-ProgressInfo($item) {
    if ($item.jobDir -ne 'second') { throw 'Foreign progress read' }
    $script:logReads++
    [pscustomobject]@{Phase='solve'; PhaseLabel='求解'; PhaseNo=1; PhaseAll=1; StageName='读取'; Pct=30
        TotalElapsed=35; Eta=65; RoughEta=$true; SampledAt=[datetime]::Now}
}
$session = [Collections.Generic.HashSet[string]]::new()
$empty = Get-TerminalSnapshot $session
Assert ($empty.Rows.Count -eq 0 -and $empty.Total -eq 6 -and $empty.Ended -eq 2 -and $script:reads -eq 1 -and $script:logReads -eq 0) 'an empty session reads counts only, never worker logs'
$session.UnionWith([string[]]@('first','second','third'))
$snap = Get-TerminalSnapshot $session
$snap = Get-TerminalSnapshot $session $snap
Assert ($snap.Rows[0].RoughEta -and $snap.Rows[0].Eta -eq 65 -and $snap.Rows[1].Stage -eq '等待核数') 'live rows distinguish a rough ETA from a pending resource wait'
Assert ($snap.Rows[0].WorkerPid -eq 3456 -and $snap.Rows[0].WorkerStart -eq [datetimeoffset]::Parse('2026-12-16T12:00:01+08:00').ToFileTime()) 'sampler uses the recorded PID plus UTC process creation time'
Assert (($snap.Rows.Dir -join ',') -eq 'second,third,first' -and $script:logReads -eq 2 -and $snap.Total -eq 6 -and $snap.Ended -eq 2 -and
    $script:reads -eq 2) 'sort by absolute submission time before indexing live rows, reuse snapshots across ticks'
$same = @([pscustomobject]@{id=0;created='bad'},[pscustomobject]@{id=1;created='2026-12-16T10:00:00Z'},
    [pscustomobject]@{id=2;created='2026-12-16T10:00:00Z'},[pscustomobject]@{id=3})
Assert ((@(Get-NewestTerminalJobs $same).id -join ',') -eq '2,1,3,0' -and ($same.id -join ',') -eq '0,1,2,3') 'tied or missing timestamps use reverse queue order without changing the queue'
$other = [Collections.Generic.HashSet[string]]::new()
[void]$other.Add('other-window')
Assert ((Get-TerminalSnapshot $other).Rows[0].Dir -eq 'other-window' -and $script:logReads -eq 2) 'independent windows and same-name jobs stay separate'
