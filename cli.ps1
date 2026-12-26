#requires -Version 5.1
# Windows PowerShell 5.1 · interactive terminal, redirected CLI and queue controller.

[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Resume,
    [switch]$Diag,
    [switch]$CpuCheck,
    [string]$Models,
    [string[]]$Recipe,
    [string]$ModelIndex = '',
    [string]$ComsolPath,
    [ValidateSet('solve','solve-only','export','watch','')]
    [string]$Mode = '',
    [string]$KillJob = '',
    [string]$Heap,
    [ValidateSet('','1','2','3')]
    [string]$ProgressStyle = '',
    [int]$Cores = 0,
    [int]$WinWidth = 0,
    [switch]$WinDebug,
    [switch]$Classic,
    [switch]$Console,
    [string]$DispatchBatch = '',
    [switch]$Setup,
    [switch]$Modules,
    [switch]$Help
)

trap {
    Write-Host ''
    Write-Host ('  错误: ' + $_.Exception.Message) -ForegroundColor Red
    if (!$script:DesktopTicket -and -not $DispatchBatch -and $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected) { Read-Host '  按回车关闭' | Out-Null }
    exit 1
}


$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------- 界面：框线工具 ----------------
function Measure-FrameGlyphs([string]$glyphs) {
    if (-not $script:CanMeasureFrameGlyphs) { return }
    # Windows PowerShell 的 RawUI 在 UTF-8 控制台可能连汉字也只报一格。
    # 在输出区下方的空行用背景色量光标位移，随后还原这两格和光标。
    try {
        if ([Console]::CursorLeft -ne 0 -or [Console]::BufferWidth -lt 4) { return }
        $top = [Console]::CursorTop
        $fg = [Console]::ForegroundColor
        try {
            [Console]::ForegroundColor = [Console]::BackgroundColor
            foreach ($ch in $glyphs.ToCharArray()) {
                [Console]::SetCursorPosition(0,$top)
                [Console]::Write($ch)
                $n = [Console]::CursorLeft
                if ($n -in 1,2) { $script:CellWidths[$ch] = $n }
            }
        } finally {
            [Console]::ForegroundColor = $fg
            [Console]::SetCursorPosition(0,$top)
            [Console]::Write('  ')
            [Console]::SetCursorPosition(0,$top)
        }
    } catch { $script:CanMeasureFrameGlyphs = $false }
}
function Initialize-FrameGlyphs {
    $script:CellWidths = @{}
    $script:CanMeasureFrameGlyphs = -not $script:IsRedirected -and $Host.Name -eq 'ConsoleHost'
    # 新宋体的半角波浪号贴近数字上沿，全角波浪号位于数字中部。
    $script:WideEtaMarker = $script:CanMeasureFrameGlyphs -and -not ($env:WT_SESSION -or $env:WT_PROFILE_ID -or $env:TERM_PROGRAM -or $env:SSH_CONNECTION -or $env:SSH_TTY)
    Measure-FrameGlyphs '～─│┌┐└┘├┤█…·↑↓●○√▸⁺⁰¹²³⁴⁵⁶⁷⁸⁹'
    $script:AsciiFrame = @('─│┌┐└┘├┤'.ToCharArray() | Where-Object { $script:CellWidths[$_] -gt 1 }).Count -gt 0
}

function Get-TextWidth([string]$s) {
    if ($s -notmatch '[^\x20-\x7E]') { return $s.Length }
    $w = 0
    for ($i = 0; $i -lt $s.Length; $i++) {
        $ch = $s[$i]
        $c = [int]$ch
        if ($c -lt 128) { $w++; continue }
        if ($script:CellWidths -and $script:CellWidths.ContainsKey($ch)) { $w += $script:CellWidths[$ch]; continue }
        if ([char]::IsSurrogatePair($s,$i)) { $w += 2; $i++; continue }
        if ([char]::GetUnicodeCategory($ch) -in 'NonSpacingMark','EnclosingMark','Format') { continue }
        if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0xA4CF) -or
            ($c -ge 0xAC00 -and $c -le 0xD7A3) -or ($c -ge 0xF900 -and $c -le 0xFAFF) -or
            ($c -ge 0xFE30 -and $c -le 0xFE6F) -or ($c -ge 0xFF00 -and $c -le 0xFF60) -or
            ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { $w += 2; continue }
        if ($script:CanMeasureFrameGlyphs) {
            Measure-FrameGlyphs ([string]$ch)
            if ($script:CellWidths[$ch] -eq 2) { $w += 2; continue }
        }
        $w++
    }
    return $w
}
function Pad-Text([string]$s, [int]$w) {
    if ($null -eq $s) { $s = '' }
    $n = $w - (Get-TextWidth $s)
    if ($n -lt 0) { $n = 0 }
    return $s + (' ' * $n)
}
# 按显示宽度截断（中文算两格），超长补省略号；日志/菜单里都靠它防撑爆
function Cut-Text([string]$s, [int]$maxW, [switch]$KeepEnd) {
    if ($maxW -le 0) { return '' }
    $width = Get-TextWidth $s
    if ($width -le $maxW) { return $s }
    $mark = '.' * [math]::Min(3,$maxW)
    $room = $maxW - $mark.Length
    $elements = [Globalization.StringInfo]::GetTextElementEnumerator($s)
    $used = 0
    $end = 0
    while ($elements.MoveNext()) {
        $piece = $elements.GetTextElement()
        $used += Get-TextWidth $piece
        if (-not $KeepEnd -and $used -gt $room) { break }
        $end = $elements.ElementIndex + $piece.Length
        if ($KeepEnd -and $width - $used -le $room) { return $mark + $s.Substring($end) }
    }
    return $s.Substring(0,$end) + $mark
}

# 把一行（多段）按显示宽度截到 $w 列：超出部分整段丢弃，末段补省略号
# 用途：动态内容（作业名、进度细节）再长也不撑破统一宽度的框
function Trim-Row($row, [int]$w) {
    $out = @()
    $used = 0
    foreach ($s in $row) {
        $tx = [string]$s.Text
        if (-not $tx) { continue }
        $tw = Get-TextWidth $tx
        if (($used + $tw) -le $w) {
            $out += @{ Text = $tx; Color = $s.Color; Bg = $s.Bg }
            $used = $used + $tw
            continue
        }
        $room = $w - $used
        if ($room -gt 2) {
            $out += @{ Text = (Cut-Text $tx $room); Color = $s.Color; Bg = $s.Bg }
        }
        break
    }
    if ($out.Count -eq 0) { $out += @{ Text = ''; Color = 'Gray'; Bg = $null } }
    return , $out
}

# 所有方框统一内宽：标题框、菜单框、进度框、汇总框左右边缘对齐
# （进度框一直按 74 字符排版，故基准取 76 = 74 + 左右各 1 格留白）
$script:BoxW = 76
function Get-BoxWidth([int]$contentW) {
    # 只用统一基准宽度：内容超长由 Cut-Text/Trim-Row 截断，绝不把框撑宽
    $w = $script:BoxW
    $lim = 0
    try { $lim = [math]::Min([Console]::BufferWidth, [Console]::WindowWidth) } catch { }
    if ($lim -gt 0) { $w = [math]::Min($w,[math]::Max(0,$lim - 6)) }
    return $w
}
function Get-BoxLines([string]$title, [string[]]$lines) {
    $rows = @(foreach ($line in $lines) { @{Text=$line; Color='Gray'} })
    foreach ($line in (New-BoxDisplay $title $rows 'Gray')) { $line.Text.Substring(2) }
}
function Write-Box([string]$title, [string[]]$lines, [string]$color = 'Cyan') {
    foreach ($l in (Get-BoxLines $title $lines)) { Write-Host ('  ' + $l) -ForegroundColor $color }
}
function Write-BoxRows([string]$title, $rows, [string]$border = 'Cyan') {
    foreach ($line in (New-BoxDisplay $title $rows $border)) {
        foreach ($seg in $line.Segs) { Write-Host $seg.Text -NoNewline -ForegroundColor $seg.Color }
        Write-Host ''
    }
}

# 开场字标：ANSI 阴影块字（6 行）＋对角渐变（白 → 亮青 → 青 → 深青）
# 渐变靠 24 位 ANSI 逐字符上色，需要 VT 打开；拿不到 VT 时退化成 DarkCyan 单色，字形不变。
# 字模里 C 自带 1 格尾空、O 自带 1 格首空，所以 C 与第一个 O 之间不再额外留空（视觉间距与其它字母一致）。
$script:CliVersion = 'v3.2.0'
$script:CliExit = 0
$script:ArtRows = @(
    ' ██████╗  ██████╗   ███╗   ███╗  ███████╗   ██████╗   ██╗     ',
    '██╔════╝ ██╔═══██╗  ████╗ ████║  ██╔════╝  ██╔═══██╗  ██║     ',
    '██║      ██║   ██║  ██╔████╔██║  ███████╗  ██║   ██║  ██║     ',
    '██║      ██║   ██║  ██║╚██╔╝██║  ╚════██║  ██║   ██║  ██║     ',
    '╚██████╗ ╚██████╔╝  ██║ ╚═╝ ██║  ███████║  ╚██████╔╝  ███████╗',
    ' ╚═════╝  ╚═════╝   ╚═╝     ╚═╝  ╚══════╝   ╚═════╝   ╚══════╝'
)
$script:ArtCols = 62
$script:ArtStops = @(
    [int[]]@(252, 252, 252),
    [int[]]@(150, 232, 240),
    [int[]]@(86, 204, 218),
    [int[]]@(40, 156, 176),
    [int[]]@(22, 108, 128)
)
$script:VtOk = $null
function Enable-VtColor {
    if ($script:VtOk -ne $null) { return [bool]$script:VtOk }
    $script:VtOk = $false
    if ($script:IsRedirected) { return $false }
    try {
        if (-not ('ComsolCli.Con2' -as [type])) {
            Add-Type -Namespace ComsolCli -Name Con2 -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@
        }
        $h = [ComsolCli.Con2]::GetStdHandle(-11)
        $m = [uint32]0
        if ([ComsolCli.Con2]::GetConsoleMode($h, [ref]$m)) {
            $script:VtOk = [ComsolCli.Con2]::SetConsoleMode($h, ($m -bor 0x4))
        }
    } catch { }
    return [bool]$script:VtOk
}
# 对角渐变：竖向权重 0.62、横向 0.38，逐格插值后返回 "r;g;b"
function Get-ArtColor([int]$r, [int]$c) {
    $t = 0.62 * ($r / 5.0) + 0.38 * ($c / ([double][math]::Max(1, $script:ArtCols - 1)))
    if ($t -lt 0) { $t = 0.0 }
    if ($t -gt 1) { $t = 1.0 }
    $st = $script:ArtStops
    $x = $t * ($st.Count - 1)
    $i = [int][math]::Floor($x)
    if ($i -gt ($st.Count - 2)) { $i = $st.Count - 2 }
    $f = $x - $i
    $a = $st[$i]; $b = $st[$i + 1]
    $rr = [int][math]::Round($a[0] + ($b[0] - $a[0]) * $f)
    $gg = [int][math]::Round($a[1] + ($b[1] - $a[1]) * $f)
    $bb = [int][math]::Round($a[2] + ($b[2] - $a[2]) * $f)
    return ('{0};{1};{2}' -f $rr, $gg, $bb)
}
function Write-Banner {
    $vt = Enable-VtColor
    $esc = [string][char]27
    $last = $script:ArtRows.Count - 1
    for ($r = 0; $r -lt $script:ArtRows.Count; $r++) {
        $row = [string]$script:ArtRows[$r]
        if (-not $vt) {
            $line = '  ' + $row.TrimEnd()
            if ($r -eq $last) { $line = $line + '   ' + $script:CliVersion }
            Write-Host $line -ForegroundColor DarkCyan
            continue
        }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('  ')
        $cur = ''
        $colCount = $row.Length
        if ($r -eq $last) { while ($colCount -gt 0 -and $row[$colCount - 1] -eq ' ') { $colCount-- } }
        for ($c = 0; $c -lt $colCount; $c++) {
            $ch = $row[$c]
            if ($ch -eq ' ') { [void]$sb.Append(' '); continue }
            $col = Get-ArtColor $r $c
            if ($col -ne $cur) {
                [void]$sb.Append($esc + '[38;2;' + $col + 'm')
                $cur = $col
            }
            [void]$sb.Append($ch)
        }
        if ($r -eq $last) {
            if ($cur -ne '') { [void]$sb.Append($esc + '[0m'); $cur = '' }
            [void]$sb.Append('   ' + $esc + '[38;2;235;250;252m' + $script:CliVersion + $esc + '[0m')
        }
        if ($cur -ne '') { [void]$sb.Append($esc + '[0m') }
        Write-Host $sb.ToString()
    }
    Write-Host ''
}

# LiveCount 记录光标上方为活动框预留的屏幕行数。
$script:LiveCount = 0
$script:LiveSig = ''
$script:IsRedirected = $false
try { $script:IsRedirected = [Console]::IsOutputRedirected } catch { }

# 行 = 若干 {Text,Color} 段；整行同色时就是一段
function Join-RowText($row) {
    $sb = ''
    foreach ($s in $row) { $sb = $sb + [string]$s.Text }
    return $sb
}
function Pad-Row($row, [int]$w) {
    $out = @()
    foreach ($s in $row) { $out += @{ Text = [string]$s.Text; Color = $s.Color; Bg = $s.Bg } }
    if ($out.Count -eq 0) { $out += @{ Text = ''; Color = 'Gray'; Bg = $null } }
    $n = $w - (Get-TextWidth (Join-RowText $out))
    if ($n -lt 0) { $n = 0 }
    $last = $out.Count - 1
    $out[$last].Text = [string]$out[$last].Text + (' ' * $n)
    return , $out
}
function Get-RowsWidth($rows) {
    $w = 0
    foreach ($r in $rows) { $w = [math]::Max($w, (Get-TextWidth (Join-RowText $r)) + 2) }
    return $w
}

# 把标题+行组装成"显示行"：每项 @{ Text = 纯文本（用于比对）; Segs = 段数组（用于着色写屏） }
function New-BoxDisplay([string]$title, $rows, [string]$border, [string]$tag = '', [int]$inset = 1, [string]$accent = $border) {
    $w = Get-BoxWidth 0
    $g = if ($script:AsciiFrame) { '++++-|++' } else { '┌┐└┘─│├┤' }
    $h = [string]$g[4]
    $right = 3 + $w
    $tag = Cut-Text $tag ($w - 7)
    $suffix = if ($tag) { ' ' + $tag + ' ' + $h } else { '' }
    $title = Cut-Text $title ($w - 3 - (Get-TextWidth $suffix))
    $run = [math]::Max(0,$w - 3 - (Get-TextWidth $title) - (Get-TextWidth $suffix))
    $disp = New-Object System.Collections.ArrayList
    $segs = @(@{Text=('  ' + $g[0] + $h + ' '); Color=$border}, @{Text=$title; Color=$accent},
              @{Text=(' ' + $h * $run); Color=$border}, @{Text=$suffix; Color=$border},
              @{Text=[string]$g[1]; Color=$border; Column=$right})
    [void]$disp.Add(@{ Text=(Join-RowText $segs); Segs=$segs })
    $margin = ' ' * $inset
    $room = [math]::Max(0,$w - 2 * $inset)
    foreach ($r in $rows) {
        if (@($r)[0].Rule) {
            $segs = @(@{Text=('  ' + $g[6] + $h * $w); Color=$border},
                      @{Text=[string]$g[7]; Color=$border; Column=$right})
        } else {
            $body = Trim-Row $r $room
            $pad = [math]::Max(0,$room - (Get-TextWidth (Join-RowText $body)))
            $segs = @(@{Text=('  ' + $g[5] + $margin); Color=$border}) + $body +
                    @(@{Text=(' ' * $pad); FillTo=($right-$inset); Color=$body[-1].Color; Bg=$body[-1].Bg},
                      @{Text=($margin + $g[5]); Color=$border; Column=($right-$inset)})
        }
        [void]$disp.Add(@{ Text=(Join-RowText $segs); Segs=$segs })
    }
    $segs = @(@{Text=('  ' + $g[2] + $h * $w); Color=$border},
              @{Text=[string]$g[3]; Color=$border; Column=$right})
    [void]$disp.Add(@{ Text=(Join-RowText $segs); Segs=$segs })
    return , @($disp.ToArray())
}

function Clear-ConsoleRows([int]$top, [int]$count) {
    $raw = $Host.UI.RawUI
    $rect = [Management.Automation.Host.Rectangle]::new(0, $top, $raw.BufferSize.Width - 1, $top + $count - 1)
    $blank = [Management.Automation.Host.BufferCell]::new(' ', $raw.ForegroundColor, $raw.BackgroundColor, 'Complete')
    $raw.SetBufferContents($rect, $blank)
}

# 一组方框共用同一块屏幕区域和行缓存。
function Write-LiveFrame($disp) {
    $raw = $Host.UI.RawUI
    $size = $raw.BufferSize
    if ($size.Height -lt 2 -or $size.Width -lt 1) { throw '控制台未提供可用缓冲区' }
    $count = [math]::Min($disp.Count, $size.Height - 1)
    $prev = [math]::Min($script:LiveCount, [Console]::CursorTop)
    # conhost 缩小缓冲区时可能把旧框每行折成多行。先从底边确认实际发生了折行。
    $oldRight = $script:LiveBoxWidth + 3
    if ($prev -gt 0 -and $size.Width -lt $script:LiveWidth -and $oldRight -ge $size.Width) {
        try {
            $y = [Console]::CursorTop - 1
            $x = $oldRight % $size.Width
            $tail = $raw.GetBufferContents([Management.Automation.Host.Rectangle]::new(0,$y,$x,$y))
            if ($tail[0,0].Character -in '─','-','┘','+' -and $tail[0,$x].Character -in '┘','+') {
                $wraps = [int][math]::Floor($oldRight / $size.Width) + 1
                $prev = [math]::Min($script:LiveCount * $wraps,[Console]::CursorTop)
            }
        } catch { } # 部分终端只允许写屏，沿用原行数。
    }
    if ($prev -eq 0 -and [Console]::CursorLeft -ne 0) { Write-Host '' }
    # 首屏直接向下写，在远程终端也先显示菜单。只有重绘已显示的框才需要定位。
    if ($prev -gt 0) {
        for ($i = $prev; $i -lt $count; $i++) { Write-Host '' }
    }
    $height = [math]::Max($count, $prev)
    $top = [Console]::CursorTop - $height
    $width = Get-BoxWidth 0
    if ($width -lt 8) { throw '窗口过窄，无法显示活动框' }
    if ($prev -gt 0 -and $script:LiveBoxWidth -ne $width) { Clear-ConsoleRows $top $prev }
    $sameArea = ($script:LiveBoxWidth -eq $width -and $prev -gt 0 -and $script:LiveWidth -eq $size.Width -and $script:LiveTop -eq $top)
    $keys = @()
    if ($prev -gt $count) { Clear-ConsoleRows ($top + $count) ($prev - $count) }
    $wrote = $false
    for ($i = 0; $i -lt $count; $i++) {
        $key = ($disp[$i].Segs | ForEach-Object { "$($_.Color)|$($_.Bg)|$($_.Text)" }) -join [char]31
        $keys += $key
        if ($sameArea -and $i -lt $script:LiveKeys.Count -and $script:LiveKeys[$i] -ceq $key) { continue }
        $wrote = $true
        if ($prev -gt 0) { [Console]::SetCursorPosition(0, $top + $i) }
        foreach ($seg in $disp[$i].Segs) {
            if ($null -ne $seg.Column) { [Console]::SetCursorPosition($seg.Column,[Console]::CursorTop) }
            $text = $seg.Text
            if ($null -ne $seg.FillTo) { $text = ' ' * [math]::Max(0,$seg.FillTo - [Console]::CursorLeft) }
            if (-not $text) { continue }
            if ($seg.Bg) {
                Write-Host $text -NoNewline -ForegroundColor $seg.Color -BackgroundColor $seg.Bg
            } else {
                Write-Host $text -NoNewline -ForegroundColor $seg.Color
            }
        }
        if ($prev -eq 0) { Write-Host '' }
    }
    if ($prev -eq 0) { $top = [Console]::CursorTop - $count }
    elseif ($wrote -or $prev -ne $count) { [Console]::SetCursorPosition(0, $top + $count) }
    $script:LiveTop = $top
    $script:LiveKeys = $keys
    $script:LiveWidth = $size.Width
    $script:LiveBoxWidth = $width
    $script:LiveCount = $count
}

function Show-LiveBox([string]$title, $rows, [string]$color) {
    $norm = @()
    foreach ($r in $rows) {
        if ($r -is [string]) { $norm += , @(@{ Text = $r; Color = $color }) }
        else { $norm += , @($r) }
    }
    $flat = @($norm | ForEach-Object { Join-RowText $_ })
    if ($script:IsRedirected) {
        # 输出被重定向（无人值守/日志）：只在阶段或内容变化时打一行，不刷屏
        if ($title -ne $script:LiveSig) {
            $script:LiveSig = $title
            Write-Host ('  [' + $title + '] ' + ($flat -join '   '))
        }
        return
    }
    try {
        $disp = New-BoxDisplay $title $norm $color
        Write-LiveFrame $disp
    } catch {
        if ($title -ne $script:LiveSig) {
            $script:LiveSig = $title
            Write-Host ('  [' + $title + '] ' + ($flat -join '   '))
        }
    }
}

function Show-StatusLine([string]$text, [string]$fg, [string]$bg) {
    if ($script:IsRedirected) {
        $sig = ($text -replace '[0-9]{2}:[0-9]{2}:[0-9]{2}', '')
        if ($sig -ne $script:LiveSig) { $script:LiveSig = $sig; Write-Host ('  ' + $text) }
        return
    }
    $hw = 80
    try { $hw = [Console]::WindowWidth } catch { }
    if ($hw -lt 62) { $hw = 80 }
    # 状态条与方框右缘对齐（框总宽 = 内宽 + 6 列）
    $want = $script:BoxW + 6
    if ($want -gt ($hw - 1)) { $want = $hw - 2 }
    if (-not $script:StatusW -or $script:StatusW -gt ($hw - 1)) { $script:StatusW = $want }
    $bw = $script:StatusW
    $line = '▌ ' + $text + ' '
    for ($n = 0; $n -lt 300 -and (Get-TextWidth $line) -gt ($bw - 2) -and $line.Length -gt 2; $n++) {
        $line = $line.Substring(0, $line.Length - 1)
    }
    $padN = $bw - 1 - (Get-TextWidth $line)
    if ($padN -lt 0) { $padN = 0 }
    $out = $line + (' ' * $padN) + '▐'
    try {
        $signature = "$fg|$bg|$out"
        if ($signature -ceq $script:LastStatus -and [Console]::CursorLeft -gt 0) { return }
        $script:LastStatus = $signature
        $topBefore = [Console]::CursorTop
        Write-Host ("`r" + $out) -NoNewline -ForegroundColor $fg -BackgroundColor $bg
        if ([Console]::CursorTop -gt $topBefore) {
            $script:StatusW = [math]::Max(60, $script:StatusW - 4)
            try { [Console]::SetCursorPosition(0, $topBefore) } catch { }
        }
    } catch {
        try { Write-Host ("`r" + $out) -NoNewline -ForegroundColor $fg -BackgroundColor $bg } catch { }
    }
}

function Clear-LiveBox {
    $script:LastStatus = ''
    try {
        $n = [math]::Min($script:LiveCount, [Console]::CursorTop)
        if ($n -gt 0) {
            $top = [Console]::CursorTop - $n
            Clear-ConsoleRows $top $n
            [Console]::SetCursorPosition(0, $top)
        }
    } catch { }
    $script:LiveCount = 0
}

# 数字输入解析：'1,3' → @(1,3)，只保留 1..$max 内的序号
function ConvertTo-IndexList([string]$text, [int]$max) {
    $out = New-Object System.Collections.ArrayList
    foreach ($piece in ($text -split ',')) {
        $n = 0
        if ([int]::TryParse($piece.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $max) { [void]$out.Add($n) }
    }
    return $out
}

# 菜单的显示行：游标行整条反色；多选在左边用 ● / ○ 标状态（不再用 [x]，也不和序号混在一起）
function New-MenuRows {
    param($Items, $Colors, [int]$Cur, $Marked, [bool]$Multi, [string]$Hint)
    # 框最宽只能到窗口右边界，否则整行折行会把原地重绘算乱
    $avail = (Get-BoxWidth 0) - 2
    $nw = ([string]$Items.Count).Length
    $rows = @()
    for ($k = 1; $k -le $Items.Count; $k++) {
        $isCur = ($k -eq $Cur)
        $isOn = ($Multi -and ($Marked -contains $k))
        $lead = '  '
        if ($isCur) { $lead = '> ' }
        $mark = ''
        if ($Multi) {
            if ($isOn) { $mark = '● ' } else { $mark = '○ ' }
        }
        $prefix = $lead + $mark + ([string]$k).PadLeft($nw) + ' '
        $label = [string]$Items[$k - 1]
        if ($avail -gt 0) {
            $room = $avail - (Get-TextWidth $prefix)
            if ($room -gt 6) { $label = Cut-Text $label $room }
        }
        $text = $prefix + $label + ' '
        $fg = 'Gray'
        if ($Multi) { $fg = 'DarkGray' }
        if ($Colors -and $Colors.Count -ge $k -and $Colors[$k - 1]) { $fg = [string]$Colors[$k - 1] }
        if ($isOn) { $fg = 'White' }
        $seg = @{ Text = $text; Color = $fg; Bg = $null }
        if ($isCur) { $seg.Color = 'White'; $seg.Bg = 'DarkCyan' }
        $rows += , @($seg)
    }
    if ($Hint) {
        $rows += , @(@{ Rule=$true })
        $rows += , @(@{ Text=$Hint; Color='Gray' })
    }
    return , $rows
}

# 上下键菜单：↑↓ 移动、Enter 确定、Esc 取消；序号还在，敲 n 回车照样能直选（多个用逗号）。
# -Multi：空格勾选、a 全选/全不选，返回 int[]。
# -Quiet：不打印「已选」那一行（确认类菜单用）。
# 输出被重定向（无人值守）时退回「方框 + 输入序号」，脚本化调用行为不变。
function Read-Menu {
    param(
        [string]$Title,
        [string[]]$Items,
        [int]$Default = 1,
        [switch]$Multi,
        [string[]]$ItemColors = $null,
        [switch]$Quiet
    )
    $n = @($Items).Count
    if ($n -le 0) {
        if ($Multi) { return }
        return 0
    }

    # 输出被重定向（无人值守）或标准输入不是键盘时退回「方框 + 输入序号」
    $noKeys = [bool]$script:IsRedirected
    if (-not $noKeys) { try { $noKeys = [bool][Console]::IsInputRedirected } catch { $noKeys = $false } }
    # 屏幕缓冲区装不下整个菜单时，用完整的编号列表，保留所有选项。
    if (-not $noKeys) { $noKeys = ($n + 4 -ge [Console]::BufferHeight) }
    if ($noKeys) {
        $rows = @()
        for ($k = 1; $k -le $n; $k++) {
            $rows += [pscustomobject]@{ Text = ('{0}. {1}' -f $k, [string]$Items[$k - 1]); Color = 'Gray' }
        }
        Write-BoxRows $Title $rows
        while ($true) {
            $s = Read-Host '  序号（回车=默认，多个用逗号，a=全部）'
            if ([string]::IsNullOrWhiteSpace($s)) { $s = [string]$Default }
            $idx = @(ConvertTo-IndexList $s $n)
            if ($Multi -and $s -match '^\s*a\s*$') { $idx = @(1..$n) }
            if ($idx.Count -gt 0) {
                if ($Multi) { return $idx }
                return $idx[0]
            }
            Write-Host ('  请输入 1-{0}' -f $n) -ForegroundColor Yellow
        }
    }

    $cur = [math]::Min([math]::Max(1, $Default), $n)
    $marked = New-Object System.Collections.ArrayList
    $buf = ''
    $kaFail = 0
    while ($true) {
        $hint = '[上下键] 移动   [1-' + $n + '] 选序号   [Enter] 确认   [Esc] 取消'
        if ($Multi) { $hint = '[上下] 移动  [空格] 勾选  [A] 全选  [Enter] 确认  [Esc] 取消' }
        if ($buf) { $hint = '输入 ' + $buf + '   ' + $hint }
        $rows = New-MenuRows $Items $ItemColors $cur $marked ([bool]$Multi) $hint
        Show-LiveBox $Title $rows 'Cyan'

        do {
            $ka = $false
            try { $ka = [Console]::KeyAvailable } catch { $kaFail = $kaFail + 1 }
            if ($kaFail -ge 20) {
                Clear-LiveBox
                throw '键盘连接中断，已取消选择。'
            }
            if (-not $ka) { Start-Sleep -Milliseconds 40 }
        } until ($ka)
        $key = [Console]::ReadKey($true)
        $kaFail = 0
        $name = $key.Key.ToString()
        $ch = [string]$key.KeyChar

        if ($name -eq 'UpArrow' -or $name -eq 'W') { $cur = $cur - 1; if ($cur -lt 1) { $cur = $n }; continue }
        if ($name -eq 'DownArrow' -or $name -eq 'S') { $cur = $cur + 1; if ($cur -gt $n) { $cur = 1 }; continue }
        if ($name -eq 'Home') { $cur = 1; continue }
        if ($name -eq 'End') { $cur = $n; continue }
        if ($name -eq 'PageUp') { $cur = [math]::Max(1, $cur - 10); continue }
        if ($name -eq 'PageDown') { $cur = [math]::Min($n, $cur + 10); continue }
        if ($name -eq 'Escape') {
            if ($buf) { $buf = ''; continue }
            Clear-LiveBox
            if ($Multi) { return }
            return 0
        }
        if ($name -eq 'Spacebar') {
            if ($Multi) {
                if ($marked -contains $cur) { [void]$marked.Remove($cur) } else { [void]$marked.Add($cur) }
            }
            continue
        }
        if ($ch -match '^[0-9,]$') {
            if ($buf.Length -lt 12) { $buf = $buf + $ch }
            continue
        }
        if ($Multi -and ($ch -eq 'a' -or $ch -eq 'A')) {
            if ($marked.Count -ge $n) { $marked.Clear() }
            else { $marked.Clear(); foreach ($k in 1..$n) { [void]$marked.Add($k) } }
            continue
        }
        if ($name -eq 'Enter') {
            $picks = @()
            if ($buf) {
                $picks = @(ConvertTo-IndexList $buf $n)
                $buf = ''
                if ($picks.Count -eq 0) { continue }
            } elseif ($Multi) {
                if ($marked.Count -gt 0) { $picks = @($marked | Sort-Object) } else { $picks = @($cur) }
            } else {
                $picks = @($cur)
            }
            Clear-LiveBox
            if (-not $Quiet) {
                $names = @($picks | ForEach-Object { '{0}. {1}' -f $_, [string]$Items[$_ - 1] })
                $bwMax = 0
                try { $bwMax = [math]::Max(40, [Console]::BufferWidth - 2) } catch { }
                $line = '  ✓ ' + $Title + ': ' + ($names -join '、')
                if ($bwMax -gt 0 -and (Get-TextWidth $line) -gt $bwMax) {
                    Write-Host ('  ✓ ' + $Title + ': 共 ' + $picks.Count + ' 个') -ForegroundColor DarkCyan
                    foreach ($nm in $names) { Write-Host ('     · ' + (Cut-Text $nm ($bwMax - 7))) -ForegroundColor DarkCyan }
                } else {
                    Write-Host $line -ForegroundColor DarkCyan
                }
            }
            if ($Multi) { return $picks }
            return $picks[0]
        }
    }
}

# 是/否：同样走菜单（← 选中即确认），不再手打 Y/N。
# -NoDefault 表示默认落在「否」上，回车就是不做。
function Read-Confirm {
    param([string]$Title, [switch]$NoDefault)
    $def = 1
    if ($NoDefault) { $def = 2 }
    $r = Read-Menu $Title @('是', '否') $def -Quiet
    if ($r -le 0) { return $false }
    return ($r -eq 1)
}

# 开窗即设好尺寸：宽度按列数算（默认 88 列，够放 74 字方框），高度占满屏幕可用高度。
# 覆盖方式：-WinWidth <n> / 环境变量 COMSOL_EXPORT_COLS / 配置 WindowCols；COMSOL_EXPORT_NORESIZE=1 关掉。
#
# 做法（实测出来的，别改回 SetWindowSize）：conhost 下 [Console]::SetWindowSize 只改「逻辑行列」，
# 窗口像素大小不一定跟着变；可靠的办法是量出每行/每列像素，再用 SetWindowPos 按像素定尺寸。
# 另外 GetWindowRect 对 GetConsoleWindow() 返回的客户区句柄无效（全 0），必须先 GetParent 拿顶层窗口。
# 字体按 DPI 缩放后磅值不可信（本机报 16px，实际每行 20.5px），所以 cellW/cellH 一律现场量。
function Initialize-ConsoleWindow {
    $script:WinInfo = @{ tried = $false; cols = 0; rows = 0; got = ''; how = ''; cellW = 0; cellH = 0; workH = 0 }
    if ($script:IsRedirected) { return }
    if ($env:COMSOL_EXPORT_NORESIZE -eq '1') { return }
    $cols = 88
    if ($script:WinCols -gt 0) { $cols = [int]$script:WinCols }
    elseif ($env:COMSOL_EXPORT_COLS -and $env:COMSOL_EXPORT_COLS -match '^\d+$') { $cols = [int]$env:COMSOL_EXPORT_COLS }
    if ($cols -lt 72) { $cols = 72 }
    if ($cols -gt 300) { $cols = 300 }
    try {
        if (-not ('ComsolCli.Win2' -as [type])) {
            Add-Type -Namespace ComsolCli -Name Win2 -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
[StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint a, uint b, out RECT r, uint c);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
'@
        }
    } catch { }
    $script:WinInfo.tried = $true
    $script:WinInfo.cols = $cols

    $top = [IntPtr]::Zero
    try {
        $top = [ComsolCli.Win2]::GetConsoleWindow()
        $par = [ComsolCli.Win2]::GetParent($top)
        if ($par -ne [IntPtr]::Zero) { $top = $par }
    } catch { }
    if ($top -eq [IntPtr]::Zero) { return }

    $workH = 0; $workTop = 0
    try {
        $wa = New-Object 'ComsolCli.Win2+RECT'
        if ([ComsolCli.Win2]::SystemParametersInfo(48, 0, [ref]$wa, 0)) {
            $workH = [int]($wa.Bottom - $wa.Top)
            $workTop = [int]$wa.Top
        }
    } catch { }
    if ($workH -lt 200) {
        $workH = 800; $workTop = 0
        try { $workH = [int][Console]::LargestWindowHeight * 20 } catch { }
    }
    $script:WinInfo.workH = $workH

    # 取消最大化，否则 SetWindowPos 改不动尺寸
    try { [void][ComsolCli.Win2]::ShowWindow($top, 9); Start-Sleep -Milliseconds 250 } catch { }

    # 量像素几何：cellW / cellH
    $cellW = 0.0; $cellH = 0.0
    $rect = New-Object 'ComsolCli.Win2+RECT'
    $haveRect = $false
    try { $haveRect = [ComsolCli.Win2]::GetWindowRect($top, [ref]$rect) } catch { }
    $w0 = 0; $h0 = 0
    try { $w0 = [int][Console]::WindowWidth; $h0 = [int][Console]::WindowHeight } catch { }
    if ($haveRect -and $w0 -gt 10 -and $h0 -gt 5) {
        $pixW0 = $rect.Right - $rect.Left
        $pixH0 = $rect.Bottom - $rect.Top
        if ($pixW0 -gt 200 -and $pixH0 -gt 100) {
            $cellW = $pixW0 / [double]$w0
            $cellH = $pixH0 / [double]$h0
        }
    }
    if ($cellW -lt 4 -or $cellW -gt 40) { $cellW = 10.0 }
    if ($cellH -lt 8 -or $cellH -gt 80) { $cellH = 20.0 }
    $script:WinInfo.cellW = [double][math]::Round($cellW, 2)
    $script:WinInfo.cellH = [double][math]::Round($cellH, 2)

    try { [Console]::SetBufferSize($cols, 4000) } catch { }
    # 用像素定尺寸，最多校两轮（滚动条会吃掉十几像素，所以按实测列数补差）
    $gotW = 0; $gotH = 0
    for ($i = 0; $i -lt 2; $i++) {
        $curW = 0; $curH = 0
        try { $curW = [int][Console]::WindowWidth; $curH = [int][Console]::WindowHeight } catch { }
        $pixW = 0; $pixH = 0
        try {
            $r2 = New-Object 'ComsolCli.Win2+RECT'
            if ([ComsolCli.Win2]::GetWindowRect($top, [ref]$r2)) {
                $pixW = $r2.Right - $r2.Left; $pixH = $r2.Bottom - $r2.Top
            }
        } catch { }
        if ($pixW -le 100) { $pixW = [int][math]::Round($cols * $cellW) }
        $dw = 0
        if ($curW -gt 0) { $dw = [int][math]::Round(($cols - $curW) * $cellW) }
        $newW = [int][math]::Max(320, $pixW + $dw)
        [void][ComsolCli.Win2]::SetWindowPos($top, [IntPtr]::Zero, 0, $workTop, $newW, $workH, 0)
        Start-Sleep -Milliseconds 350
        try { $gotW = [int][Console]::WindowWidth; $gotH = [int][Console]::WindowHeight } catch { }
        if ($gotW -eq $cols) { $script:WinInfo.how = 'px'; break }
        $script:WinInfo.how = 'px'
    }
    if ($gotW -ne $cols) {
        # 兜底只改列：line 一起写会把高度打回 46 行（"高度又缩回去"就是这个）
        try { $null = & cmd.exe /c ("mode con cols={0}" -f $cols); $script:WinInfo.how = 'mode' } catch { }
        Start-Sleep -Milliseconds 250
        try { $gotW = [int][Console]::WindowWidth; $gotH = [int][Console]::WindowHeight } catch { }
    }
    if ($gotW -ne $cols) {
        try { [void][ComsolCli.Win2]::ShowWindow($top, 3); $script:WinInfo.how = 'maximize' } catch { }
        Start-Sleep -Milliseconds 250
    }
    $script:WinInfo.got = ('{0}x{1}' -f $gotW, $gotH)
    $script:WinInfo.rows = $gotH
    # 缓冲区留够（滚屏不丢历史），窗口保持在左上
    try {
        $hn = 0
        try { $hn = [int][Console]::WindowHeight } catch { }
        [Console]::SetBufferSize([Console]::BufferWidth, [math]::Max($hn + 2000, 3000))
    } catch { }
    try { [void][ComsolCli.Win2]::SetWindowPos($top, [IntPtr]::Zero, 0, $workTop, 0, 0, 0x0001) } catch { }
    # 最后按像素再钉一次：改缓冲区、兜底 mode 命令都可能把窗口改小，收尾保证"宽度合适、高度拉满"
    try {
        $r9 = New-Object 'ComsolCli.Win2+RECT'
        if ([ComsolCli.Win2]::GetWindowRect($top, [ref]$r9)) {
            $pixW9 = [int][math]::Max(320, ($r9.Right - $r9.Left))
            $cur9W = 0
            try { $cur9W = [int][Console]::WindowWidth } catch { }
            $dw9 = 0
            if ($cur9W -gt 0 -and $script:WinInfo.cellW -gt 0) { $dw9 = [int][math]::Round(($cols - $cur9W) * $script:WinInfo.cellW) }
            [void][ComsolCli.Win2]::SetWindowPos($top, [IntPtr]::Zero, 0, $workTop, [int][math]::Max(320, $pixW9 + $dw9), $workH, 0)
            Start-Sleep -Milliseconds 150
            try { $script:WinInfo.got = ('{0}x{1}' -f [int][Console]::WindowWidth, [int][Console]::WindowHeight) } catch { }
        }
    } catch { }
    if ($script:WinDebug -or $env:COMSOL_EXPORT_WINDEBUG -eq '1') {
        Write-Host ('  [窗口] 目标 {0} 列，实得 {1}（{2}）· 每列 {3}px，每行 {4}px，可用高 {5}px' -f `
            $cols, $script:WinInfo.got, $script:WinInfo.how, $script:WinInfo.cellW, $script:WinInfo.cellH, $workH) -ForegroundColor DarkGray
    }
}

# 尽早定窗口尺寸：函数一就绪就调，别等后面算完配置——否则会先刷出字再改窗口，看起来跳一下
$script:WinCols = 0
if ($WinWidth -gt 0) { $script:WinCols = [int]$WinWidth }
if ($Classic -or $WinWidth -or $WinDebug) { Initialize-ConsoleWindow }

$ScriptDir = $PSScriptRoot
$Root      = Split-Path -Parent $ScriptDir
$StoreDir  = Join-Path $env:LOCALAPPDATA 'comsol-export'
$StateDir  = Join-Path $StoreDir 'state'
$JobsDir = Join-Path $Root 'output'
$RecipeDir = Join-Path $ScriptDir 'recipes'
$QueueFile = Join-Path $StateDir 'queue.json'
$ConfigFile = Join-Path $StateDir 'config.psd1'
$Stamp     = Get-Date -Format 'yyyyMMddHHmm'

function Show-Help {
    Write-Host ''
    Write-Host ('  COMSOL 求解与导出 ' + $script:CliVersion) -ForegroundColor Cyan
    Write-Host '  ------------------------------------------------------'
    Write-Host '  模型目录默认: <根目录>\models    配方目录: script\recipes'
    Write-Host ''
    Write-Host '  参数:'
    Write-Host '    -Models <dir>    模型目录'
    Write-Host '    -Recipe "A,B"    指定一个或多个配方，多个名称用逗号分隔'
    Write-Host '    -ModelIndex <n>  直接指定第 n 个模型（从 1 开始；列表最后一项是 solved\ 目录）'
    Write-Host '    -DryRun          只打印计划，不写队列、不启动计算'
    Write-Host '    -Mode <solve|solve-only|export|watch>  求解并导出 / 仅求解 / 仅导出 / 监视'
    Write-Host '    -Classic         使用原控制台菜单'
    Write-Host '    -Setup / -Modules    设置 / 模块列表'
    Write-Host '    -ProgressStyle 1|2|3  进度样式：1 单行 / 2 方框仪表 / 3 阶段链'
    Write-Host '    -Cores <n>       指定每作业核数（默认由 COMSOL/JVM 管理）'
    Write-Host '    -Heap <6g>       指定导出 Java 堆上限（默认由 JVM 管理）'
    Write-Host '    -Console         在当前终端使用纯字符界面'
    Write-Host '    -WinWidth <n>    为纯终端指定窗口宽度（列）'
    Write-Host '    -WinDebug        打印窗口实际尺寸（排查“窗口没铺满”）'
    Write-Host '    -Resume          接管未完成作业，启动资源足够的待办'
    Write-Host '    -KillJob <ID>    终止指定活动作业，也接受队列历史序号'
    Write-Host '    -CpuCheck        无模型自检，验证各处理器组的选组和实际绑定'
    Write-Host '    -Help            显示本帮助'
    Write-Host ''
    Write-Host '  配方字段: Task / Study / NameTemplate / Export'
    Write-Host '  Export 块 Type: global | spectrum | image | eigenslice | slice2d | integral | modes | bigtable | solverlog'
    Write-Host ''
}

function Get-ShortcutTarget {
    # 解快捷方式指向的路径：WScript（.lnk/.link/.url 都能读）→ Arguments 兜底 → 读文本内容里的绝对路径
    param([string]$Path)
    $cand = @()
    try {
        if (-not $script:ShortcutShell) { $script:ShortcutShell = New-Object -ComObject WScript.Shell }
        $s = $script:ShortcutShell.CreateShortcut($Path)
        foreach ($v in @($s.TargetPath, $s.Arguments)) {
            if (-not [string]::IsNullOrWhiteSpace($v)) { $cand += $v.Trim().Trim('"') }
        }
    } catch { }
    if ($cand.Count -eq 0) {
        try {
            $len = (Get-Item -LiteralPath $Path).Length
            if ($len -gt 0 -and $len -lt 8192) {
                $txt = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
                foreach ($m in [regex]::Matches($txt, '[A-Za-z]:\\[^"''<>\r\n|*?]*\.mph')) { $cand += $m.Value }
            }
        } catch { }
    }
    foreach ($c in $cand) { if ($c -match '\.mph$') { return $c } }
    if ($cand.Count -gt 0) { return $cand[0] }
    return ''
}

function Resolve-ModelsFolder([string]$Models) {
    if ([string]::IsNullOrWhiteSpace($Models)) {
        $cfgTmp = Read-Config
        if ([string]::IsNullOrWhiteSpace($cfgTmp.Models)) {
            $Models = Join-Path $Root 'models'
            if (-not (Test-Path -LiteralPath $Models) -and (Test-Path -LiteralPath (Join-Path $Root 'model'))) { $Models = Join-Path $Root 'model' }
        }
        else { $Models = $cfgTmp.Models }
    }
    # 配置里存的是旧的单数 model 时，若同级已有 models 目录，以 models 为准
    if ($Models -and ((Split-Path -Leaf $Models) -eq 'model')) {
        $sib = Join-Path (Split-Path -Parent $Models) 'models'
        if (Test-Path -LiteralPath $sib) { $Models = $sib }
    }
    if ($script:UseTerminal -and -not (Test-Path -LiteralPath $Models -PathType Container)) { return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Models) }
    $Models = Convert-Path -LiteralPath $Models -ErrorAction Stop
    return $Models
}

. (Join-Path $ScriptDir 'driver\ModelArchive.ps1')

function Get-ModelFiles {
    # 支持 .mph，以及指向 .mph 的快捷方式（.lnk / .link / .url）；
    # 快捷方式的显示名用链接自己的名字，实际路径用目标。
    # 目标不存在也照样列出来并标 Missing——静默丢弃会看起来像“模型列表少了文件”。
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { throw "模型目录不存在: $Dir" }
    foreach ($f in (Get-ChildItem -LiteralPath $Dir -File | Sort-Object Name)) {
        $ext = $f.Extension.ToLowerInvariant()
        if ($ext -eq '.mph') {
            [pscustomobject]@{
                Name = $f.Name; FullName = $f.FullName
                Entry = New-ModelEntry $f
                BaseName = $f.BaseName; IsLink = $false; Missing = $false
            }
        }
        elseif ($ext -eq '.lnk' -or $ext -eq '.link' -or $ext -eq '.url') {
            $target = Get-ShortcutTarget $f.FullName
            if (-not $target) { continue }
            if ([System.IO.Path]::GetExtension($target).ToLowerInvariant() -ne '.mph') { continue }
            $base = $f.BaseName -replace '\s*-\s*快捷方式$', ''
            [pscustomobject]@{
                Name = $f.Name; FullName = $target; BaseName = $base; IsLink = $true
                Entry = New-ModelEntry $f
                Missing = -not [IO.File]::Exists($target)
            }
        }
    }
}

$ModuleDir = Join-Path $ScriptDir 'modules'

function Get-ModuleDefs([string[]]$Only) {
    # 读 modules\*.psd1，返回 @{ 模块名(小写) = 定义 }
    $map = @{}
    if (-not (Test-Path -LiteralPath $ModuleDir)) { return $map }
    foreach ($f in (Get-ChildItem -LiteralPath $ModuleDir -File -Filter '*.psd1')) {
        if ($Only.Count -and $f.BaseName -notin $Only) { continue }
        try {
            $d = Import-PowerShellDataFile -LiteralPath $f.FullName
        } catch {
            throw ('模块文件解析失败（需 UTF-8 带 BOM）: ' + $f.Name + ' — ' + $_.Exception.Message)
        }
        if (-not $d.Id -or -not $d.Kind) { throw ('模块缺少 Id 或 Kind: ' + $f.Name) }
        $map[[string]$d.Id] = $d
    }
    # User modules may have a file name different from their Id.
    foreach ($id in $Only) { if (-not $map.ContainsKey($id)) { return Get-ModuleDefs } }
    return $map
}

function Expand-Blocks {
    # 把配方的 Use(模块调用) 与 Export(直接写块) 统一展开成导出块数组
    param($Cfg, [hashtable]$ModuleMap)
    $blocks = @()
    if ($Cfg.ContainsKey('Export') -and $Cfg.Export) { $blocks += @($Cfg.Export) }
    if ($Cfg.ContainsKey('Use') -and $Cfg.Use) {
        foreach ($u in @($Cfg.Use)) {
            $id = [string]$u['Module']
            if ([string]::IsNullOrWhiteSpace($id)) { throw '配方 Use 里有一项缺少 Module' }
            $key = $id.ToLowerInvariant()
            if (-not $ModuleMap.ContainsKey($key)) {
                throw ('没有这个模块: ' + $id + '（可用: ' + (($ModuleMap.Keys | Sort-Object) -join ', ') + '）')
            }
            $m = $ModuleMap[$key]
            $blk = @{}
            if ($m.Defaults) { foreach ($k in $m.Defaults.Keys) { $blk[$k] = $m.Defaults[$k] } }
            foreach ($k in $u.Keys) {
                if ($k -eq 'Module') { continue }
                if ($k -eq 'Name') { $blk['Name'] = $u['Name']; continue }
                if ($m.Keys -and ($m.Keys -notcontains $k)) {
                    throw ('模块 ' + $id + ' 不支持参数 ' + $k + '（可用: ' + ($m.Keys -join ', ') + '）')
                }
                $blk[$k] = $u[$k]
            }
            $blk['Type'] = [string]$m.Kind
            if (-not $blk.ContainsKey('Name')) { $blk['Name'] = $id }
            $blocks += $blk
        }
    }
    $names = @{}
    foreach ($b in $blocks) {
        $kind = [string]$b.Type
        if ($kind -notin @('global','spectrum','image','slice2d','eigenslice','bigtable','integral','modes','solverlog')) { throw "未知导出类型 $kind" }
        if ($b.Name) {
            if ($b.Name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) { throw "非法导出块文件名 $($b.Name)" }
            if ($names.ContainsKey($b.Name)) { throw "导出块重名 $($b.Name)" }
            $names[$b.Name] = $true
        }
        if ($b.ContainsKey('Allownan') -and [string]$b.Allownan -notin @('0','1')) { throw 'Allownan 取 0 或 1' }
        if ($b.ContainsKey('MaxModes') -and ([int]$b.MaxModes -lt 1)) { throw 'MaxModes 必须为正整数' }
        if ($kind -in @('global','spectrum','integral','modes','bigtable')) {
            $expr = @(($b.Expr -join '|') -split '\|')
            $cols = @(($b.Cols -join '|') -split '\|')
            if ($expr.Count -ne $cols.Count -or ([bool]$b.Expr -ne [bool]$b.Cols) -or ($kind -eq 'global' -and -not $b.Expr)) {
                throw "块 $($b.Name) 的 Expr 与 Cols 必须成对"
            }
            if ($b.ContainsKey('Units') -and @(($b.Units -join '|') -split '\|').Count -ne $expr.Count) { throw 'Units 与 Expr 长度不同' }
        }
    }
    return $blocks
}

function Show-Modules {
    $map = Get-ModuleDefs
    if ($map.Count -eq 0) { Write-Host ('  模块目录为空: ' + $ModuleDir); return }
    $rows = @()
    foreach ($k in ($map.Keys | Sort-Object)) {
        $m = $map[$k]
        $keys = $m.Keys -join ', '
        $rows += [pscustomobject]@{ Text = ('[{0}] {1}（{2}）  可覆盖: {3}' -f $m.Id, $m.Title, $m.Kind, $keys); Color = 'Gray' }
    }
    Write-BoxRows '预制模块' $rows
}

function Read-RecipeData([string]$path) {
    try { Import-PowerShellDataFile -LiteralPath $path }
    catch { throw ('配方无法解析: ' + [IO.Path]::GetFileName($path) + '（请检查语法和 UTF-8 BOM 编码）') }
}

function Get-Recipes([switch]$NamesOnly) {
    if (-not (Test-Path -LiteralPath $RecipeDir)) { throw "配方目录不存在: $RecipeDir" }
    $out = @()
    $layout = Join-Path $ScriptDir 'release.psd1'
    $retired = if ([IO.File]::Exists($layout)) { (Import-PowerShellDataFile -LiteralPath $layout).RetiredRecipes }
    foreach ($f in (Get-ChildItem -LiteralPath $RecipeDir -Filter *.psd1 | Where-Object { -not $_.PSIsContainer } | Sort-Object Name)) {
        if ($retired -and $retired[$f.Name]) {
            # 旧安装程序只覆盖，不删除文件。忽略内容未改过的旧版配方，保留用户自定义版本。
            $text = [IO.File]::ReadAllText($f.FullName).Replace("`r`n","`n")
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','') }
            finally { $sha.Dispose() }
            if ($digest -eq $retired[$f.Name]) { continue }
        }
        $data = if (-not $NamesOnly) { Read-RecipeData $f.FullName }
        $out += [pscustomobject]@{
            Name = $f.BaseName
            Path = $f.FullName
            Data = $data
        }
    }
    if ($out.Count -eq 0) { throw "配方目录里没有 .psd1: $RecipeDir" }
    return $out
}

function Expand-Sweep {
    param($Sweep)
    if ($null -eq $Sweep -or $Sweep.Count -eq 0) { return @(@{}) }
    $result = @(@{})
    foreach ($k in @($Sweep.Keys)) {
        $next = @()
        foreach ($base in $result) {
            foreach ($v in @($Sweep[$k])) {
                $h = @{}
                foreach ($bk in $base.Keys) { $h[$bk] = $base[$bk] }
                $h[$k] = $v
                $next += $h
            }
        }
        $result = @($next)
    }
    return $result
}

function Invoke-Arith {
    param([string]$Expr, [hashtable]$Vars)
    if ([string]::IsNullOrWhiteSpace($Expr)) { throw 'Lambda 表达式为空' }
    $names = @($Vars.Keys)
    # 配方里写 1.735*sim_xy-6 即可，这里自动补 $ 前缀
    foreach ($n in $names) {
        $Expr = [regex]::Replace($Expr, '(?<![\$\w])' + [regex]::Escape($n) + '\b', '$' + $n)
    }
    $head  = 'param(' + (($names | ForEach-Object { '$' + $_ }) -join ',') + ') '
    $sb    = [scriptblock]::Create($head + $Expr)
    $vals  = @($names | ForEach-Object { $Vars[$_] })
    return (& $sb @vals)
}

function Get-LambdaList {
    param($Lambda, [hashtable]$Combo)
    if ($null -eq $Lambda) { return @() }
    $from = [double](Invoke-Arith $Lambda.From $Combo)
    $step = [double](Invoke-Arith $Lambda.Step $Combo)
    $to   = [double](Invoke-Arith $Lambda.To   $Combo)
    if ($step -le 0)   { throw 'Lambda.Step 必须为正数' }
    if ($to -lt $from) { throw 'Lambda.To 小于 Lambda.From' }
    $n = [int][math]::Floor(($to - $from) / $step + 1e-9) + 1
    return @(0..($n - 1) | ForEach-Object { [math]::Round($from + $_ * $step, 6) })
}

function Format-JobName {
    param([string]$Template, [hashtable]$Map)
    $name = [regex]::Replace($Template, '\{(\w+)\}', {
        param($m)
        $k = $m.Groups[1].Value
        if ($Map.ContainsKey($k)) { return [string]$Map[$k] }
        return $m.Value
    })
    if ($name -match '\{(\w+)\}') { throw ('命名模板含未知字段: ' + $Matches[0]) }
    return $name
}

# 旧版求解副本的名字为 <outname>_<14 位时间>_<8 位随机码>。保留原模型名和快捷方式别名。
function Get-ResultModelName($model) {
    $name = $model.BaseName
    if ([IO.Path]::GetFileName([IO.Path]::GetDirectoryName($model.FullName)) -eq 'solved' -and
        $name -eq [IO.Path]::GetFileNameWithoutExtension($model.FullName)) {
        return ($name -replace '(?<=.)_20\d{12}_[0-9a-f]{8}$','')
    }
    return $name
}

# 在队列写锁内分配路径。同名只在实际占用时加 (2)、(3)，结果文件保持配方名。
function Get-UnusedJobPath([string]$parent, [string]$name, [string]$extension, $reserved, [switch]$ReuseEmpty) {
    $stem = $name
    for ($i = 2; ; $i++) {
        $path = [IO.Path]::Combine($parent, $stem + $extension)
        $occupied = $reserved.ContainsKey($path) -or [IO.File]::Exists($path)
        if (-not $occupied -and $extension -eq '.mph') {
            $occupied = [IO.File]::Exists($path + '.status') -or [IO.File]::Exists($path + '.recovery')
        }
        if (-not $occupied -and [IO.Directory]::Exists($path)) {
            $occupied = -not $ReuseEmpty -or ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) -or
                        @(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop | Select-Object -First 1).Count -gt 0
        }
        if (-not $occupied) {
            $reserved[$path] = $true
            return $path
        }
        $stem = $name + ' (' + $i + ')'
    }
}


function Read-Choice {
    param([string]$Prompt, [int]$Max)
    while ($true) {
        $s = Read-Host $Prompt
        if ([string]::IsNullOrWhiteSpace($s)) { return 1 }
        $n = 0
        if ([int]::TryParse($s, [ref]$n) -and $n -ge 1 -and $n -le $Max) { return $n }
        Write-Host ('  请输入 1-{0}' -f $Max) -ForegroundColor Yellow
    }
}

function Write-ScanLog([string]$msg) {
    if (-not $script:ScanLog) {
        try {
            $d = Join-Path $JobsDir 'log'
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            $script:ScanLog = Join-Path $d ('setup_scan_' + (Get-Date -Format 'yyyyMMdd') + '.log')
        } catch { return }
    }
    try { Add-Content -LiteralPath $script:ScanLog -Value ((Get-Date -Format 'HH:mm:ss') + '  ' + $msg) -Encoding UTF8 } catch { }
}

function Get-DesktopDirs {
    $d = @()
    try { $d += [Environment]::GetFolderPath('Desktop') } catch { }
    try { $d += [Environment]::GetFolderPath('DesktopDirectory') } catch { }
    if ($env:USERPROFILE) { $d += (Join-Path $env:USERPROFILE 'Desktop'); $d += (Join-Path $env:USERPROFILE 'OneDrive\Desktop') }
    if ($env:PUBLIC) { $d += (Join-Path $env:PUBLIC 'Desktop') }
    return @($d | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
}

function Get-ComsolFromShortcuts {
    $found = @{}
    $sh = $null
    try { $sh = New-Object -ComObject WScript.Shell } catch {
        Write-ScanLog 'COM(WScript.Shell) 不可用，跳过快捷方式'
        return @()
    }
    foreach ($dir in (Get-DesktopDirs)) {
        if (-not (Test-Path -LiteralPath $dir)) { Write-ScanLog ('跳过不存在的桌面: ' + $dir); continue }
        $lnks = @()
        try { $lnks = @(Get-ChildItem -LiteralPath $dir -Filter '*.lnk' -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer }) } catch { }
        Write-ScanLog ('桌面 ' + $dir + ' : ' + $lnks.Count + ' 个快捷方式')
        foreach ($lnk in $lnks) {
            $target = ''
            try { $target = $sh.CreateShortcut($lnk.FullName).TargetPath } catch { continue }
            if ([string]::IsNullOrWhiteSpace($target)) { continue }
            if ($target -notmatch 'COMSOL') { continue }
            $parent = Split-Path -Parent $target
            foreach ($c in @((Join-Path $parent 'comsolbatch.exe'), (Join-Path (Split-Path -Parent $parent) 'comsolbatch.exe'))) {
                if (Test-Path -LiteralPath $c) { $found[$c] = $c; Write-ScanLog ('  快捷方式命中: ' + $lnk.Name + ' -> ' + $c); break }
            }
        }
    }
    return @($found.Values | Sort-Object)
}

# 共享状态只在读、改、写事务期间独占，目录由调用方创建。
function Enter-StateWrite([string]$fileName = 'queue.write.lock') {
    $path = Join-Path $StateDir $fileName
    while ($true) {
        try { return [IO.File]::Open($path,'OpenOrCreate','ReadWrite','None') }
        catch [IO.IOException] {
            if (($_.Exception.GetBaseException().HResult -band 0xffff) -notin @(32,33)) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Read-Config {
    $cfg = @{ ComsolBatch = ''; Models = ''; ProgressStyle = '' }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $c = Import-PowerShellDataFile -LiteralPath $ConfigFile
            foreach ($k in @('ComsolBatch', 'Models', 'ProgressStyle')) {
                if ($null -ne $c[$k]) { $cfg[$k] = [string]$c[$k] }
            }
        } catch { }
    }
    return $cfg
}

function Save-Config([ValidateSet('ComsolBatch','Models')][string]$field, [string]$value) {
    [void][IO.Directory]::CreateDirectory($StateDir)
    $lock = Enter-StateWrite 'config.write.lock'
    $tmp = $ConfigFile + '.tmp'
    try {
        $cfg = Read-Config
        $cfg[$field] = $value
        $lines = @('@{', ("    ComsolBatch = '" + $cfg.ComsolBatch.Replace("'","''") + "'"),
                         ("    Models = '" + $cfg.Models.Replace("'","''") + "'"))
        if ($cfg.ProgressStyle) { $lines += "    ProgressStyle = '" + $cfg.ProgressStyle.Replace("'","''") + "'" }
        $lines += '}'
        [IO.File]::WriteAllLines($tmp,$lines,[Text.Encoding]::UTF8)
        if ([IO.File]::Exists($ConfigFile)) {
            for ($attempt = 0; ; $attempt++) {
                try { [IO.File]::Replace($tmp,$ConfigFile,[Management.Automation.Language.NullString]::Value); break }
                catch [IO.IOException] {
                    if ($attempt -ge 10 -or ($_.Exception.GetBaseException().HResult -band 0xffff) -notin @(32,33)) { throw }
                    Start-Sleep -Milliseconds 50
                }
            }
        } else { [IO.File]::Move($tmp,$ConfigFile) }
    } finally {
        try { [IO.File]::Delete($tmp) } finally { $lock.Dispose() }
    }
}

function Start-Setup {
    $last = 1
    while ($true) {
        $cfg = Read-Config
        $md = if ([string]::IsNullOrWhiteSpace($cfg.Models)) { '<默认: <根目录>\model>' } else { $cfg.Models }
        Write-Host ''
        Write-Host ('  配置: ' + $ConfigFile) -ForegroundColor Cyan
        $items = @(
            ('COMSOL   : ' + $cfg.ComsolBatch),
            ('模型目录 : ' + $md),
            '重新扫描 COMSOL 安装',
            '退出'
        )
        $sel = Read-Menu '设置（回车=当前项，Esc=退出）' $items $last
        if ($sel -le 0 -or $sel -eq 4) { return }
        $last = $sel
        switch ($sel) {
            1 {
                $all = @(Find-Comsol)
                $all = @($all | Sort-Object -Unique)
                if ($all.Count -eq 0) { Write-Host '  没扫到，直接输入完整路径' -ForegroundColor Yellow; Save-Config 'ComsolBatch' (Read-Host '  路径'); continue }
                $n = Read-Menu '选择 COMSOL 安装' $all 1
                if ($n -le 0) { continue }
                Save-Config 'ComsolBatch' $all[$n - 1]
            }
            2 {
                $v = Read-Host '  模型目录（留空=根目录\model）'
                Save-Config 'Models' $v.Trim()
            }
            3 {
                $all = @(Find-Comsol)
                $all = @($all | Sort-Object -Unique)
                Write-Host ('  扫到 {0} 个:' -f $all.Count) -ForegroundColor Cyan
                foreach ($a in $all) { Write-Host ('    ' + $a) }
            }
        }
    }
}

function Get-ComsolFromRegistry {
    $found = @{}
    foreach ($k in @('HKLM:\SOFTWARE\COMSOL', 'HKLM:\SOFTWARE\WOW6432Node\COMSOL')) {
        if (-not (Test-Path $k)) { Write-ScanLog ('注册表无: ' + $k); continue }
        $vers = @()
        try { $vers = @(Get-ChildItem -Path $k -ErrorAction SilentlyContinue) } catch { }
        foreach ($ver in $vers) {
            $d = ''
            try { $d = (Get-ItemProperty -Path $ver.PSPath -Name InstallDir -ErrorAction SilentlyContinue).InstallDir } catch { }
            if ([string]::IsNullOrWhiteSpace($d)) { continue }
            foreach ($sub in @('bin\win64\comsolbatch.exe', 'Multiphysics\bin\win64\comsolbatch.exe')) {
                $exe = Join-Path $d $sub
                if (Test-Path -LiteralPath $exe) { $found[$exe] = $exe; Write-ScanLog ('  注册表命中: ' + $exe) }
            }
        }
    }
    return @($found.Values | Sort-Object)
}

function Get-ComsolFromDisk {
    $found = @{}
    $drives = @()
    try {
        foreach ($dv in [System.IO.DriveInfo]::GetDrives()) {
            if ($dv.IsReady -and $dv.DriveType -eq [System.IO.DriveType]::Fixed) { $drives += $dv.RootDirectory.FullName }
        }
    } catch { }
    if ($drives.Count -eq 0) { $drives = @('C:\', 'D:\', 'E:\') }
    $roots = @($drives) + @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData)
    $roots = @($roots | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_) } | Sort-Object -Unique)
    $subs = @('Multiphysics\bin\win64\comsolbatch.exe', 'bin\win64\comsolbatch.exe')
    foreach ($root in $roots) {
        $dirs = @()
        try { $dirs += @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^COMSOL' }) } catch { }
        foreach ($pf in @('Program Files', 'Program Files (x86)', 'Apps', 'Software')) {
            $pfp = Join-Path $root $pf
            if (-not (Test-Path -LiteralPath $pfp)) { continue }
            try { $dirs += @(Get-ChildItem -LiteralPath $pfp -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^COMSOL' }) } catch { }
        }
        foreach ($d in $dirs) {
            foreach ($s in $subs) { $exe = Join-Path $d.FullName $s; if (Test-Path -LiteralPath $exe) { $found[$exe] = $exe } }
            $vs = @()
            try { $vs = @(Get-ChildItem -LiteralPath $d.FullName -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^COMSOL' }) } catch { }
            foreach ($v in $vs) {
                foreach ($s in $subs) { $exe = Join-Path $v.FullName $s; if (Test-Path -LiteralPath $exe) { $found[$exe] = $exe } }
            }
        }
    }
    return @($found.Values | Sort-Object)
}

function Find-Comsol {
    param([switch]$Quiet)
    $all = @{}
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $steps = @(
        @('桌面快捷方式', { Get-ComsolFromShortcuts }),
        @('注册表',       { Get-ComsolFromRegistry }),
        @('磁盘常见位置', { Get-ComsolFromDisk })
    )
    foreach ($st in $steps) {
        if (-not $Quiet) { Write-Host ('    扫描 ' + $st[0] + ' ...') -NoNewline }
        $t0 = [Diagnostics.Stopwatch]::StartNew()
        $r = @()
        try { $r = @(& $st[1]) } catch { Write-ScanLog ($st[0] + ' 异常: ' + $_.Exception.Message) }
        $t0.Stop()
        foreach ($x in $r) { $all[$x] = $x }
        if (-not $Quiet) { Write-Host (' ' + $r.Count + ' 个 / ' + [int]$t0.Elapsed.TotalMilliseconds + ' ms') }
        Write-ScanLog ($st[0] + ': ' + $r.Count + ' 个 / ' + [int]$t0.Elapsed.TotalMilliseconds + ' ms' + (@($r) -join '; '))
    }
    $sw.Stop()
    if (-not $Quiet) { Write-Host ('    共 ' + $all.Count + ' 个，用时 ' + [int]$sw.Elapsed.TotalSeconds + ' s') -ForegroundColor DarkGray }
    return @($all.Values | Sort-Object)
}

function Resolve-Comsol {
    param([string]$Override)
    if (-not [string]::IsNullOrWhiteSpace($Override)) {
        if (-not (Test-Path -LiteralPath $Override)) { throw ('comsolbatch 不存在: ' + $Override) }
        return $Override
    }
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $c = Import-PowerShellDataFile -LiteralPath $ConfigFile
            if ($c.ComsolBatch -and (Test-Path -LiteralPath $c.ComsolBatch)) { return $c.ComsolBatch }
        } catch { }
    }
    Write-Host ''
    Write-Host '  第一次在这台机器上运行，正在找 COMSOL ...' -ForegroundColor Cyan
    $all = @(Find-Comsol)
    $pick = ''
    if ($all.Count -eq 0) {
        Write-Host ''
        Write-Host '  没找到 comsolbatch.exe。' -ForegroundColor Yellow
        Write-Host ('  扫描日志: ' + (Join-Path (Join-Path $JobsDir 'log') ('setup_scan_' + (Get-Date -Format 'yyyyMMdd') + '.log')))
        Write-Host '  常见原因: COMSOL 装在非常规目录、或桌面快捷方式指向的不是 COMSOL。'
        $p = Read-Host '  粘贴 comsolbatch.exe 完整路径（留空=退出）'
        if ([string]::IsNullOrWhiteSpace($p)) { throw '没找到 comsolbatch.exe' }
        $p = $p.Trim().Trim('"')
        if (-not (Test-Path -LiteralPath $p)) { throw ('路径不存在: ' + $p) }
        $pick = $p
    } elseif ($all.Count -eq 1) {
        $pick = $all[0]
        Write-Host ('  使用: ' + $pick) -ForegroundColor Green
    } else {
        Write-Host '  找到多个版本，选一个（记在本机配置里，不随 script 外传）:' -ForegroundColor Yellow
        $n = Read-Menu '选择 COMSOL 安装' $all 1
        if ($n -le 0) { throw '已取消版本选择' }
        $pick = $all[$n - 1]
    }
    Save-Config 'ComsolBatch' $pick
    return $pick
}

function Read-QueueFile([string]$path) {
    $stream = [IO.File]::Open($path, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
    $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
    try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    if (-not $raw.TrimStart().StartsWith('[') -or -not $raw.TrimEnd().EndsWith(']')) { throw '队列 JSON 不完整' }
    $records = $raw | ConvertFrom-Json
    if ($path -eq $QueueFile) {
        $script:SavedQueueJson = $raw
        $script:QueueRecovered = $false
    }
    $records | ForEach-Object { $_ }
}

function Get-Queue {
    $backup = $QueueFile + '.bak'
    if (-not [IO.File]::Exists($QueueFile) -and -not [IO.File]::Exists($backup)) {
        $script:SavedQueueJson = $null; $script:QueueRecovered = $false
        return
    }
    try { Read-QueueFile $QueueFile }
    catch {
        if (-not [IO.File]::Exists($backup)) { throw }
        $snapshot = @(Read-QueueFile $backup)
        if (-not $script:QueueRecovered) { Write-Warning '队列主文件损坏，已读取上一个完整快照。' }
        $script:QueueRecovered = $true
        $snapshot
    }
}


# ---------------- 作业状态 ----------------

# 只认启动命令中专属于该作业的完整参数；模型名和 PID 均可能复用。
function Test-JobCommand($process, [string]$dir) {
    if ($process.Name -like 'comsol*') {
        $switch = '-batchlog'
        $file = 'solve.log'
    } elseif ($process.Name -eq 'powershell.exe' -and
              $process.CommandLine -match '(?:^|\s)-File\s+"[^"]*\\driver\\Invoke-BatchSolve\.ps1"(?=\s)') {
        $switch = '-LaunchFile'
        $file = 'launch-solve.txt'
    } elseif ($process.Name -like 'java*') {
        $switch = 'ExportDriver'
        $file = 'job.properties'
    } else { return $false }
    $arg = [regex]::Escape((Join-Path $dir $file))
    return ([string]$process.CommandLine -match ('(?:^|\s)' + $switch + '\s+(?:"' + $arg + '"|' + $arg + ')(?=\s|$)'))
}

function Test-JobAlive($procId, $jobDir, $expectedStart) {
    if (-not $procId) { return $false }
    $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if (-not $proc -or ($proc.ProcessName -notlike 'comsol*' -and $proc.ProcessName -notlike 'java*' -and $proc.ProcessName -ne 'powershell')) { return $false }
    if ($expectedStart) {
        try {
            $start = [datetimeoffset]::Parse([string]$expectedStart).UtcDateTime
            if ([math]::Abs(($proc.StartTime.ToUniversalTime()-$start).TotalMilliseconds) -gt 2) { return $false }
        } catch { }
    }
    # 受限桌面的 CIM 可能抛终止性错误。进程名与创建时间已核对，可继续观察。
    # Stop-OneJob 仍须独立核对完整命令行，不能据此终止进程。
    try { $p = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $procId) -ErrorAction Stop }
    catch { return $true }
    if (-not $p.CommandLine) { return $true }
    return (Test-JobCommand $p $jobDir)
}

function Get-JobName($job) {
    $dir = [string]$job.jobDir
    if ($job.resultDir -and $dir -eq (Join-Path ([string]$job.resultDir) 'log')) {
        $name = Split-Path -Leaf ([string]$job.resultDir)
        if ($name -match '^\d+$') { return ('job-' + $name) }
        return $name
    }
    return (Split-Path -Leaf $dir)
}

function Get-JobDirectories($queue) {
    $dirs = @{}
    foreach ($job in $queue) {
        if ($job.jobDir -and [IO.Directory]::Exists([string]$job.jobDir)) {
            $dirs[[IO.Path]::GetFullPath([string]$job.jobDir)] = $true
        }
    }
    if ([IO.Directory]::Exists($JobsDir)) {
        foreach ($result in (Get-ChildItem -LiteralPath $JobsDir -Directory)) {
            $dir = Join-Path $result.FullName 'log'
            if ([IO.File]::Exists((Join-Path $dir 'job.properties'))) { $dirs[$dir] = $true }
        }
    }
    foreach ($oldRoot in @((Join-Path $Root 'results'), (Join-Path $ScriptDir 'logs'))) {
        if (-not [IO.Directory]::Exists($oldRoot)) { continue }
        foreach ($old in (Get-ChildItem -LiteralPath $oldRoot -Directory)) {
            if ([IO.File]::Exists((Join-Path $old.FullName 'job.properties'))) { $dirs[$old.FullName] = $true }
        }
    }
    return @($dirs.Keys)
}

function Get-JobStates {
    $res = @()
    $q = @(Get-Queue)
    foreach ($dir in (Get-JobDirectories $q)) {
        $mExported  = Test-Path -LiteralPath (Join-Path $dir 'exported')
        $mSolved    = Test-Path -LiteralPath (Join-Path $dir 'solved')
        $mExporting = Test-Path -LiteralPath (Join-Path $dir 'exporting')
        if (-not ($mExported -or $mSolved -or $mExporting)) { continue }
        $entry = $q | Where-Object { $_.jobDir -eq $dir } | Select-Object -First 1
        $alive = $false
        if ($entry) { $alive = Test-JobAlive $entry.pid $dir $entry.workerStartUtc }
        $mKilled = Test-Path -LiteralPath (Join-Path $dir 'killed')
        if ($mExported)      { $state = '已导出'; $color = 'Green' }
        elseif ($mKilled)    { $state = '已终止'; $color = 'Red' }
        elseif ($mSolved -and $entry.mode -eq 'solve-only') { $state = '求解完成'; $color = 'Green' }
        elseif ($alive)      {
            $isExportMode = ($entry -and [string]$entry.mode -eq 'export')
            if ($mExporting -or $isExportMode) { $state = '导出中'; $color = 'Cyan' } else { $state = '求解中'; $color = 'Yellow' }
        }
        else                 { $state = '断开';   $color = 'Red' }
        $name = if ($entry) { Get-JobName $entry } elseif ((Split-Path -Leaf $dir) -eq 'log' -and (Split-Path -Parent $dir) -ne $JobsDir) { Split-Path -Leaf (Split-Path -Parent $dir) } else { Split-Path -Leaf $dir }
        $res += [pscustomobject]@{ Name = $name; Dir = $dir; State = $state; Color = $color; Exported = $mExported; Entry = $entry }
    }
    return $res
}

# 驱动 class 里的版本串（DRIVER_VERSION 常量），用来发现「只更新了脚本、没更新 driver」的情况：
# 远程出现过 cli.ps1 是新的、driver 还是旧 class，于是同样的 bug 反复报。
$script:ExpectedDriverVersion = 'v1.22.0'

function Get-DriverClassVersion([string]$dir) {
    $p = Join-Path $dir 'ExportDriver.class'
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($p)
        if ($bytes.Length -lt 8 -or [BitConverter]::ToString($bytes,0,4) -ne 'CA-FE-BA-BE') { return '' }
        $txt = [System.Text.Encoding]::ASCII.GetString($bytes)
        $m = [regex]::Match($txt, 'v\d+\.\d+\.\d+')
        if ($m.Success) { return $m.Value }
    } catch { }
    return ''
}

# 正常入口只核对已安装的文件。完整的 JVM 反射检查用于显式诊断。
function Assert-DriverFiles([string]$root, [string]$driver) {
    $release = Join-Path $root 'java/win64/jre/release'
    if ([IO.File]::Exists($release) -and [IO.File]::ReadAllText($release) -match '(?m)^JAVA_VERSION="(?:1\.)?(\d+)' -and [int]$Matches[1] -lt 11) {
        throw ('导出驱动需要 Java 11 或更高版本，安装内 Java 版本为 ' + $Matches[1])
    }
    $actual = Get-DriverClassVersion $driver
    if ($actual -ne $script:ExpectedDriverVersion) {
        throw ('导出驱动版本不符或主类损坏，实得 {0}，需要 {1}。请运行 update.bat' -f $actual,$script:ExpectedDriverVersion)
    }
    foreach ($inner in 'Job','Handler','SolUse','CsvStream','SliceSink','JobFailure') {
        $file = [IO.Path]::Combine($driver,('ExportDriver$' + $inner + '.class'))
        if (-not [IO.File]::Exists($file)) { throw ('导出驱动缺少 ' + $file + '，请运行 update.bat') }
    }
    $plugins = Join-Path $root 'plugins'
    if (-not [IO.Directory]::Exists($plugins)) { throw ('找不到 COMSOL 插件目录 ' + $plugins) }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $required = @('util/ModelUtil','SolverSequence','SolutionInfo','Study','NumericalFeature','PropFeature')
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    # 标准布局只打开一个 API 包。其他布局可以把接口分布在多个包。
    foreach ($pattern in 'com.comsol.api_*.jar','*.jar') {
        foreach ($file in [IO.Directory]::EnumerateFiles($plugins,$pattern)) {
            if (-not $seen.Add($file)) { continue }
            $jar = $null
            try {
                $jar = [IO.Compression.ZipFile]::OpenRead($file)
                $required = @($required | Where-Object { -not $jar.GetEntry('com/comsol/model/' + $_ + '.class') })
                if (-not $required.Count) { return }
            } catch [IO.InvalidDataException] {
                # 其他插件包仍有可能提供所需接口。
            } finally { if ($jar) { $jar.Dispose() } }
        }
    }
    throw ('COMSOL 插件中缺少导出接口 ' + ($required -join '、') + '，请核对安装 ' + $plugins)
}

function Assert-DriverRuntime([string]$javaPath, [string]$classPath, [int]$timeoutMs = 60000) {
    # WinPS 的同步原生命令会共享菜单控制台。预检只接收参数，并通过管道返回诊断。
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $javaPath
    $start.Arguments = '-cp "' + $classPath + '" ExportDriver --check-runtime'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $proc = [Diagnostics.Process]::Start($start)
    try {
        $proc.StandardInput.Close()
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        $remaining = [int][math]::Max(0,$timeoutMs - $clock.ElapsedMilliseconds)
        $exited = $proc.WaitForExit($remaining)
        $remaining = [int][math]::Max(0,$timeoutMs - $clock.ElapsedMilliseconds)
        # 子进程可以继承输出句柄。等待两个 EOF 也必须共用同一截止时间。
        if (-not $exited -or -not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout,$stderr),$remaining)) {
            if (-not $exited) { try { $proc.Kill() } catch [InvalidOperationException] { } }
            throw ('COMSOL 驱动预检超时（{0:g} 秒），请核对 Java 路径 {1}' -f ($timeoutMs/1000),$javaPath)
        }
        $version = $stdout.GetAwaiter().GetResult().Trim()
        $reason = $stderr.GetAwaiter().GetResult().Trim()
        if ($proc.ExitCode -ne 0 -or ($version -split '\s+')[0] -ne $script:ExpectedDriverVersion) {
            throw ('COMSOL 驱动预检失败（退出码 {0}，期望 {1}）。{2} {3}' -f $proc.ExitCode,$script:ExpectedDriverVersion,$version,$reason)
        }
    } finally { $proc.Dispose() }
}

function Confirm-InstalledDriver([string]$javaPath, [string]$root, [string]$driver) {
    $plugins = Join-Path $root 'plugins'
    $api = Join-Path $plugins 'com.comsol.api_1.0.0.jar'
    $util = Join-Path $plugins 'com.comsol.util_1.0.0.jar'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    if ([IO.File]::Exists($api)) {
        # 6.2 的反射检查还需要 util，6.4 只用 api。避免 JVM 搜索数百个无关插件。
        try { Assert-DriverRuntime $javaPath "$driver;$api;$util"; return }
        catch { if ($_.Exception.Message -notmatch 'NoClassDefFoundError|ClassNotFoundException') { throw } }
    }
    # 其他安装布局仍使用完整插件路径进行同一个 API 检查。
    $remaining = [int][math]::Max(1,60000 - $timer.ElapsedMilliseconds)
    Assert-DriverRuntime $javaPath ((Join-Path $plugins '*') + ';' + $driver) $remaining
}

function Get-MemoryPool($jobs, [int]$available) {
    $minimum = ($jobs | Where-Object { $_.status -eq 'running' -and $_.memoryPoolMB -gt 0 } |
        Measure-Object -Property memoryPoolMB -Minimum).Minimum
    if ($minimum) { return [int]$minimum }
    return $available
}

function Get-RequestedHeapMB {
    $request = $Heap
    if (-not $request) { $request = $env:COMSOL_EXPORT_XMX }
    if (-not $request) { return 0 }
    if ($request -notmatch '^(\d+)([kKmMgG]?)$') { throw 'Heap 格式示例 8g 或 2048m' }
    $factor = @{'g'=1024; 'm'=1; 'k'=(1/1024); ''=(1/1MB)}[$Matches[2].ToLowerInvariant()]
    $mb = [math]::Ceiling([double]$Matches[1] * $factor)
    if ($mb -lt 1 -or $mb -gt [int]::MaxValue) { throw 'Java 堆大小超出范围' }
    return [int]$mb
}

function Get-AvailableHeapPool {
    Add-Type -AssemblyName Microsoft.VisualBasic
    return [int][math]::Floor([Microsoft.VisualBasic.Devices.ComputerInfo]::new().AvailablePhysicalMemory * 0.7 / 1MB)
}

function Get-HeapArg($job) {
    $mb = if ($job) { $job.heapMB } else { Get-RequestedHeapMB }
    if ($mb -gt 0) { return ('-Xmx' + $mb + 'm') }
}

# ---------------- 两阶段：comsolbatch 求解 -> 驱动导出 ----------------
# 求解为什么交给 comsolbatch.exe：驱动在 java 里跑 study 时命令行拿不到任何百分比，
# 而 comsolbatch 是 COMSOL 官方批处理程序（无窗口、不弹 GUI），日志里有逐级
# “当前进度: NN % - 矩阵分解”这样的行；导出仍由驱动按解编号分块做，进度写 progress.txt。

function Read-JobSpec([string]$jobDir) {
    $o = @{}
    $sp = Join-Path $jobDir 'job.properties'
    if (-not (Test-Path -LiteralPath $sp)) { return $o }
    foreach ($ln in [System.IO.File]::ReadAllLines($sp)) {
        $k = $ln.IndexOf('=')
        if ($k -gt 0) { $o[$ln.Substring(0, $k)] = $ln.Substring($k + 1) }
    }
    return $o
}

function Get-JobSolvedPath($job) {
    # 与驱动同一口径：<modelsdir>/solved/<outname>.mph
    $spec = Read-JobSpec $job.jobDir
    if ($spec['solvedfile']) { return [string]$spec['solvedfile'] }
    $outname = [string]$spec['outname']
    $md = [string]$spec['modelsdir']
    if ([string]::IsNullOrWhiteSpace($outname)) { return '' }
    if ([string]::IsNullOrWhiteSpace($md)) { $md = Join-Path $Root 'models' }
    return (Join-Path (Join-Path $md 'solved') ($outname + '.mph'))
}

function Set-JobPhase($job, [string]$phase) {
    Set-JobProp $job 'phase' $phase
    try {
        [System.IO.File]::WriteAllText((Join-Path $job.jobDir 'phase'), $phase, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Get-JobPhase($job) {
    if ($job.PSObject.Properties['phase'] -and $job.phase) { return [string]$job.phase }
    $f = Join-Path $job.jobDir 'phase'
    if (Test-Path -LiteralPath $f) {
        try { $v = ([System.IO.File]::ReadAllText($f)).Trim(); if ($v) { return $v } } catch { }
    }
    if ([string]$job.mode -eq 'export') { return 'export' }
    return 'solve'
}

function Read-FileTailText([string]$path, [int]$maxBytes = 65536, [switch]$Native, [switch]$FromStart) {
    # 读正在增长的文件末尾：必须用 FileShare.ReadWrite，否则会撞上写锁
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
        try {
            $len = $fs.Length
            if ($len -le 0) { return '' }
            $room = [math]::Min([int64]$maxBytes, $len)
            if (-not $FromStart) { $fs.Seek(($len - $room), [System.IO.SeekOrigin]::Begin) | Out-Null }
            $buf = New-Object byte[] ([int]$room)
            $got = $fs.Read($buf, 0, [int]$room)
            $text = [Text.Encoding]::UTF8.GetString($buf, 0, $got)
            # A sliced leading character may be incomplete even in a UTF-8 file.
            if ($Native -and $text.TrimStart([char]0xfffd).Contains([char]0xfffd)) {
                return [Text.Encoding]::Default.GetString($buf, 0, $got)
            }
            return $text.TrimStart([char]0xfeff)
        } finally { $fs.Close() }
    } catch { return '' }
}

# 仅读取全局参数和所选研究的启用步骤，不启动 COMSOL，也不读取解向量。
function Get-StudyProgressKind([string]$modelPath, [string]$studyTag, [ref]$counter = $null) {
    $file = $archive = $stream = $reader = $subtree = $null
    try {
        Add-Type -AssemblyName System.IO.Compression
        $file = [IO.File]::Open($modelPath, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
        $archive = [IO.Compression.ZipArchive]::new($file, 'Read', $true)
        $entry = $archive.GetEntry('dmodel.xml')
        if (-not $entry) { return 'unknown' }
        $stream = $entry.Open()
        $settings = [Xml.XmlReaderSettings]::new()
        $settings.MaxCharactersInDocument = 67108864
        $reader = [Xml.XmlReader]::Create($stream, $settings)
        $parameters = [Collections.Generic.Dictionary[string,string]]::new()
        $reader.MoveToContent() | Out-Null
        $reader.ReadStartElement()
        while ($reader.MoveToContent() -eq [Xml.XmlNodeType]::Element -and $reader.Name -ne 'StudyList') {
            if ($reader.Name -eq 'ModelParam' -and $counter) {
                $part = $reader.ReadSubtree()
                try {
                    while ($part.ReadToFollowing('expressions')) {
                        if ($part.Depth -eq 1 -and $part.GetAttribute('name')) {
                            $parameters[$part.GetAttribute('name')] = $part.GetAttribute('expr')
                        }
                    }
                } finally { $part.Dispose() }
            }
            $reader.Skip()
        }
        if ($reader.Name -ne 'StudyList') { return 'unknown' }
        $subtree = $reader.ReadSubtree()
        $doc = [Xml.XmlDocument]::new()
        $doc.XmlResolver = $null
        $doc.Load($subtree)
        $studies = @($doc.DocumentElement.SelectNodes('Study') | Where-Object { -not $studyTag -or $_.GetAttribute('tag') -eq $studyTag })
        if ($studies.Count -ne 1) { return 'unknown' }
        $steps = @($studies[0].SelectNodes('StudyFeatureList/StudyFeature') | Where-Object {
            $_.SelectSingleNode('entityFlags').InnerText -notmatch 'DISABLED'
        })
        $ops = @($steps | ForEach-Object { $_.GetAttribute('op') })
        if ($ops -match '^Eigen(?:frequency|value)') { return 'eigen' }
        if (($ops -match '^(Wavelength|Frequency)$') -and -not ($ops -notmatch '^(Wavelength|Frequency|Parametric)$')) {
            if ($counter -and ($ops -join ',') -match '^(Parametric,)?(Wavelength|Frequency)$') {
                try {
                    if (-not ('ComsolCli.SweepProgress' -as [type])) {
                        Add-Type -Path (Join-Path $ScriptDir 'driver\SweepProgress.cs') -ReferencedAssemblies System.Xml
                    }
                    $scan = if ($steps.Count -eq 2) { $steps[0] }
                    $counter.Value = [ComsolCli.SweepProgress]::new($steps[-1], $scan, $parameters)
                } catch { Write-Verbose "按原生百分比估时。$($_.Exception.Message)" }
            }
            return 'sweep'
        }
    } catch {
        # 无法读取设置时只用日志内的进度。
    } finally {
        foreach ($resource in @($subtree,$reader,$stream,$archive,$file)) { if ($resource) { $resource.Dispose() } }
    }
    return 'unknown'
}

$script:SolveKinds = @{}
$script:SweepCounters = @{}
$script:SolveMessages = @{}
$script:StudyStarts = @{}
function Get-StudyStart([string]$dir, $phaseStart, [datetime]$now) {
    # Loading the model is a one-time cost. Do not multiply it by 99 at 1%.
    if (-not $script:StudyStarts) { $script:StudyStarts = @{} }
    if (-not $script:StudyStarts.ContainsKey($dir)) {
        $header = Read-FileTailText (Join-Path $dir 'solve.log') 8192 -FromStart
        $at = [datetime]::MinValue
        if ($header -match '(?m)^开始于\s+(\d+年\d+月\d+日 \d+:\d+:\d+)') {
            [void][datetime]::TryParseExact($Matches[1], 'yyyy年M月d日 H:mm:ss',
                [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$at)
        }
        $script:StudyStarts[$dir] = $at
    }
    $at = $script:StudyStarts[$dir]
    if ($at -gt [datetime]::MinValue -and $at -le $now -and (-not $phaseStart -or $at -ge $phaseStart)) { return $at }
    return $phaseStart
}

function Get-SolveLogState($job) {
    $o = @{ Pct = -1; Stage = ''; Param = ''; Eigen = $false; Iteration = ''; Opened = $false; Running = $false }
    $txt = Read-FileTailText (Join-Path $job.jobDir 'solve.log') 131072
    $o.Error = Get-SolveErrorLine $job -RecentLog $txt
    if ($o.Error) { $script:SolveMessages[$job.jobDir] = $o.Error }
    elseif ($script:SolveMessages) { $o.Error = $script:SolveMessages[$job.jobDir] }
    if ([string]::IsNullOrWhiteSpace($txt)) { return $o }
    if ($txt -match '正在打开文件|Opening file') { $o.Opened = $true }
    if ($txt -match '正在运行|研究\d|参数化扫描|Running:') { $o.Running = $true }
    $ms = [regex]::Matches($txt, '(?im)^[ \t-]*(?:当前进度|Current progress)[ \t]*[:：][ \t]*(100|\d{1,2})[ \t]*%[ \t]*-[ \t]*([^\r\n]*)')
    if ($ms.Count -gt 0) {
        $last = $ms[$ms.Count - 1]
        $o.Pct = [int]$last.Groups[1].Value
        $o.Stage = $last.Groups[2].Value.Trim()
        # 阶段名为空的行（组装扫参点时常见）沿用上一次非空阶段
        if ($o.Stage -eq '') {
            for ($k = $ms.Count - 1; $k -ge 0; $k--) {
                $sv = $ms[$k].Groups[2].Value.Trim()
                if ($sv -ne '') { $o.Stage = $sv; break }
            }
        }
        $o.Running = $true
    }
    # 只匹配求解器消息，文件名和模型名不作为研究类型证据。
    $eigenSolver = '特征值求解器|特征频率求解器|Eigen(?:value|frequency)\s+Solver'
    $o.Eigen = $o.Stage -match '特征频率|特征值|eigenfrequenc|eigenvalue|\bARPACK\b|\bFEAST\b' -or
               $txt -match ("(?im)^[ \t]*(?:(?:$eigenSolver)\b|<[-]+[^\r\n]*(?:$eigenSolver|特征频率|Eigenfrequency))")
    if ($o.Eigen) {
        $o.Running = $true
        if (-not $o.Stage) { $o.Stage = '特征求解' }
    }
    # Nconv 是本次迭代已收敛的特征值数，不是总工作量。
    $tables = [regex]::Matches($txt, '(?im)^[ \t]*(?<header>Iter[ \t]+[^\r\n]*\bNconv\b[^\r\n]*)\r?\n(?<rows>(?:[ \t]*\d+[ \t]+[^\r\n]+(?:\r?\n|$))*)')
    if ($tables.Count) {
        $o.Eigen = $true
        $table = $tables[$tables.Count - 1]
        $columns = $table.Groups['header'].Value.Trim() -split '\s+'
        $index = [array]::IndexOf([string[]]@($columns | ForEach-Object { $_.ToLowerInvariant() }), 'nconv')
        $lastRow = ($table.Groups['rows'].Value.Trim() -split '\r?\n')[-1].Trim() -split '\s+'
        if ($lastRow.Count -eq $columns.Count -and $lastRow[0] -match '^\d+$' -and $lastRow[$index] -match '^\d+$') {
            $o.Iteration = '最近迭代 ' + $lastRow[0] + ' · 已收敛特征值 ' + $lastRow[$index]
            $o.Running = $true
        }
    }
    $mp = [regex]::Matches($txt, '(?i)(?:参数|\bParameter)[ \t]+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^\r\n。]{1,40})')
    if ($mp.Count -gt 0) {
        $x = $mp[$mp.Count - 1]
        $o.Param = ($x.Groups[1].Value + '=' + $x.Groups[2].Value.Trim())
    }
    return $o
}

function Get-StageLabel([string]$stage) {
    if ([string]::IsNullOrWhiteSpace($stage)) { return '准备' }
    $s = $stage.Trim()
    if ($s -match '约束处理|constraint handling') { return '约束处理' }
    if ($s -match '矩阵分解|(?:matrix |LU )?factorization') { return '矩阵分解' }
    if ($s -match '组装|assembling|assembly') { return '组装矩阵' }
    if ($s -match '线性方程组|解方程') { return '解方程' }
    if ($s -match '编译') { return '编译方程' }
    if ($s -match '稳态求解器|求解器') { return '建立求解器' }
    if ($s -match '因变量|初始化') { return '初始化' }
    if ($s -match '完成|正在保存|保存模型') { return '收尾' }
    # 0-1% 的建模/网格段：材料名、形成联合体、布尔操作、各种网格操作
    if ($s -match '网格|联合体|布尔|选择|方程|边|单元|点') { return '网格与建模' }
    if ($s -match '^[\x20-\x7E]+$') { return '网格与建模' }
    return $s
}

function Get-StageIndex([string]$stage) {
    $s = Get-StageLabel $stage
    switch -Regex ($s) {
        '准备'     { return 0 }
        '网格'     { return 1 }
        '编译'     { return 2 }
        '建立求解' { return 3 }
        '组装'     { return 4 }
        '分解'     { return 5 }
        '解方程'   { return 6 }
        '收尾'     { return 7 }
        default    { return 4 }
    }
}

# 导出阶段：读驱动写的 progress.txt（done/total/label）
function Get-ExportState($job) {
    $o = @{ Done = -1; Total = -1; Label = '' }
    $txt = Read-FileTailText (Join-Path $job.jobDir 'progress.txt') 4096
    if ([string]::IsNullOrWhiteSpace($txt)) { return $o }
    foreach ($ln in ($txt -split "`r?`n")) {
        if ($ln -match '^done=(\d+)') { $o.Done = [int]$Matches[1] }
        elseif ($ln -match '^total=(\d+)') { $o.Total = [int]$Matches[1] }
        elseif ($ln -match '^unit=(.*)$') { $o.Unit = $Matches[1] }
        elseif ($ln -match '^block=(\d+)') { $o.Block = [int]$Matches[1] }
        elseif ($ln -match '^blocks=(\d+)') { $o.Blocks = [int]$Matches[1] }
        elseif ($ln -match '^label=(.*)$') { $o.Label = $Matches[1] }
    }
    return $o
}

$script:ProgState = @{}
# Separate the time of observation from the time of the last confirmed point.
function Get-RecentEta($job, [string]$series, [double]$done, [double]$total, [datetime]$now, $phaseStart = $null, $completedAt = $null) {
    if ($done -lt 0 -or $total -le 0) { return -1 }
    $points = $series -eq 'sweep-points'
    $at = $now
    if ($points -and $completedAt -and $completedAt -le $now -and $phaseStart -and $completedAt -gt $phaseStart) {
        $at = $completedAt
    }
    $key = [string]$job.jobDir
    $st = $script:ProgState[$key]
    $samePhase = $st -and $st.Series -eq $series -and $st.Start -eq $phaseStart
    if (-not $samePhase -or $st.Total -ne $total -or $done -lt $st.Last -or $now -lt $st.Changed) {
        $baseAt = $at
        $baseValue = $done
        # 连续监视从首点完成起计，去掉首次组装。中途打开窗口可复用首个求解器的日志时间。
        if (-not $samePhase -and $phaseStart -and $phaseStart -le $at -and
            (-not $points -or $done -gt 1)) { $baseAt = $phaseStart; $baseValue = 0.0 }
        $st = @{ Series=$series; Start=$phaseStart; Total=$total; Last=$done; BaseAt=$baseAt; BaseValue=$baseValue
                 Recent=[Collections.Queue]::new(); Saved=$at; Changed=$at }
        $st.Recent.Enqueue(@{At=$at; Value=$done})
        $script:ProgState[$key] = $st
    }
    if ($done -gt $st.Last) { $st.Changed = $at }
    $recent = $st.Recent
    if ($done -gt $st.Last -and ($at - $st.Saved).TotalSeconds -ge 5) {
        $recent.Enqueue(@{At=$at; Value=$done})
        $st.Saved = $at
    }
    # Keep three full intervals for expensive points even if none fit in two minutes.
    $retain = if ($points) { 4 } else { 0 }
    while ($recent.Count -gt $retain -and ($st.Changed - $recent.Peek().At).TotalSeconds -gt 120) { [void]$recent.Dequeue() }
    $st.Last = $done
    if ($done -ge $total) { return 0 }
    $advance = $done - $st.BaseValue
    $wait = ($now - $st.Changed).TotalSeconds
    $span = ($st.Changed - $st.BaseAt).TotalSeconds
    # Use the measured first point until a second one gives a setup-free interval.
    if ($points -and $done -eq 1 -and $phaseStart -and $phaseStart -lt $st.Changed) {
        $advance = 1
        $span = ($st.Changed - $phaseStart).TotalSeconds
    }
    if ($advance -le 0 -or $span + $wait -lt 10) { return -1 }
    # A burst followed by a long factorization can cross the warm-up threshold
    # without another progress event. Sample elapsed time on every poll.
    if ($span -lt 10) { return ($total - $done) * ($span + $wait) / $advance }
    $rate = $span / $advance
    if ($recent.Count -ge 3 -and ($points -or $wait -le 120)) {
        $localSpan = ($st.Changed - $recent.Peek().At).TotalSeconds
        $localRate = $localSpan / ($done - $recent.Peek().Value)
        # Native percentages often jump several times during assembly.
        if ($points -and $localSpan -gt 120 -and $recent.Count -ge 4) { $rate = 0.5 * ($rate + $localRate) }
        elseif ($points -or $series -eq 'solve') { $rate = 0.75 * $rate + 0.25 * $localRate }
        else { $rate = $localRate }
    }
    if ($points) {
        # A single point can take many minutes. Keep counting down instead of
        # treating every second after 120 s as lost throughput on every point.
        $credit = [math]::Min($wait, 0.9 * $rate)
        return ($total - $done) * ($rate + ($wait - $credit) / $advance) - $credit
    }
    $left = ($total - $done) * $rate - $wait
    if ($wait -gt 120 -or $left -le 0) { return ($total - $done) * ($span + $wait) / $advance }
    return $left
}

function Parse-DateOrNull($s) {
    if (-not $s) { return $null }
    try { return [datetime]::Parse([string]$s) } catch { return $null }
}

function Format-PanelParameter([string]$text) {
    if ($text -notmatch '^([^=]+)=(.+)$') { return $text }
    $name = $Matches[1].Trim()
    $value = $Matches[2].Trim()
    # 只换算日志中明确标为米的微小长度，保留其他单位与无单位参数。
    if ($value -cmatch '^([-+\d.eE]+)\s*(?:\(m\)|\[m\]|\s+m)$') {
        $meters = 0.0
        $inv = [Globalization.CultureInfo]::InvariantCulture
        if ([double]::TryParse($Matches[1],'Float',$inv,[ref]$meters) -and [math]::Abs($meters) -lt 1e-4) {
            $value = ($meters * 1e9).ToString('G12',$inv) + ' nm'
        }
    }
    return "$name = $value"
}

# 进度条沿用 COMSOL 原生百分比。能核对扫描点时单独按点估算剩余时间。
function Get-ProgressInfo($job) {
    $phase = Get-JobPhase $job
    $now = Get-Date

    $phaseStart = $null
    if ($phase -eq 'solve') { $phaseStart = Parse-DateOrNull (Get-JobProp $job 'solveStarted') }
    else { $phaseStart = Parse-DateOrNull (Get-JobProp $job 'exportStarted') }
    $totStart = Parse-DateOrNull $job.started
    if (-not $phaseStart -and ($phase -eq 'solve' -or $job.mode -eq 'export')) { $phaseStart = $totStart }

    $elapsed = 0.0
    if ($phaseStart) { $elapsed = [math]::Max(0, ($now - $phaseStart).TotalSeconds) }
    $totalElapsed = $elapsed
    if ($totStart) { $totalElapsed = [math]::Max(0, ($now - $totStart).TotalSeconds) }

    $pct = -1
    $detail = ''
    $stageIdx = -1
    $stageName = ''
    $stageDetail = ''
    $solDone = -1; $solTotal = -1
    $exportDone = -1.0; $exportTotal = 0.0
    $stageOnly = $false
    $roughEta = $false
    $solveError = ''
    $phaseLabel = '导出'
    if ($phase -eq 'solve') {
        $s = Get-SolveLogState $job
        $stageIdx = Get-StageIndex $s.Stage
        $stageName = Get-StageLabel $s.Stage
        $key = [string]$job.jobDir
        if ($s.Eigen) { $script:SolveKinds[$key] = 'eigen' }
        if (-not $script:SolveKinds.ContainsKey($key)) {
            $kind = [string]$job.solveKind
            if (-not $kind) {
                $spec = Read-JobSpec $key
                $counter = $null
                $kind = Get-StudyProgressKind $job.model $spec['study'] ([ref]$counter)
                if ($counter) { $script:SweepCounters[$key] = $counter }
            }
            $script:SolveKinds[$key] = $kind
        }
        $kind = $script:SolveKinds[$key]
        $phaseLabel = '求解'
        if ($kind -eq 'eigen') { $phaseLabel = '特征求解' }
        # Use only COMSOL's percentage for an eigen solve. Nconv is not a denominator.
        $pct = $s.Pct
        $stageOnly = $pct -lt 0 -and $kind -notin @('sweep','eigen')
        if ($stageOnly -and $s.Stage) { $stageName = $s.Stage }
        if ($s.Running) { $detail = $stageName } elseif ($s.Opened) { $detail = '打开模型（大模型要几分钟）' } else { $detail = '启动 comsolbatch' }
        if ($s.Iteration) {
            if (-not $s.Stage) { $stageName = $detail = '特征求解' }
            $detail += ' · ' + $s.Iteration
        }
        if ($s.Param) { $detail = $detail + ' · ' + $s.Param }
        if (-not $s.Running) { $stageName = if ($s.Opened) { '打开模型' } else { '启动 comsolbatch' } }
        $stageDetail = (@($s.Iteration, (Format-PanelParameter $s.Param)) | Where-Object { $_ }) -join '  '
        $solveError = $s.Error
        if ($solveError) {
            $stageName = '求解报错'
            $stageDetail = $solveError
            $detail = '求解报错 · ' + $solveError
        }
    } else {
        $e = Get-ExportState $job
        $solDone = $e.Done; $solTotal = $e.Total
        if ($e.Total -gt 0 -and $e.Done -ge 0) {
            $exportDone = $e.Done; $exportTotal = $e.Total
            $pct = [int][math]::Min(100, [math]::Floor(100.0 * $e.Done / $e.Total))
        }
        if ($e.Unit -eq 'files') { $detail = ('已写 ' + $e.Done + '/' + $e.Total + ' 个文件') }
        elseif ($e.Total -gt 0) { $detail = ('已取 ' + $e.Done + '/' + $e.Total + ' 个解') }
        else { $detail = '打开模型（大模型要几分钟）' }
        if ($e.Label) { $detail = $detail + ' · ' + $e.Label }
        if ($e.Blocks -gt 0 -and $e.Block -gt 0) {
            $fraction = 0
            if ($e.Total -gt 0) { $fraction = [math]::Max(0.0,[math]::Min(1.0,$e.Done/[double]$e.Total)) }
            $exportDone = $e.Block - 1 + $fraction; $exportTotal = $e.Blocks
            $pct = [int][math]::Floor(100.0 * $exportDone / $exportTotal)
        }
        $stageName = '打开模型'
        if ($e.Label -or $e.Total -gt 0 -or $e.Block -gt 0) {
            $stageName = [string]$e.Label
            $blockName = ''
            $blockPos = if ($e.Block -gt 0 -and $e.Blocks -gt 0) { "$($e.Block)/$($e.Blocks)" }
            if ($stageName -match '^(?:(.+) · )?导出块 (\d+/\d+) (.+)$') {
                $stageName = $Matches[1]
                if (-not $blockPos) { $blockPos = $Matches[2] }
                $blockName = $Matches[3]
            }
            if (-not $stageName) { $stageName = [string]$job.recipe }
            if (-not $stageName) { $stageName = '导出数据' }
            $stageName = ($stageName -replace '^\d+[_ ]+','') -replace '^(波长域|特征频率)通用大表$','$1大表'
            $stageDetail = @(if ($blockPos) { '块 ' + $blockPos }; if ($blockName) { $blockName }
                if ($e.Done -ge 0 -and $e.Total -gt 0) {
                    $unit = if ($e.Unit -eq 'files') { '文件' } else { '解' }
                    "$($e.Done)/$($e.Total) $unit"
                }) -join '  '
        }
    }

    if ($stageOnly -or $solveError) { $eta = -1 }
    elseif ($phase -eq 'solve') {
        $counter = if ($kind -eq 'sweep' -and $script:SweepCounters) { $script:SweepCounters[$key] }
        if ($counter) {
            try { $counter.Read((Join-Path $key 'solve.log')) }
            catch { Write-Verbose $_.Exception.Message; $counter = $null }
        }
        $origin = $phaseStart
        if ($pct -gt 0) { $origin = Get-StudyStart $key $phaseStart $now }
        if ($counter -and $counter.Tracking -and $counter.Done -gt 0) {
            $origin = $counter.FirstSolver
            if ($origin -eq [datetime]::MinValue -or $origin -gt $now -or ($phaseStart -and $origin -lt $phaseStart.AddSeconds(-1))) {
                $origin = $phaseStart
            }
            $eta = Get-RecentEta $job 'sweep-points' $counter.Done $counter.Total $now $origin $counter.LastCompletion
        } else {
            $eta = Get-RecentEta $job 'solve' $pct 100 $now $origin
            $roughEta = $eta -gt 0
        }
        # A counter reset or an incomplete point sample must not mask a usable percentage.
        if ($eta -lt 0 -and $pct -gt 0 -and $pct -lt 100 -and $origin -and ($now - $origin).TotalSeconds -ge 10) {
            $eta = ($now - $origin).TotalSeconds * (100 - $pct) / $pct
            $roughEta = $true
        }
    }
    else { $eta = Get-RecentEta $job 'export-blocks' $exportDone $exportTotal $now $phaseStart }

    $phaseNo = 1; $phaseAll = 1
    if ([string]$job.mode -notin @('export','solve-only')) { $phaseAll = 2; if ($phase -eq 'export') { $phaseNo = 2 } }

    $fg = 'Black'; $bg = 'DarkYellow'
    if ($phase -eq 'export') { $bg = 'DarkCyan' }

    return [pscustomobject]@{
        Phase = $phase
        PhaseLabel = $phaseLabel
        SolveError = $solveError
        StageOnly = $stageOnly
        RoughEta = $roughEta
        PhaseNo = $phaseNo
        PhaseAll = $phaseAll
        Pct = $pct
        StageName = $stageName
        StageDetail = $stageDetail
        SampledAt = $now
        StageIdx = $stageIdx
        Detail = $detail
        Elapsed = $elapsed
        TotalElapsed = $totalElapsed
        Eta = $eta
        HasEta = ($eta -ge 0)
        SolDone = $solDone
        SolTotal = $solTotal
        Fg = $fg
        Bg = $bg
    }
}

function Format-TimeLine($info) {
    # 只留剩余时间：已用/总时长由调用方各写一次，不再重复
    if ($info.SolveError) { return '等待求解进程退出' }
    if ($info.StageOnly) { return '剩余时间不可估' }
    if ($info.RoughEta) { return ('求解粗估剩 ' + (Format-Eta $info.Eta)) }
    if ($info.Phase -eq 'export') { return ('导出剩 ' + (Format-Eta $info.Eta)) }
    return ('求解剩 ' + (Format-Eta $info.Eta))
}

function Get-BarSeg([int]$pct, [int]$width, [string]$accent = 'Yellow') {
    # 两段同字形（█），靠颜色区分已完成/未完成——░ 的墨迹贴顶、█ 满格，同一行看着会错位
    if ($width -lt 4) { $width = 4 }
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $fill = [int][math]::Round($width * $pct / 100.0)
    if ((Get-TextWidth '█') -gt 1) {
        return @(@{Text=(' ' * $fill); Color=$accent; Bg=$accent},
                 @{Text=(' ' * ($width-$fill)); Color='DarkGray'; Bg='DarkGray'})
    }
    return @(@{Text=('█' * $fill); Color=$accent},
             @{Text=('█' * ($width-$fill)); Color='DarkGray'})
}
function Get-Bar([int]$pct, [int]$width) {
    # 单色场景（样式 1 的行内条）：未完成留空格，避免半格阴影带来的高低不齐
    if ($width -lt 4) { $width = 4 }
    if ($pct -lt 0) { $pct = 0 }
    if ($pct -gt 100) { $pct = 100 }
    $fill = [int][math]::Round($width * $pct / 100.0)
    return (('█' * $fill) + (' ' * ($width - $fill)))
}

function Format-Eta($sec) {
    if ($sec -lt 0) { return '未知' }
    if ($sec -lt 30) { return '即将完成' }
    return Format-PanelEta $sec '约 '
}

function Get-PhaseTag($info) {
    if ($info.PhaseAll -gt 1) { return ('{0}/{1}：{2}' -f $info.PhaseNo, $info.PhaseAll, $info.PhaseLabel) }
    return $info.PhaseLabel
}

function Get-PctText($info) {
    if ($info.StageOnly) { return '阶段监视' }
    if ($info.Pct -lt 0) { return '  ?%' }
    return ((('{0,3}' -f $info.Pct)) + '%')
}

# 单作业显式选择样式 1 时，保留单行状态条。
function Show-ProgressLine($info, [string]$keys) {
    $progress = if ($info.StageOnly) { '阶段监视' } else { '[' + (Get-Bar $info.Pct 18) + '] ' + (Get-PctText $info) }
    $text = (Get-PhaseTag $info) + ' ' + $progress + ' · 已用 ' + (Format-Elapsed $info.TotalElapsed) + ' · ' + (Format-TimeLine $info) + ' · ' + $info.Detail + ' · ' + $keys
    Show-StatusLine $text $info.Fg $info.Bg
}

# 长任务按累计小时显示。分钟取整仅用于剩余时长，完成时刻使用原始秒数。
function Format-PanelEta([double]$seconds, [string]$marker = '~') {
    if ($seconds -le 0) { return ($marker + '0m') }
    if ($seconds -lt 60) { return ($marker + '<1m') }
    $m = [long][math]::Round($seconds / 60, [MidpointRounding]::AwayFromZero)
    $parts = $marker
    if ($m -ge 1440) { $parts += [string][math]::Floor($m / 1440) + 'd' }
    if (($m % 1440) -ge 60) { $parts += [string][math]::Floor(($m % 1440) / 60) + 'h' }
    if ($m % 60) { $parts += [string]($m % 60) + 'm' }
    return $parts
}

function New-PanelProgressRow($info, [int]$width, [string]$accent) {
    $elapsed = if ($null -ne $info.TotalElapsed) { Format-PanelEta $info.TotalElapsed '+' } else { '+--' }
    $etaMarker = if ($script:WideEtaMarker) { '～' } else { '~' }
    $remaining = '--'
    $finish = '@--:--'
    if ($null -ne $info.Eta -and $info.Eta -ge 0 -and $info.SampledAt -and -not $info.StageOnly -and -not $info.SolveError) {
        $at = [datetime]$info.SampledAt
        $utc = $at.ToUniversalTime()
        if ($info.Eta -lt ([datetime]::MaxValue - $utc).TotalSeconds) {
            $due = $utc.AddSeconds($info.Eta).ToLocalTime()
            $remaining = Format-PanelEta $info.Eta $etaMarker
            $finish = '@' + $due.ToString('HH:mm',[Globalization.CultureInfo]::InvariantCulture)
            $days = ($due.Date - $at.Date).Days
            if ($days -gt 0) {
                $finish += '⁺'
                foreach ($digit in ([string]$days).ToCharArray()) { $finish += '⁰¹²³⁴⁵⁶⁷⁸⁹'[[int]$digit-48] }
            }
        }
    }
    # 为三位小时和两位跨日角标留列；上标在部分控制台占两格。
    $elapsedW = [math]::Max('+999:59:59'.Length,$elapsed.Length)
    $etaW = [math]::Max((Get-TextWidth ($etaMarker + '99d23h59m')),(Get-TextWidth $remaining))
    $finishW = [math]::Max((Get-TextWidth '@00:00⁺¹²'),(Get-TextWidth $finish))
    $space = $width - $elapsedW - $etaW - $finishW
    $label = if ($info.StageOnly) { '阶段监视' } elseif ($info.Pct -lt 0) {
        if ($info.Idle) { '--' } else { '等待读数' }
    }
    $minMeter = if ($label) { Get-TextWidth $label } else { 4 }
    # 九格容得下四格进度条、空格和百分比。窄窗先缩条，再收紧间距。
    $gapW = [int][math]::Max(1,[math]::Min(3,[math]::Floor(($space - 9) / 3)))
    $meterW = $space - 3 * $gapW
    if ($meterW -lt $minMeter) {
        $elapsedW = $elapsed.Length
        $etaW = Get-TextWidth $remaining
        if ($remaining.StartsWith('～') -and $width -lt ($elapsedW + $etaW + (Get-TextWidth $finish) + 3 * $gapW + ([string]$info.Pct).Length + 1)) {
            $remaining = $remaining.Replace('～','~')
            $etaW = Get-TextWidth $remaining
        }
        $meterW = [math]::Max(0,$width - $elapsedW - $etaW - (Get-TextWidth $finish) - 3 * $gapW)
    }
    $gap = ' ' * $gapW
    $meter = @()
    if ($label) {
        $meter += @{Text=(Cut-Text $label $meterW); Color='Gray'}
    } else {
        $pct = '{0,3}%' -f $info.Pct
        if ($meterW -lt 4) { $pct = $pct.TrimStart() }
        if ($meterW -ge 9) {
            $meter = @(Get-BarSeg $info.Pct ($meterW - 5) $accent)
            $meter += @{Text=' '; Color='Gray'}
        }
        $meter += @{Text=(Cut-Text $pct $meterW); Color=$accent}
    }
    $row = Pad-Row $meter $meterW
    $row += @{Text=($gap + (Pad-Text $elapsed $elapsedW) + $gap); Color='Gray'}
    $row += @{Text=((Pad-Text $remaining $etaW) + $gap); Color='White'}
    $row += @{Text=$finish; Color=$accent}
    return ,$row
}

# 每两行正文之间留一行，矮窗按整框可用高度收起空行。
function New-JobProgressPanel($job, [int]$ord, [int]$total, [string]$keys, [int]$gaps = 4) {
    $name = [string]$job.displayName
    if (-not $name -and $job.model) {
        $name = Get-ResultModelName @{BaseName=[IO.Path]::GetFileNameWithoutExtension($job.model); FullName=$job.model}
    }
    $stamp = [regex]::Match($name,'(?<!\d)(?:19|20)\d{10}(?:\d{2})?(?!\d)')
    if ($stamp.Success) {
        $tail = $name.Substring($stamp.Index+$stamp.Length).TrimStart([char[]]' _-')
        if ($tail) { $name = $tail }
    }

    $width = [math]::Max(0,(Get-BoxWidth 0) - 4)
    $border = 'DarkGray'
    $accent = 'Gray'
    $chain = ''
    if ($job.status -eq 'running') {
        $info = Get-ProgressInfo $job
        $border = $info.Bg
        $accent = if ($info.Phase -eq 'solve') { 'Yellow' } else { 'Cyan' }
        $title = '{0} {1}/{2}' -f $info.PhaseLabel,$info.PhaseNo,$info.PhaseAll
        $stage = $info.StageName
        if ($info.RoughEta) { $stage += ' · 粗估' }
        $detail = $info.StageDetail
        if ($job.cancelMessage) { $detail = ($job.cancelMessage + '  ' + $detail).Trim(); $accent = 'Yellow' }
        if ($info.SolveError) { $accent = $border = 'Red' }
        if ($script:PStyle -eq '3' -and $info.Phase -eq 'solve' -and -not $info.StageOnly) {
            $names = @('准备','网格','编译','求解器','组装','分解','解方程','收尾')
            $steps = for ($i = 0; $i -lt $names.Count; $i++) {
                $mark = if ($i -lt $info.StageIdx) { '√' } elseif ($i -eq $info.StageIdx) { '▸' } else { '·' }
                $mark + $names[$i]
            }
            $chain = $steps -join '  '
        }
    } else {
        $info = @{ Idle=$true; Pct=-1; Eta=-1; TotalElapsed=$job.duration }
        $detail = ''
        switch ($job.status) {
            'done'   { $stage = '已完成'; $accent = 'Green'; $info.Pct = 100 }
            'failed' { $stage = '失败'; $detail = ("$($job.exitcode) $($job.solveError)").Trim(); $accent = 'Red' }
            'killed' { $stage = '已终止'; $accent = 'Yellow' }
            default  { $stage = '等待调度'; $detail = $job.waitReason }
        }
        $title = '作业状态'
        $border = $accent
    }

    $rows = @(,(New-PanelProgressRow $info $width $accent))
    $stageRow = @(@{Text=$stage; Color=$accent})
    if ($detail) {
        $stageW = [math]::Min([math]::Max(10,(Get-TextWidth $stage)),[math]::Max(4,[int]($width/2)))
        $stageRow[0].Text = Pad-Text (Cut-Text $stage $stageW) $stageW
        $stageRow += @{Text=' | '; Color='DarkGray'}
        $stageRow += @{Text=$detail; Color='Gray'}
    }
    $rows += ,$stageRow
    if ($chain) { $rows += @{Text=$chain; Color=$accent} }
    $rows += @{Text=(Cut-Text $name $width -KeepEnd); Color='Gray'}
    $rows += @{Text=$keys; Color='Gray'}
    $spaced = @()
    for ($i = 0; $i -lt $rows.Count; $i++) {
        if ($i -gt 0 -and $i -le $gaps) { $spaced += @{Text=''; Color=$border} }
        $spaced += ,$rows[$i]
    }
    return ,(New-BoxDisplay $title $spaced $border "#$ord/$total" 2 $accent)
}

function New-ProgressPage($jobs, [int]$height, [string]$keys) {
    $bodyRows = if ($script:PStyle -eq '3') { 5 } else { 4 }
    $hasPlacement = @($jobs | Where-Object cpuPlacement).Count -gt 0
    $compactHeight = $bodyRows + 2 + 2 * [int]$hasPlacement
    $gaps = [int][math]::Max(0,[math]::Min($bodyRows - 1,$height - 1 - $compactHeight))
    $panelHeight = $compactHeight + $gaps
    $perPage = [int][math]::Max(1, [math]::Floor(($height - 1) / $panelHeight))
    $pages = [int][math]::Ceiling($jobs.Count / $perPage)
    $script:BatchPage = [math]::Max(0,[math]::Min($pages - 1, $script:BatchPage))
    if ($pages -gt 1) { $keys = ('[PgUp/PgDn] 翻页 {0}/{1}   ' -f ($script:BatchPage + 1),$pages) + $keys }
    $first = $script:BatchPage * $perPage
    $frame = @()
    for ($i = $first; $i -lt [math]::Min($jobs.Count, $first + $perPage); $i++) {
        if ($jobs[$i].cpuPlacement) {
            $w = Get-BoxWidth 0
            $line = '  ' + (Pad-Text (Cut-Text ('✓ CPU ' + $jobs[$i].cpuPlacement) $w) $w) + '  '
            $frame += @{ Text=$line; Segs=@(@{Text=$line; Color='DarkCyan'}) }
            $blank = ' ' * ($w + 4)
            $frame += @{ Text=$blank; Segs=@(@{Text=$blank; Color='DarkCyan'}) }
        }
        $frame += (New-JobProgressPanel $jobs[$i] ($i + 1) $jobs.Count $keys $gaps)
    }
    return ,$frame
}

function Write-CpuPlacementLine($job) {
    if (-not $job.cpuPlacement) { return }
    if (-not $script:CpuLineSeen) { $script:CpuLineSeen = @{} }
    $signature = ([string]$job.phase) + '|' + $job.cpuPlacement
    if ($script:CpuLineSeen[$job.jobDir] -eq $signature) { return }
    $script:CpuLineSeen[$job.jobDir] = $signature
    if (-not $script:IsRedirected -and [Console]::CursorLeft -gt 0) { Write-Host '' }
    Write-Host ('  ✓ CPU ' + $job.cpuPlacement) -ForegroundColor DarkCyan
    Write-Host ''
}

function Write-JobProgressLog($job, $info) {
    Write-CpuPlacementLine $job
    $sig = $info.Phase + '|' + [math]::Floor($info.Pct / 10)
    if ($info.StageOnly -or $info.SolveError) { $sig = $info.PhaseLabel + '|' + $info.Detail }
    if ($script:JobLogSig[$job.jobDir] -eq $sig) { return }
    $script:JobLogSig[$job.jobDir] = $sig
    Write-Host ('  [' + (Get-JobName $job) + '] ' + (Get-PhaseTag $info) + ' ' + (Get-PctText $info) + ' · ' + $info.Detail + ' · 已用 ' + (Format-Elapsed $info.TotalElapsed) + ' · ' + (Format-TimeLine $info))
}

function Show-BatchProgress($jobs) {
    $keys = if ($script:WatchOnly) { '[Q] 退出只读监视' } else { '[Q] 退出监视   [K] 终止作业' }
    if (-not ($script:IsRedirected -or $script:BatchTextMode)) {
        try {
            if ($jobs.Count -eq 1 -and $jobs[0].status -eq 'running' -and $script:PStyle -eq '1') {
                Write-CpuPlacementLine $jobs[0]
                Show-ProgressLine (Get-ProgressInfo $jobs[0]) $keys
            } else {
                $height = [math]::Min([Console]::WindowHeight, [Console]::BufferHeight)
                Write-LiveFrame (New-ProgressPage $jobs $height $keys)
            }
            return
        } catch {
            Clear-LiveBox
            $script:BatchTextMode = $true
            Write-Host '  控制台无法定位光标，改用作业状态日志。'
        }
    }
    foreach ($job in $jobs) {
        if ($job.status -eq 'running') { Write-JobProgressLog $job (Get-ProgressInfo $job) }
        elseif ($script:WatchOnly -and $job.status -ne 'pending' -and $script:JobLogSig[$job.jobDir] -ne $job.status) {
            $label = @{done='已完成'; failed='失败'; killed='已终止'}[[string]$job.status]
            Write-Host ('  [' + (Get-JobName $job) + '] ' + $label + ' ' + $job.exitcode + ' ' + $job.solveError)
            $script:JobLogSig[$job.jobDir] = $job.status
        }
    }
}

function Get-SolveErrorLine($job, [string]$RecentLog, [switch]$Final) {
    # Match diagnostic headers, never model names, estimates, or LinErr table columns.
    $pattern = '^[ \t]*(?:/\*+[ \t]*(?:错误|error)[ \t]*\*+/|(?:fatal error|error|exception|错误|异常)[ \t]*[:：]|(?:java\.[\w.]+(?:Exception|Error)|com\.comsol\.[\w.]+Exception)\b|Failed to find a solution\b|Out of memory\b|未能找到解|内存不足)'
    if ($Final) {
        # Stream from the beginning: COMSOL can save a partial solution and write a long trailer.
        foreach ($name in 'solve.log','solve.err','solve.out') {
            $path = Join-Path $job.jobDir $name
            if (-not [IO.File]::Exists($path)) { continue }
            $encodings = @('UTF8')
            if ($name -ne 'solve.log' -and [Text.Encoding]::Default.CodePage -ne 65001) { $encodings += 'Default' }
            foreach ($encoding in $encodings) {
                $hit = Select-String -LiteralPath $path -Encoding $encoding -Pattern $pattern -Context 0,6 | Select-Object -First 1
                if ($hit) {
                    $lines = @($hit.Line) + @($hit.Context.PostContext)
                    # A native diagnostic may have an ASCII header and localized ANSI body.
                    if ($encoding -eq 'UTF8' -and $encodings.Count -gt 1 -and ($lines -join '').Contains([char]0xfffd)) { continue }
                    return (Format-SolveError $lines)
                }
            }
        }
    } else {
        $sources = @($RecentLog, (Read-FileTailText (Join-Path $job.jobDir 'solve.err') 8192 -Native))
        if (-not $RecentLog) { $sources += Read-FileTailText (Join-Path $job.jobDir 'solve.out') 16384 -Native }
        foreach ($source in $sources) {
            if (-not $source) { continue }
            $hit = [regex]::Match($source,'(?im)' + $pattern)
            if ($hit.Success) {
                $lines = $source.Substring($hit.Index) -split '\r?\n',8
                return (Format-SolveError $lines)
            }
        }
    }
    return ''
}

function Format-SolveError($lines) {
    $message = @()
    foreach ($line in $lines) {
        $value = ([string]$line).Trim()
        if (-not $value) { if ($message.Count) { break }; continue }
        if ($value -match '^/\*+.*\*+/$') { continue }
        if ($value -match '^(?:正在保存|保存时间|总时间|Saving |Save time|Total time|[- \t]*(?:当前进度|Current progress)[:：])') { break }
        $message += $value
        if ($message.Count -ge 3) { break }
    }
    if (-not $message.Count) { return 'COMSOL 报错，详见求解日志' }
    $text = $message -join ' '
    if ($text.Length -le 512) { return $text }
    # Native exceptions often put the OS explanation after a long file path.
    return ($text.Substring(0,252) + ' … ' + $text.Substring($text.Length - 256))
}

# COMSOL writes these two files next to its batch output. Keep their bytes in the owning job.
function Move-SolvedBatchFiles($job, [switch]$Historical) {
    if ($job.mode -notin @('solve','solve-only')) { return }
    $marker = [IO.Path]::Combine($job.jobDir,'solved')
    if (-not [IO.File]::Exists($marker)) { return }
    try {
        $saved = Get-JobSolvedPath $job
        if (-not $saved -or [IO.Path]::GetExtension($saved) -ne '.mph' -or -not [IO.File]::Exists($saved)) { return }
        if ($Historical) {
            # An old queue entry must not claim a later run's model or recovery pointer.
            if ([IO.File]::Exists($saved + '.lock')) { return }
            $finished = [IO.File]::GetLastWriteTimeUtc($marker)
            foreach ($file in $saved,($saved + '.status'),($saved + '.recovery')) {
                if ([IO.File]::Exists($file) -and [IO.File]::GetLastWriteTimeUtc($file) -gt $finished) { return }
            }
            $statusFile = $saved + '.status'
            if (-not [IO.File]::Exists($statusFile)) { $statusFile = [IO.Path]::Combine($job.jobDir,'solve.status') }
            if ((Read-FileTailText $statusFile 4096) -notmatch '(?im)^[ \t]*(?:(?:status|状态)[ \t]*[:：=][ \t]*)?Done\b') { return }
        }
        foreach ($ext in 'status','recovery') {
            $source = $saved + '.' + $ext
            if (-not [IO.File]::Exists($source)) { continue }
            $dest = [IO.Path]::Combine($job.jobDir,('solve.' + $ext))
            [IO.File]::Move($source,$dest)
        }
    } catch {
        # A busy file or an existing archive stays in place. Resume can retry without overwriting.
        Write-Warning ('求解已保存，批处理辅助文件归档未完成 ' + $saved + ' · ' + $_.Exception.GetBaseException().Message)
    }
}

function Test-SolveOk($job) {
    $dir = $job.jobDir
    $marker = Join-Path $dir 'solve.exit'
    $code = $null
    if ([IO.File]::Exists($marker)) {
        $value = 0
        if ([int]::TryParse([IO.File]::ReadAllText($marker).Trim(),[ref]$value)) {
            $code = $value
            Set-JobProp $job 'solveExitCode' $code
        }
    }
    $diagnostic = Get-SolveErrorLine $job -Final
    $solved = Get-JobSolvedPath $job
    $state = if ($solved) { Read-FileTailText ($solved + '.status') 4096 } else { '' }
    if (-not $state -and [IO.File]::Exists((Join-Path $dir 'solved'))) {
        $state = Read-FileTailText (Join-Path $dir 'solve.status') 4096
    }
    if (-not $diagnostic -and $state -match '(?im)^[ \t]*(?:(?:status|状态)[ \t]*[:：=][ \t]*)?(?:failed|failure|error|aborted|cancelled|canceled|失败|错误|已取消)\b[^\r\n]*') {
        $diagnostic = $Matches[0].Trim()
    }
    $monitorError = Join-Path $dir 'solve.monitor-error'
    if (-not $diagnostic -and [IO.File]::Exists($monitorError)) { $diagnostic = [IO.File]::ReadAllText($monitorError).Trim() }
    if ($null -ne $code -and $code -ne 0 -and -not $diagnostic) {
        $diagnostic = (Read-FileTailText (Join-Path $dir 'solve.err') 2048 -Native).Trim()
        if ($diagnostic) { $diagnostic = ($diagnostic -split '\r?\n')[-1] }
        else { $diagnostic = 'comsolbatch 异常退出' }
    }
    if ($diagnostic) {
        Set-JobProp $job 'solveError' $diagnostic
        return 'solve-error'
    }
    # Old workers have no exit recorder. Only their original completion evidence is available.
    if ($null -eq $code -and ($job.solveExitExpected -or [IO.File]::Exists($marker) -or
        (Select-String -LiteralPath (Join-Path $dir 'launch-solve.txt') -Pattern '^exitfile=solve\.exit$' -Quiet -ErrorAction SilentlyContinue))) {
        Set-JobProp $job 'solveError' '缺少有效的 comsolbatch 退出码，无法确认求解完成'
        return 'solve-error'
    }
    if (-not $solved) { return 'solve-no-spec' }
    if (-not [IO.File]::Exists($solved) -or ([IO.FileInfo]::new($solved)).Length -eq 0) { return 'solve-no-output' }
    $tail = Read-FileTailText (Join-Path $dir 'solve.log') 8192
    if ($state -match '(?im)^[ \t]*(?:(?:status|状态)[ \t]*[:：=][ \t]*)?Done\b' -or $tail -match '(?im)^[ \t]*(?:总时间|Total time)[ \t]*[:：]') { return '' }
    return 'solve-incomplete'
}

function Write-JobEvent($job, [string]$eventName, [string]$reason = '') {
    # Callers hold the queue transaction. Never let diagnostics change job state.
    try {
        $group = $null
        if ($null -ne $job.cpuGroup) { $group = 'G' + $job.cpuGroup }
        elseif ($job.cpuPlacement -match '^G0 · 单组') { $group = 'G0' }
        $entry = [ordered]@{
            schema=1; time=[datetimeoffset]::Now.ToString('o'); event=$eventName
            cli=$script:CliVersion; job=(Get-JobName $job); batch=$job.cpuBatchId; mode=$job.mode
            phase=$job.phase; status=$job.status; reason=$reason
            worker_pid=$job.pid; worker_start_utc=$job.workerStartUtc; group=$group
            requested_group=$job.requestedCpuGroup; requested_cores=$job.cores
            solve_exit_code=$job.solveExitCode; exit_code=$job.exitcode
        }
        $line = (ConvertTo-Json -InputObject $entry -Compress) + [Environment]::NewLine
        [IO.File]::AppendAllText((Join-Path $job.jobDir 'events.jsonl'),$line,[Text.UTF8Encoding]::new($false))
    } catch { Write-Verbose $_.Exception.Message }
}

function Set-JobWaitReason($job, [string]$reason) {
    if ($job.waitReason -eq $reason) { return }
    Set-JobProp $job 'waitReason' $reason
    Write-JobEvent $job 'waiting' $reason
}

function Start-SolvePhase($job) {
    if ($job.comsolBatch) { $comsolBatch = $job.comsolBatch }
    Set-JobPhase $job 'solve'
    $spec = Read-JobSpec $job.jobDir
    $solved = Get-JobSolvedPath $job
    $model = [string]$spec['model']
    $study = [string]$spec['study']
    $solvedDir = Split-Path -Parent $solved
    if (-not (Test-Path -LiteralPath $solvedDir)) { New-Item -ItemType Directory -Path $solvedDir -Force | Out-Null }
    if ([IO.File]::Exists($solved) -or [IO.File]::Exists($solved + '.recovery') -or [IO.File]::Exists($solved + '.status') -or
        [IO.Path]::GetFullPath($model) -eq [IO.Path]::GetFullPath($solved)) {
        $job.status = 'failed'
        Set-JobProp $job 'exitcode' 'solve-output-exists'
        return
    }
    $logF = Join-Path $job.jobDir 'solve.log'
    $argList = @('-inputfile', ('"' + $model + '"'), '-outputfile', ('"' + $solved + '"'),
                 '-batchlog', ('"' + $logF + '"'), '-batchlogout', '-alivetime', '5')
    if (-not [string]::IsNullOrWhiteSpace($study)) { $argList += @('-study', ('"' + $study + '"')) }
    if ($job.cores -gt 0) { $argList += @('-np', [string]$job.cores) }
    $launchInfo = @(
        ('time=' + (Get-Date).ToString('o'))
        ('comsolbatch=' + $comsolBatch)
        ('args=' + ($argList -join ' '))
        'exitfile=solve.exit'
        ('driver_version=' + $script:ExpectedDriverVersion)
        ('jobdir=' + $job.jobDir)
    ) -join "`r`n"
    $launchFile = Join-Path $job.jobDir 'launch-solve.txt'
    if (-not (Test-Path -LiteralPath $comsolBatch)) {
        $job.status = 'failed'
        Set-JobProp $job 'exitcode' 'no-comsolbatch'
        return
    }
    try {
        foreach ($name in 'solve.log','solve.out','solve.err','solve.exit','solve.exit.tmp','solve.monitor-error') {
            [IO.File]::Delete((Join-Path $job.jobDir $name))
        }
        [IO.File]::WriteAllText($launchFile,$launchInfo)
        $runner = Join-Path $ScriptDir 'driver\Invoke-BatchSolve.ps1'
        if ($job.pinnedDriver -and [IO.Directory]::Exists($job.pinnedDriver)) {
            $runner = Join-Path $job.pinnedDriver 'Invoke-BatchSolve.ps1'
        }
        $shell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $options = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"' + $runner + '"'),'-LaunchFile',('"' + $launchFile + '"'))
        $start = @{ FilePath=$shell; ArgumentList=$options; WindowStyle='Hidden'; WorkingDirectory=$job.jobDir; PassThru=$true }
        $proc = Start-CpuWorker $job $start $launchFile $q
        Set-JobProp $job 'solveExitExpected' $true
    } catch {
        try { Add-Content -LiteralPath (Join-Path $job.jobDir 'launch-solve.txt') -Value ('start-error=' + $_.Exception.Message) -Encoding UTF8 } catch { }
        Set-JobProp $job 'exitcode' 'launch-error'
        $job.status = 'failed'
        return
    }
    $job.pid = $proc.Id
    try { Set-JobProp $job 'workerStartUtc' ($proc.StartTime.ToUniversalTime().ToString('o')) }
    catch { Set-JobProp $job 'workerStartUtc' '' }
    if (-not $job.started) { Set-JobProp $job 'started' (Get-Date).ToString('o') }
    Set-JobProp $job 'solveStarted' ([string]$job.started)
    Set-JobProp $job 'exportStarted' ''
    $job.status = 'running'
    Write-JobEvent $job 'started'
}

function Start-OneJob($job, $queue) {
    # 分派：需要求解且还没有解 -> 先 comsolbatch；否则直接进导出
    $hasSolvedMarker = Test-Path -LiteralPath (Join-Path $job.jobDir 'solved')
    $solvedPath = Get-JobSolvedPath $job
    $hasSolvedFile = $false
    if ($solvedPath) { $hasSolvedFile = Test-Path -LiteralPath $solvedPath }
    if ([string]$job.mode -eq 'export') {
        Set-JobPhase $job 'export'
        Start-ExportPhase $job
        return
    }
    if ($job.mode -eq 'solve-only' -and $hasSolvedMarker) {
        if ($hasSolvedFile) {
            Invoke-AutoArchive $job $queue
            $job.status = 'done'
        }
        else { $job.status = 'failed'; Set-JobProp $job 'exitcode' 'solve-no-output' }
        return
    }
    if ($hasSolvedMarker -and $hasSolvedFile) {
        # 上一轮已经算完（例如导出阶段失败过）：直接重跑导出
        Move-SolvedBatchFiles $job -Historical
        Invoke-AutoArchive $job $queue
        Set-JobPhase $job 'export'
        Start-ExportPhase $job
        return
    }
    Start-SolvePhase $job
}

function Start-JobDriver($dir) {
    $spec = Join-Path $dir 'job.properties'
    if (-not (Test-Path -LiteralPath $spec)) { throw ('作业缺少 job.properties: ' + $dir) }
    $csPath = Resolve-Comsol $ComsolPath
    $rootNow = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $csPath))
    $javaNow = Join-Path $rootNow 'java\win64\jre\bin\java.exe'
    $cpNow   = (Join-Path $rootNow 'plugins\*') + ';' + (Join-Path $ScriptDir 'driver')
    $logNow  = Join-Path $dir 'driver.log'
    $inner = '"' + $javaNow + '" ' + (Get-HeapArg) + ' -cp "' + $cpNow + '" ExportDriver "' + $spec + '" > "' + $logNow + '" 2>&1'
    $proc = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = ('cmd.exe /c "' + $inner + '"') }
    if ($proc.ReturnValue -ne 0) { throw ('启动失败, 返回码 ' + $proc.ReturnValue) }
    return $proc.ProcessId
}

# ---------------- 主流程 ----------------


if ($Help) { Show-Help; exit 0 }
. (Join-Path $ScriptDir 'driver\CpuPlacement.ps1')
if ($CpuCheck) { Test-CpuPlacement; exit 0 }

if ($Modules) { Show-Modules; exit 0 }
if ($Setup) { Start-Setup; exit 0 }

$script:HandoffStates = @{}
function Initialize-HandoffStates($queue, [switch]$Recover) {
    foreach ($prior in $queue) {
        if ($Recover -and $prior.status -in @('done','failed')) { Move-SolvedBatchFiles $prior -Historical }
        if ($prior.status -in @('done','failed','killed') -and $prior.resultDir) {
            # 正常提交只看活动作业。显式续跑时再修复上次中断的历史交接。
            if (-not $Recover -or -not [IO.Directory]::Exists($prior.jobDir) -or [IO.File]::Exists([IO.Path]::Combine($prior.jobDir,'handoff'))) {
                $script:HandoffStates[$prior.jobDir] = $prior.status
            }
        }
    }
}

function Write-Handoff($q) {
    $changedBatches = @{}
    $changes = @()
    foreach ($job in $q) {
        if (-not $job.resultDir) { continue }
        if ($script:HandoffStates[$job.jobDir] -ceq $job.status) { continue }
        $changes += $job
        if ($job.batchDir -and $job.batchDir -ne $job.resultDir) { $changedBatches[$job.batchDir] = $true }
        $dir = [string]$job.resultDir
        $manifest = Join-Path $dir 'EXPORT_MANIFEST.md'
        if ($job.status -in @('failed','killed','done')) {
            $jobPath = [IO.Path]::GetFullPath([string]$job.jobDir)
            $render = [IO.Path]::GetFullPath((Join-Path $jobPath 'render-work'))
            $jobParent = [IO.Path]::GetDirectoryName($jobPath)
            $safeJob = $job.resultDir -and $jobPath -eq [IO.Path]::GetFullPath((Join-Path ([string]$job.resultDir) 'log'))
            if (-not $safeJob -and $Root) { $safeJob = $jobParent -eq [IO.Path]::GetFullPath((Join-Path $Root 'results')) }
            if (-not $safeJob -and $ScriptDir) { $safeJob = $jobParent -eq [IO.Path]::GetFullPath((Join-Path $ScriptDir 'logs')) }
            if ($safeJob -and
                [IO.Path]::GetDirectoryName($render) -eq $jobPath -and [IO.Directory]::Exists($render)) {
                try { Remove-Item -LiteralPath $render -Recurse -Force } catch { Write-Warning ('渲染临时目录待清理 ' + $render) }
            }
            if ($job.status -ne 'done' -and [IO.Directory]::Exists($dir)) {
                foreach ($pattern in 'csv-*.part','solver-history-*.part') {
                    foreach ($part in [IO.Directory]::EnumerateFiles($dir,$pattern)) {
                        try { [IO.File]::Delete($part) } catch { Write-Warning ('未完成产物待清理 ' + $part) }
                    }
                }
            }
        }
        if ($job.mode -eq 'solve-only' -and $job.status -eq 'done' -and -not [IO.File]::Exists($manifest)) {
            Write-ManifestText $manifest @('# 仅求解', '', '- 状态 done', ('- 模型 ' + $job.model),
                ('- 已求解模型 ' + $job.solvedFile), '- 导出 未请求', ('- 日志 ' + $job.jobDir))
        }
        if ($job.status -in @('failed','killed') -and -not [IO.File]::Exists($manifest)) {
            [IO.Directory]::CreateDirectory($dir) | Out-Null
            $lines = @('# Export manifest', '', ('- 状态 ' + $job.status), ('- 作业 ' + (Get-JobName $job)),
                       ('- 模型 ' + $job.model), ('- 配方 ' + $job.recipe), ('- 阶段 ' + $job.phase),
                       ('- 退出原因 ' + $job.exitcode), ('- 诊断目录 ' + $job.jobDir))
            if ($null -ne $job.solveExitCode) { $lines += '- comsolbatch 退出码 ' + $job.solveExitCode }
            if ($job.solveError) { $lines += '- 求解报错 ' + $job.solveError }
            $lines += @('', '## 已落盘文件', '')
            $files = @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Extension -in @('.csv','.png','.txt','.log') })
            if ($files.Count) { $lines += @($files | ForEach-Object { '- ' + $_.Name + ' · ' + $_.Length + ' bytes' }) }
            else { $lines += '- 无已完成产物' }
            $spec = Join-Path $job.jobDir 'job.properties'
            if ([IO.File]::Exists($spec)) { $lines += @('', '## 作业规格', '', '~~~~text') + [IO.File]::ReadAllLines($spec) + @('~~~~') }
            Write-ManifestText $manifest $lines
        }
    }
    $batches = @($q | Where-Object { $_.batchDir -and $changedBatches.ContainsKey($_.batchDir) } | Group-Object -Property batchDir)
    foreach ($batch in $batches) {
        $lines = @('# Batch export manifest', '', '| 作业 | 状态 | 交付清单 |', '|---|---|---|')
        foreach ($job in $batch.Group) {
            $leaf = Split-Path -Leaf $job.resultDir
            $link = '待交付'
            if ([IO.File]::Exists((Join-Path $job.resultDir 'EXPORT_MANIFEST.md'))) { $link = '[EXPORT_MANIFEST.md](<' + $leaf + '/EXPORT_MANIFEST.md>)' }
            $lines += ('| ' + $leaf + ' | ' + $job.status + ' | ' + $link + ' |')
        }
        [IO.Directory]::CreateDirectory($batch.Name) | Out-Null
        Write-ManifestText (Join-Path $batch.Name 'EXPORT_MANIFEST.md') $lines
    }
    foreach ($job in $changes) {
        if ($job.status -in @('done','failed','killed') -and [IO.Directory]::Exists($job.jobDir)) {
            $marker = Join-Path $job.jobDir 'handoff'
            if (-not [IO.File]::Exists($marker)) {
                $reason = if ($job.status -eq 'failed') { (@($job.cpuPlacementError,$job.solveError,$job.exitcode) | Where-Object { $_ }) -join ' · ' }
                Write-JobEvent $job $job.status $reason
            }
            [IO.File]::WriteAllText($marker, [string]$job.status)
        }
        $script:HandoffStates[$job.jobDir] = $job.status
    }
}

function Write-ManifestText($path, $lines) {
    $content = ($lines -join [Environment]::NewLine) + [Environment]::NewLine
    if ([IO.File]::Exists($path) -and [IO.File]::ReadAllText($path) -ceq $content) { return }
    $tmp = $path + '.tmp'
    [IO.File]::WriteAllText($tmp,$content)
    if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp,$path,[Management.Automation.Language.NullString]::Value) }
    else { [IO.File]::Move($tmp,$path) }
}

function Save-Queue($q) {
    $jsonText = ConvertTo-Json -InputObject @($q) -Depth 6
    $qDir = Split-Path -Parent $QueueFile
    if (-not (Test-Path -LiteralPath $qDir)) { New-Item -ItemType Directory -Path $qDir -Force | Out-Null }
    if (-not $script:QueueRecovered -and $script:SavedQueueJson -ceq $jsonText) { return }
    $tmp = $QueueFile + '.tmp'
    $stream = [IO.File]::Open($tmp, 'Create', 'Write', 'None')
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($jsonText)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    if ([IO.File]::Exists($QueueFile)) {
        for ($attempt = 0; ; $attempt++) {
            try {
                if ($script:QueueRecovered) { [IO.File]::Replace($tmp, $QueueFile, [Management.Automation.Language.NullString]::Value) }
                else { [IO.File]::Replace($tmp, $QueueFile, ($QueueFile + '.bak')) }
                break
            } catch {
                # 某些外部读取器短暂禁止替换文件。
                $code = $_.Exception.GetBaseException().HResult -band 0xffff
                if ($attempt -ge 9 -or $code -notin @(5,32,33)) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    } else { [IO.File]::Move($tmp, $QueueFile) }
    $script:QueueRecovered = $false
    $script:SavedQueueJson = $jsonText
    Write-Handoff $q
}

function Clear-JobLock($job) {
    # 导出使用 loadCopy，求解写专属输出。输入模型旁的锁属于打开该模型的程序。
    if ($job.model -and [IO.File]::Exists(([string]$job.model + '.lock'))) { return '输入模型有外部锁，已保留' }
    return '无输入锁'
}

function Start-ExportPhase($job) {
    if ($job.comsolBatch) {
        $comsolRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $job.comsolBatch))
        $javaExe = Join-Path $comsolRoot 'java\win64\jre\bin\java.exe'
    }
    if ($job.driverDir) { $driverDir = $job.driverDir }
    if ($job.pinnedDriver -and [IO.Directory]::Exists($job.pinnedDriver)) { $driverDir = $job.pinnedDriver }
    Set-JobPhase $job 'export'
    $logFile = Join-Path $job.jobDir 'driver.log'
    $errFile = Join-Path $job.jobDir 'driver.err'
    $cp = (Join-Path $comsolRoot 'plugins\*') + ';' + $driverDir
    # 更新没覆盖到 driver 时这里会看出来：class 里的版本串和脚本期望的不一致
    $drvVer = Get-DriverClassVersion $driverDir
    if ($drvVer -ne $script:ExpectedDriverVersion) {
        Write-Host ''
        $drvMsg = '  [警告] driver 目录不是最新：class 版本 ' + $drvVer + '，期望 ' + $script:ExpectedDriverVersion + '。请重跑 update.bat（或手动覆盖 script\driver）'
        Write-Host $drvMsg -ForegroundColor Yellow
    }
    $opts = @(Get-HeapArg $job)
    if ($job.cores -gt 0) { $opts += '-XX:ActiveProcessorCount=' + $job.cores }
    $driverArgs = '-Dfile.encoding=UTF-8 -Dsun.stdout.encoding=UTF-8 -Dsun.stderr.encoding=UTF-8 -Dstdout.encoding=UTF-8 -Dstderr.encoding=UTF-8 -cp "' + $cp + '" ExportDriver "' + (Join-Path $job.jobDir 'job.properties') + '"'
    $argStr = ($opts + $driverArgs) -join ' '
    # 启动前把实际用的路径写进 launch.txt，出问题能查
    $launchInfo = @(
        ('time=' + (Get-Date).ToString('o'))
        ('java=' + $javaExe)
        ('java_exists=' + (Test-Path -LiteralPath $javaExe))
        ('cp=' + $cp)
        ('args=' + $argStr)
        ('jobdir=' + $job.jobDir)
    ) -join "`r`n"
    try {
        [System.IO.File]::WriteAllText((Join-Path $job.jobDir 'launch.txt'), $launchInfo, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    if (-not (Test-Path -LiteralPath $javaExe)) {
        $job.status = 'failed'
        Set-JobProp $job 'exitcode' 'no-java'
        return
    }
    try {
        $start = @{ FilePath=$javaExe; ArgumentList=$argStr; RedirectStandardOutput=$logFile; RedirectStandardError=$errFile
                    WindowStyle='Hidden'; WorkingDirectory=$job.jobDir; PassThru=$true }
        $proc = Start-CpuWorker $job $start (Join-Path $job.jobDir 'launch.txt') $q
    } catch {
        try { Add-Content -LiteralPath (Join-Path $job.jobDir 'launch.txt') -Value ('start-error=' + $_.Exception.Message) -Encoding UTF8 } catch { }
        Set-JobProp $job 'exitcode' 'launch-error'
        $job.status = 'failed'
        return
    }
    if (-not $job.started) { Set-JobProp $job 'started' (Get-Date).ToString('o') }
    Set-JobProp $job 'exportStarted' (Get-Date).ToString('o')
    $job.pid = $proc.Id
    try { Set-JobProp $job 'workerStartUtc' ($proc.StartTime.ToUniversalTime().ToString('o')) }
    catch { Set-JobProp $job 'workerStartUtc' '' }
    $job.status = 'running'
    Write-JobEvent $job 'started'
}

function Get-JobProcIds($job) {
    $workers = Get-CimInstance Win32_Process -Filter "Name LIKE 'comsol%' OR Name LIKE 'java%' OR Name='powershell.exe'" -ErrorAction Stop
    $matched = @(foreach ($worker in $workers) {
        if (-not (Test-JobCommand $worker $job.jobDir)) { continue }
        if ([int]$worker.ProcessId -eq [int]$job.pid -and $job.workerStartUtc) {
            $expected = [datetimeoffset]::Parse([string]$job.workerStartUtc).UtcDateTime
            if (-not $worker.CreationDate -or [math]::Abs(($worker.CreationDate.ToUniversalTime()-$expected).TotalMilliseconds) -gt 2) { continue }
        }
        $worker
    })
    # The exit recorder and its native child form one worker tree. A surviving orphan can be reattached.
    $recorders = @($matched | Where-Object { $_.Name -eq 'powershell.exe' } | ForEach-Object { $_.ProcessId })
    $matched | Where-Object { $_.Name -notlike 'comsol*' -or $recorders -notcontains $_.ParentProcessId }
}

function Stop-OneJob($job) {
    [IO.File]::WriteAllText((Join-Path $job.jobDir 'killed'), (Get-Date).ToString('o'))
    try {
        $candidates = @(Get-JobProcIds $job)
        if ($job.pid) {
            $recorded = @($candidates | Where-Object { $_.ProcessId -eq $job.pid })
            if (-not $recorded.Count -and $job.solveExitExpected) {
                $recorded = @($candidates | Where-Object { $_.Name -like 'comsol*' -and $_.ParentProcessId -eq $job.pid })
            }
            $candidates = $recorded
        }
        if ($candidates.Count -gt 1) { return '终止待确认：存在多个匹配进程' }
        foreach ($candidate in $candidates) {
            $procId = [int]$candidate.ProcessId
            # 再读创建时间与命令行，防止 PID 复用。
            $worker = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $procId) -ErrorAction Stop
            if ($worker -and $worker.CreationDate -eq $candidate.CreationDate -and (Test-JobCommand $worker $job.jobDir)) {
                & taskkill.exe /PID $procId /T /F 2>&1 | Out-Null
            }
        }
        if (@(Get-JobProcIds $job).Count -or (Test-JobAlive $job.pid $job.jobDir $job.workerStartUtc)) {
            return '等待确认进程退出'
        }
    } catch { return ('终止待确认：' + $_.Exception.Message) }
    Set-JobProp $job 'status' 'killed'
    Set-JobProp $job 'pid' 0
    $note = Clear-JobLock $job
    return ('已终止；模型锁: ' + $note)
}

function Invoke-KillMenu {
    Clear-LiveBox
    $q = @(Get-Queue)
    $run = @($q | Where-Object { $_.status -eq 'running' -and (Test-JobAlive $_.pid $_.jobDir $_.workerStartUtc) })
    Write-Host ''
    if ($run.Count -eq 0) {
        Write-Host '  当前没有”本 CLI 启动且仍在运行”的作业，无法终止。' -ForegroundColor Yellow
        return
    }
    $items = @()
    for ($j = 0; $j -lt $run.Count; $j++) {
        $items += ((Get-JobName $run[$j]) + '   PID ' + $run[$j].pid)
    }
    $picks = @(Read-Menu '选择要终止的作业' $items 1 -Multi -Quiet | Select-Object -Unique)
    if (-not $picks.Count) { Write-Host '  已取消。'; return }
    $selectedDirs = @(foreach ($index in $picks) {
        Write-Host ('  · ' + $items[$index - 1]) -ForegroundColor Yellow
        $run[$index - 1].jobDir
    })
    if (-not (Read-Confirm ('终止以上 ' + $picks.Count + ' 个作业？') -NoDefault)) {
        Write-Host '  已取消。' -ForegroundColor Yellow
        return
    }

    $transaction = Enter-StateWrite
    try {
        $activeDirs = @(Get-Queue | Where-Object { $_.status -eq 'running' } | ForEach-Object { $_.jobDir })
        foreach ($dir in $selectedDirs) {
            $name = Get-JobName ($run | Where-Object { $_.jobDir -eq $dir } | Select-Object -First 1)
            if ($activeDirs -notcontains $dir -or [IO.File]::Exists((Join-Path $dir 'exported'))) {
                Write-Host ('  已跳过 ' + $name + '（作业已结束）')
                continue
            }
            try {
                [IO.File]::WriteAllText((Join-Path $dir 'killed'), (Get-Date).ToString('o'))
                Write-Host ('  已请求终止 ' + $name) -ForegroundColor Yellow
            } catch {
                Write-Warning ('未能请求终止 ' + $name + '：' + $_.Exception.Message)
            }
        }
    } finally { $transaction.Dispose() }
}

function Get-JobProp($job, $name) {
    if ($job.PSObject.Properties[$name]) { return $job.$name }
    return ''
}

function Set-JobProp($job, $name, $value) {
    if ($job.PSObject.Properties[$name]) { $job.$name = $value }
    else { $job | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force }
}

function Get-StatsPath { return (Join-Path $StateDir 'stats.json') }

function Read-Stats {
    $f = Get-StatsPath
    $o = @{ exported = 0 }
    if (Test-Path -LiteralPath $f) {
        try {
            $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $j.exported) { $o.exported = [int]$j.exported }
        } catch { }
    }
    return $o
}

function Add-Stat($key, $delta) {
    $f = Get-StatsPath
    if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
    $o = Read-Stats
    $o[$key] = [int]$o[$key] + [int]$delta
    $json = ConvertTo-Json -InputObject $o -Depth 3
    [System.IO.File]::WriteAllText($f, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-JobDisplay($job) {
    # 只做实时口径的转发：进度/剩余/完成时间点全部来自本次作业自己的日志与解计数
    return (Get-ProgressInfo $job)
}

function Get-WindowProgressTitle($jobs) {
    if (-not $jobs.Count) { return '0%' }
    if ($jobs.Count -eq 1) {
        if ($jobs[0].status -in @('done','failed','killed')) { return '100%' }
        if ($jobs[0].status -ne 'running') { return '0%' }
        $info = Get-JobDisplay $jobs[0]
        return ('{0}%' -f [math]::Max(0,[int]$info.Pct))
    }
    $sum = 0.0
    foreach ($job in $jobs) {
        if ($job.status -in @('done','failed','killed')) { $sum += 1.0; continue }
        if ($job.status -ne 'running') { continue }
        $info = Get-JobDisplay $job
        $fraction = [math]::Max(0.0,[math]::Min(1.0,([double]$info.Pct / 100.0)))
        $sum += ([math]::Max(1,[int]$info.PhaseNo) - 1 + $fraction) / [math]::Max(1,[int]$info.PhaseAll)
    }
    return ('{0}%' -f [int][math]::Floor(100.0 * $sum / $jobs.Count))
}

function Format-Elapsed($ts) {
    $t = [timespan]::FromSeconds([math]::Max(0, [double]$ts))
    return ('{0:00}:{1:00}:{2:00}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds)
}


function Test-SchedulerPresent {
    $lock = Join-Path $StateDir 'cli.lock'
    if (-not [IO.File]::Exists($lock)) { return $false }
    try {
        $stream = [IO.File]::Open($lock,'Open','Read','None')
        $stream.Dispose()
        return $false
    } catch [IO.IOException] { return (($_.Exception.GetBaseException().HResult -band 0xffff) -in @(32,33)) }
}

function Watch-Queue {
    $script:WatchOnly = $true
    $script:JobLogSig = @{}
    $script:BatchPage = 0
    try {
        $initial = @(Get-Queue | Where-Object { $_.status -in @('running','pending') })
        if (-not $initial.Count) { Write-Host '  没有运行或待办作业。'; return }
        $dirs = @($initial | ForEach-Object { Write-Host ('  ' + (Get-JobName $_) + '  ' + $_.status); $_.jobDir })
        while ($true) {
            $jobs = @(Get-Queue | Where-Object { $dirs -contains $_.jobDir })
            if (-not $jobs.Count) { break }
            Show-BatchProgress $jobs
            $live = @($jobs | Where-Object { $_.status -eq 'running' -and (Test-JobAlive $_.pid $_.jobDir $_.workerStartUtc) })
            if (-not @($jobs | Where-Object { $_.status -in @('running','pending') }).Count) { break }
            if (-not $live.Count -and -not (Test-SchedulerPresent)) { Write-Host '  当前没有活动进程。待办或阶段交接可用 -Resume 接管。'; break }
            try {
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true).Key
                    if ($key -eq 'Q') { break }
                    if ($key -eq 'PageDown') { $script:BatchPage++ }
                    if ($key -eq 'PageUp') { $script:BatchPage-- }
                }
            } catch { }
            Start-Sleep -Milliseconds 500
        }
    } finally { Clear-LiveBox; $script:WatchOnly = $false }
}

function Restore-JobWorker($job, [switch]$OnlyTransition) {
    # 窗口可能恰在启动子进程与保存队列之间被关闭。用作业专属命令行接回该进程。
    $phaseFile = Join-Path $job.jobDir 'phase'
    if (-not [IO.File]::Exists($phaseFile)) { return }
    $phase = [IO.File]::ReadAllText($phaseFile).Trim()
    if ($job.status -eq 'running' -and $phase -eq $job.phase) {
        if ($OnlyTransition -or (Test-JobAlive $job.pid $job.jobDir $job.workerStartUtc)) { return }
    }
    if ($phase -notin @('solve','export')) { return }
    $workers = @(Get-JobProcIds $job)
    if ($workers.Count -gt 1) { throw ('同一作业存在多个进程，无法确定归属：' + $job.jobDir) }
    Set-JobProp $job 'phase' $phase
    if ($workers.Count) {
        $job.pid = [int]$workers[0].ProcessId
        Set-JobProp $job 'workerStartUtc' $workers[0].CreationDate.ToUniversalTime().ToString('o')
    }
    elseif ($phase -eq 'export' -and -not [IO.File]::Exists((Join-Path $job.jobDir 'started')) -and
            -not [IO.File]::Exists((Join-Path $job.jobDir 'killed')) -and
            -not [IO.File]::Exists((Join-Path $job.jobDir 'exported'))) {
        # 交接窗口中断且未启动驱动。只允许已存解作业重进导出。
        if ($job.mode -eq 'export' -or [IO.File]::Exists((Join-Path $job.jobDir 'solved'))) {
            $job.pid = 0
            $job.status = 'pending'
            return
        }
    }
    $startedKey = $phase + 'Started'
    if (-not (Get-JobProp $job $startedKey)) { Set-JobProp $job $startedKey ([IO.File]::GetLastWriteTime($phaseFile).ToString('o')) }
    if (-not $job.started) { Set-JobProp $job 'started' (Get-JobProp $job $startedKey) }
    # 没有活动进程时也先核对已有完成标记，交给常规收尾逻辑，不重新计算。
    $job.status = 'running'
}

function Test-StaggeredCpuReady($job, $queue) {
    if ($job.cpuMode -ne 'stagger-auto' -or [int]$job.cpuOrder -le 0) { return $true }
    $previous = @($queue | Where-Object { $_.cpuBatchId -eq $job.cpuBatchId -and [int]$_.cpuOrder -eq ([int]$job.cpuOrder - 1) })
    if ($previous.Count -ne 1) { return $true }
    $prior = $previous[0]
    if ($prior.status -in @('done','failed','killed')) { return $true }
    if ($prior.status -ne 'running') { return $false }
    if (-not $prior.cpuReadyUtc) {
        $ready = if ($prior.phase -eq 'solve') { (Get-SolveLogState $prior).Running }
                 else { [IO.File]::Exists((Join-Path $prior.jobDir 'exporting')) }
        if ($ready) { Set-JobProp $prior 'cpuReadyUtc' ([datetime]::UtcNow.ToString('o')) }
    }
    if (-not $prior.cpuReadyUtc) { return $false }
    return [datetime]::UtcNow -ge ([datetimeoffset]::Parse([string]$prior.cpuReadyUtc)).UtcDateTime.AddSeconds(15)
}

function Wait-BatchActivity($active) {
    # During a long solve, avoid taking the queue lock, parsing all history and asking WMI every second.
    # This is a wait only. The scheduler still verifies process identity before making any transition.
    if (@($active | Where-Object status -eq 'pending').Count) { Start-Sleep -Milliseconds 900; return }
    $stamp = [IO.File]::GetLastWriteTimeUtc($QueueFile)
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 900
        if ($stamp -ne [IO.File]::GetLastWriteTimeUtc($QueueFile)) { return }
        foreach ($job in $active) {
            if ([IO.File]::Exists([IO.Path]::Combine($job.jobDir,'killed')) -or
                [IO.File]::Exists([IO.Path]::Combine($job.jobDir,'exported'))) { return }
            try {
                $worker = [Diagnostics.Process]::GetProcessById($job.pid)
                $worker.Dispose()
            } catch { return }
        }
    }
}

function Sync-PerformanceLog($recorder, $running) {
    if (-not $recorder) { return }
    try {
        $rows = @(foreach ($job in $running) {
            $row = [ComsolCli.UiJob]::new()
            $row.Dir = $job.jobDir
            $row.Status = $job.status
            $row.Export = $job.phase -eq 'export'
            if ($null -ne $job.cpuGroup) { $row.Group = $job.cpuGroup }
            $row.WorkerPid = $job.pid
            $started = [datetimeoffset]::MinValue
            if ([datetimeoffset]::TryParse([string]$job.workerStartUtc,[ref]$started) -and $started.Year -gt 1601) {
                $row.WorkerStart = $started.ToFileTime()
            }
            $row
        })
        $recorder.SetWorkers([ComsolCli.UiJob[]]$rows)
    } catch { Write-Verbose $_.Exception.Message }
}

function Invoke-Scheduler($submitted) {
    $recorder = $null
    try {
        Initialize-CpuGroups
        $recorder = [ComsolCli.PerformanceLog]::new()
    } catch { Write-Warning ('性能采样不可用，作业继续运行。' + $_.Exception.GetBaseException().Message) }
    try { Invoke-SchedulerLoop $submitted $recorder }
    finally { if ($recorder) { $recorder.Dispose() } }
}

function Invoke-SchedulerLoop($submitted, $recorder) {
    $script:LiveSig = ''
    $script:LiveCount = 0
    $reported = @{}
    $script:BatchPage = 0
    $script:BatchTextMode = $false
    $script:JobLogSig = @{}
    $i = 0
    $t0 = Get-Date
    $transaction = Enter-StateWrite
    try {
        $initial = @(Get-Queue)
        $active = @($initial | Where-Object { $_.status -in @('pending','running') })
        if ($DispatchBatch) {
            $active = @($active | Where-Object { $submitted -contains $_.jobDir })
        } elseif ($submitted) {
            # 旧窗口可能在启动子进程后关闭。接回活动进程，显示范围仍限本次提交。
            $active = @($active | Where-Object { $submitted -contains $_.jobDir -or $_.status -eq 'running' -or
                    [IO.File]::Exists((Join-Path $_.jobDir 'phase')) })
        }
        Initialize-HandoffStates $initial -Recover:(-not $submitted)
        $cpu = Get-CpuBudget
        $pool = 0
        if (@($active | Where-Object { $_.heapMB -gt 0 }).Count) { $pool = Get-AvailableHeapPool }
        foreach ($job in $active) {
            Restore-JobWorker $job
            if ($job.status -eq 'running' -and $job.pid -gt 0 -and (-not $submitted -or $submitted -contains $job.jobDir)) {
                Write-JobEvent $job 'monitor'
            }
        }
        if ($active.Count -or $script:QueueRecovered) { Save-Queue $initial }
        else { Write-Handoff $initial }
        if ($submitted) { $sessionIds = @($submitted) }
        else { $sessionIds = @($active | ForEach-Object { $_.jobDir }) }
        $total = $sessionIds.Count
    } finally { $transaction.Dispose() }
    if ($total -eq 0) {
        $st0 = Read-Stats
        Write-Host ('  队列里没有未完成的作业。历史累计导出 ' + $st0.exported + ' 个。') -ForegroundColor DarkCyan
        return
    }
    while ($true) {
        $quitMonitor = $false
        while ($true) {
            $panels = ($total -gt 1 -and -not $script:IsRedirected -and -not $script:BatchTextMode)
            $transaction = Enter-StateWrite
            try {
                $q = @(Get-Queue)
                foreach ($job in $q) {
                    if ($DispatchBatch -and $job.jobDir -notin $sessionIds) { continue }
                    # 其他窗口也可能在本轮开始前中断。先核对 phase，再统计跨窗口资源或启动待办。
                    if ($job.status -in @('pending','running')) { Restore-JobWorker $job -OnlyTransition }
                    if ($job.status -eq 'running') {
                        if ((Test-Path -LiteralPath (Join-Path $job.jobDir 'killed')) -and -not (Test-Path -LiteralPath (Join-Path $job.jobDir 'exported'))) {
                            $message = Stop-OneJob $job
                            if ($job.status -ne 'killed' -and $job.cancelMessage -ne $message) {
                                if (-not $panels -and $sessionIds -contains $job.jobDir) {
                                    Clear-LiveBox
                                    Write-Host ('  ' + (Get-JobName $job) + '  ' + $message) -ForegroundColor Yellow
                                }
                                Set-JobProp $job 'cancelMessage' $message
                            }
                        }
                        elseif (Test-Path -LiteralPath (Join-Path $job.jobDir 'exported')) {
                            $job.status = 'done'
                            if (-not (Test-Path -LiteralPath (Join-Path $job.jobDir 'counted'))) {
                                [System.IO.File]::WriteAllText((Join-Path $job.jobDir 'counted'), '', (New-Object System.Text.UTF8Encoding($false)))
                                Add-Stat 'exported' 1
                            }
                            if ($job.started) {
                                try {
                                    $dur = [int](((Get-Date) - [datetime]::Parse([string]$job.started)).TotalSeconds)
                                    if ($dur -ge 1) { Set-JobProp $job 'duration' $dur }
                                } catch { }
                            }
                            $note = Clear-JobLock $job
                            if (-not $panels -and $note -eq '已清除') { Clear-LiveBox; Write-Host ("`n  已释放锁: " + $job.model) -ForegroundColor DarkGray }
                        }
                        elseif (-not (Test-JobAlive $job.pid $job.jobDir $job.workerStartUtc)) {
                            # 进程刚退出时文件可能还在落盘，等一拍再判
                            Start-Sleep -Milliseconds 400
                            $phaseNow = Get-JobPhase $job
                            if ($phaseNow -eq 'solve' -and -not (Test-Path -LiteralPath (Join-Path $job.jobDir 'killed'))) {
                                if (-not [IO.File]::Exists((Join-Path $job.jobDir 'solve.exit'))) {
                                    Restore-JobWorker $job
                                    if (Test-JobAlive $job.pid $job.jobDir $job.workerStartUtc) { continue }
                                }
                                $why = Test-SolveOk $job
                                if ($why -eq '') {
                                    # 求解成功：写 solved 标记（驱动据此走 resume），接着起导出
                                    [System.IO.File]::WriteAllText((Join-Path $job.jobDir 'solved'), '', (New-Object System.Text.UTF8Encoding($false)))
                                    Write-JobEvent $job 'solved'
                                    Move-SolvedBatchFiles $job
                                    Invoke-AutoArchive $job $q
                                    if ($job.mode -eq 'solve-only') {
                                        $job.status = 'done'
                                        Set-JobProp $job 'duration' ([int]((Get-Date) - [datetime]$job.started).TotalSeconds)
                                        Save-Queue $q
                                        continue
                                    }
                                    if (-not $panels -and $sessionIds -contains $job.jobDir) {
                                        Clear-LiveBox
                                        $durTxt = ''
                                        $ss = Parse-DateOrNull (Get-JobProp $job 'solveStarted')
                                        if ($ss) { $durTxt = '  用时 ' + (Format-Elapsed ((Get-Date) - $ss).TotalSeconds) }
                                        Write-Host ('  [求解完成] ' + (Get-JobName $job) + $durTxt + '，开始导出…') -ForegroundColor Green
                                    }
                                    Start-ExportPhase $job
                                    Save-Queue $q
                                } else {
                                    $job.status = 'failed'
                                    Set-JobProp $job 'exitcode' $why
                                }
                            }
                            elseif (Test-Path -LiteralPath (Join-Path $job.jobDir 'exported')) {
                                # 留给下一拍走"已导出"分支
                            } elseif (Test-Path -LiteralPath (Join-Path $job.jobDir 'killed')) {
                                $job.status = 'killed'
                            } else {
                                $job.status = 'failed'
                                $code = '?'
                                $ef = Join-Path $job.jobDir 'exit'
                                if (Test-Path -LiteralPath $ef) {
                                    try { $code = ([string](Get-Content -LiteralPath $ef -Raw)).Trim() } catch { }
                                } elseif (-not (Test-Path -LiteralPath (Join-Path $job.jobDir 'started'))) {
                                    $code = 'no-start'
                                }
                                Set-JobProp $job 'exitcode' $code
                            }
                        }
                    }
                }
                $occupied = @($q | Where-Object { $_.status -eq 'running' })
                $reservedCpu = [int64](($occupied | Where-Object { $_.cores -gt 0 } | Measure-Object -Property cores -Sum).Sum)
                $reservedHeap = [int64](($occupied | Where-Object { $_.heapMB -gt 0 } | Measure-Object -Property heapMB -Sum).Sum)
                $waiting = @($q | Where-Object { $_.status -eq 'pending' -and $sessionIds -contains $_.jobDir })
                # 旧队列保留已申请的额度。先启动能容纳的待办，再报告剩余请求。
                if ($waiting.Count -and -not $occupied.Count) {
                    if (@($waiting | Where-Object { $_.heapMB -gt $pool }).Count) { $pool = Get-AvailableHeapPool }
                    foreach ($job in $waiting) {
                        if ($job.autoHeap -and $job.heapMB -gt $pool) { $job.heapMB = $pool }
                        if ($job.autoCores -and $job.cores -gt $cpu) { $job.cores = $cpu }
                    }
                    if (-not @($waiting | Where-Object { $_.cores -le $cpu -and $_.heapMB -le $pool }).Count) {
                        throw '当前资源不足，队列已保存。资源释放后可用 -Resume 接续。'
                    }
                }
                foreach ($job in $waiting) {
                    if (-not (Test-StaggeredCpuReady $job $q)) {
                        Set-JobWaitReason $job '等待前项'
                        continue
                    }
                    if ($job.cores -gt 0 -and $reservedCpu + $job.cores -gt $cpu) {
                        Set-JobWaitReason $job '等待核数'
                        continue
                    }
                    if ($job.heapMB -gt 0) {
                        $capacity = Get-MemoryPool $occupied $pool
                        if ($job.heapMB -gt $pool -or $reservedHeap + $job.heapMB -gt $capacity) {
                            Set-JobWaitReason $job '等待内存'
                            continue
                        }
                        Set-JobProp $job 'memoryPoolMB' $capacity
                    }
                    if ($job.waitReason) { $job.waitReason = '' }
                    Start-OneJob $job $q
                    if ($job.status -eq 'running') {
                        $occupied += $job
                        $reservedCpu += $job.cores
                        $reservedHeap += $job.heapMB
                    }
                    Save-Queue $q
                }
                Save-Queue $q
            } finally { $transaction.Dispose() }

            $running = @($q | Where-Object { $_.status -eq 'running' })
            $open = @($q | Where-Object { $sessionIds -contains $_.jobDir -and $_.status -in @('pending','running') })
            $mine = @($q | Where-Object { $sessionIds -contains $_.jobDir })
            $fin = @($mine | Where-Object { $_.status -eq 'done' -or $_.status -eq 'failed' -or $_.status -eq 'killed' })
            $el = (Get-Date) - $t0

            $cur = @($running | Where-Object { $sessionIds -contains $_.jobDir })
            Sync-PerformanceLog $recorder $cur
            foreach ($finished in $fin) {
                if (-not $panels -and -not $reported.ContainsKey($finished.jobDir)) {
                    Clear-LiveBox
                    $label = @{ done='导出完成'; failed='失败'; killed='已终止' }[[string]$finished.status]
                    if ($finished.status -eq 'done' -and $finished.mode -eq 'solve-only') { $label = '求解完成' }
                    Write-Host ('  [' + $label + '] ' + (Get-JobName $finished))
                    $reported[$finished.jobDir] = $true
                }
            }
            if ($open.Count -eq 0) { break }
            if ($DispatchBatch) {
                Wait-BatchActivity $open
                continue
            }
            if ($total -gt 1 -or $cur.Count -gt 0) {
                Show-BatchProgress $mine
            } else {
                Clear-LiveBox
                $body = ('【调度中】已用 ' + (Format-Elapsed $el.TotalSeconds) + ' · 完成 ' + $fin.Count + '/' + [math]::Max(1, $total) + ' · Q 退出监视  K 终止作业')
                Show-StatusLine $body 'White' 'DarkGray'
            }

            if ($i % 10 -eq 0) {
                try {
                    $Host.UI.RawUI.WindowTitle = Get-WindowProgressTitle $mine
                } catch { }
            }

            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq 'Q') { $quitMonitor = $true; break }
                    if ($k.Key -eq 'PageDown') { $script:BatchPage++ }
                    if ($k.Key -eq 'PageUp') { $script:BatchPage-- }
                    if ($k.Key -eq 'K') { Clear-LiveBox; Write-Host ''; Invoke-KillMenu; Write-Host '' }
                }
            } catch { }
            Start-Sleep -Milliseconds 500
            $i++
        }
        Clear-LiveBox
        Write-Host ''
        $q = @(Get-Queue)
        $mine = @($q | Where-Object { $sessionIds -contains $_.jobDir })
        foreach ($job in $mine) {
            $leaf = Get-JobName $job
            if ($job.status -eq 'done') {
                $dur = ''
                if ($job.duration) { $dur = '  用时 ' + (Format-Elapsed $job.duration) }
                if ($job.mode -eq 'solve-only') { Write-Host ('  [求解完成] ' + $job.solvedFile + $dur) -ForegroundColor Green }
                else { Write-Host ('  [完成] ' + $leaf + $dur) -ForegroundColor Green }
            } elseif ($job.status -eq 'failed') {
                $code = [string]$job.exitcode
                $ev = @()
                foreach ($m in @('started','exit','exported','killed','launch.txt','launch-solve.txt','solve.log')) {
                    $mp = Join-Path $job.jobDir $m
                    if (Test-Path -LiteralPath $mp) { $ev += ($m + '=有') } else { $ev += ($m + '=无') }
                }
                $hs = @(Get-ChildItem -LiteralPath $job.jobDir -Filter 'hs_err_pid*.log' -ErrorAction SilentlyContinue)
                if ($hs.Count -gt 0) { $ev += ('hs_err=' + $hs[0].Name) }
                foreach ($m in @('driver.log','driver.err','driver.self.log')) {
                    $mp = Join-Path $job.jobDir $m
                    if (Test-Path -LiteralPath $mp) { $ev += ($m + '=' + (Get-Item -LiteralPath $mp).Length + 'B') } else { $ev += ($m + '=无') }
                }
                Write-Host ('      现场: ' + ($ev -join '  ')) -ForegroundColor DarkGray
                if ($code -eq 'no-start') {
                    Write-Host ('  [失败] ' + $leaf + '  Java 没起来（作业文件在，驱动没写过任何标记）') -ForegroundColor Red
                } elseif ($code -eq '0') {
                    Write-Host ('  [失败] ' + $leaf + '  退出码 0 但没有 exported 标记，导出未完成') -ForegroundColor Red
                } elseif ($code -eq 'no-java') {
                    Write-Host ('  [失败] ' + $leaf + '  找不到 Java：' + $javaExe) -ForegroundColor Red
                } elseif ($code -eq 'launch-error' -and $job.cpuPlacementError) {
                    Write-Host ('  [失败] ' + $leaf + '  ' + $job.cpuPlacementError) -ForegroundColor Red
                } elseif ($code -eq 'launch-error') {
                    Write-Host ('  [失败] ' + $leaf + '  启动进程失败（见 launch.txt / launch-solve.txt 的 start-error）') -ForegroundColor Red
                } elseif ($code -eq 'solve-error') {
                    $el = $job.solveError
                    if (-not $el) { $el = Get-SolveErrorLine $job -Final }
                    if ($null -ne $job.solveExitCode) { $el = ($el + '（comsolbatch 退出码 ' + $job.solveExitCode + '）') }
                    if ($el) { Write-Host ('  [失败] ' + $leaf + '  求解报错：' + $el) -ForegroundColor Red }
                    else { Write-Host ('  [失败] ' + $leaf + '  求解报错（细节见 solve.log）') -ForegroundColor Red }
                } elseif ($code -eq 'solve-no-output' -or $code -eq 'solve-incomplete') {
                    Write-Host ('  [失败] ' + $leaf + '  求解没跑完：' + $code + '（见 solve.log）') -ForegroundColor Red
                } elseif ($code -eq '?') {
                    Write-Host ('  [失败] ' + $leaf + '  驱动启动了(started 有)但没有写 exit —— Java 崩溃或被外部杀掉') -ForegroundColor Red
                } elseif ($code -eq '4') {
                    Write-Host ('  [失败] ' + $leaf + '  导出失败（退出码 4）') -ForegroundColor Red
                    if ([IO.File]::Exists((Join-Path $job.jobDir 'solved'))) {
                        $savedPath = Get-JobSolvedPath $job
                        if (-not [IO.File]::Exists($savedPath)) { $savedPath = Join-Path $job.jobDir 'solved.mph' }
                        if ([IO.File]::Exists($savedPath)) {
                            Write-Host ('      求解结果已保存，可用 run.bat -Mode export 补导 ' + $savedPath) -ForegroundColor Yellow
                        }
                    }
                } else {
                    Write-Host ('  [失败] ' + $leaf + '  退出码 ' + $code) -ForegroundColor Red
                }
                foreach ($f in @('driver.err', 'driver.log', 'solve.log')) {
                    $fp = Join-Path $job.jobDir $f
                    if (-not (Test-Path -LiteralPath $fp)) { continue }
                    $tail = @((Read-FileTailText $fp 8192) -split '\r?\n' | Where-Object { $_ -and $_.Trim() -ne '' -and $_ -notmatch '^\s+at ' } | Select-Object -Last 3)
                    foreach ($ln in $tail) { Write-Host ('      ' + $f + ': ' + $ln.Trim()) -ForegroundColor DarkGray }
                }
            } elseif ($job.status -eq 'killed') {
                Write-Host ('  [已终止] ' + $leaf + '  由本 CLI 手动终止') -ForegroundColor Red
            } elseif ($job.status -eq 'running') {
                Write-Host ('  [仍在计算] ' + $leaf + '  背后进程未受影响，重开时加 -Resume 可继续监视') -ForegroundColor Yellow
            } elseif ($job.status -eq 'pending') {
                Write-Host ('  [等待中] ' + $leaf) -ForegroundColor Yellow
            }
        }
        $stats = Read-Stats
        $okN = @($mine | Where-Object { $_.status -eq 'done' }).Count
        Write-Box '本次汇总' @(
            ('本次作业 ' + $mine.Count + ' 个（完成 ' + $okN + ' 个）'),
            ('历史累计导出 ' + $stats.exported + ' 个')
        ) 'DarkCyan'
        try { $Host.UI.RawUI.WindowTitle = 'COMSOL 导出 CLI' } catch { }
        if (-not $quitMonitor) {
            if (@($mine | Where-Object { $_.status -eq 'failed' -and $_.phase -eq 'solve' }).Count) { $script:CliExit = 3 }
            elseif (@($mine | Where-Object { $_.status -in @('failed','killed') }).Count) { $script:CliExit = 4 }
            break
        }
        Write-Host ''
        if (-not (Read-Confirm '再看一轮进度？（后台计算不受影响）' -NoDefault)) { break }
        Write-Host ''
    }
}

function Open-QueueGuard {
    $instFile = Join-Path $StateDir 'cli.lock'
    $guard = $null
    try {
        if ($Diag) { $guard = [IO.File]::Open($instFile, 'OpenOrCreate', 'ReadWrite', 'Read') }
        elseif (-not $DryRun) { $guard = [IO.File]::Open($instFile, 'OpenOrCreate', 'Read', 'Read') }
    } catch [IO.IOException] {
        if (($_.Exception.GetBaseException().HResult -band 0xffff) -notin @(32, 33)) { throw }
        if ($Diag) { throw '队列正在使用。诊断会重放作业，请先结束当前调度或诊断。' }
        if (-not $KillJob) { throw '旧版 CLI 或诊断窗口正在独占队列，退出该窗口后可用本版续跑。' }
    }
    try {
        if ($guard) {
            # 兼容旧版本仍在运行时留下的 PID 文件。
            $reader = [IO.StreamReader]::new($guard, [Text.Encoding]::UTF8, $true, 128, $true)
            try { $old = $reader.ReadToEnd() } finally { $reader.Dispose() }
            if ($old -match '^\d+$' -and (Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue)) {
                throw '旧版 CLI 正在管理队列，请先从旧窗口退出监视。'
            }
        }
        return $guard
    } catch {
        if ($guard) { $guard.Dispose() }
        throw
    }
}

function Publish-JobBatch($TerminalSession = $null) {
    if ($DryRun -or -not $publishReady -or -not $plans.Count) { throw '没有待提交的作业。' }
    $outDir = Join-Path $Root 'output'
    $solvedRoot = Join-Path $Models 'solved'
    $createdDirs = [Collections.Generic.List[string]]::new()
    $transaction = Enter-StateWrite
    try {
        $queue = @(Get-Queue)
        Initialize-HandoffStates $queue
        $active = @($queue | Where-Object { $_.status -in @('pending','running') })
        if ($cpuMode -eq 'initial-auto') {
            $assigned = @(Get-InitialCpuAssignments $initialGroups $Cores $plans.Count $active)
            for ($i = 0; $i -lt $plans.Count; $i++) { Set-JobProp $plans[$i] 'cpuGroup' $assigned[$i] }
        }
        $reserved = @{}
        foreach ($existing in $queue) { $reserved[[string]$existing.jobDir] = $true }
        foreach ($existing in $active) {
            if ($seen.ContainsKey(([string]$existing.model + '|' + $existing.id))) { throw ('另一个窗口已提交同一模型和输出名：' + $existing.id) }
            $dest = $existing.resultDir
            if (-not $dest -and $existing.outDir -and $existing.model) {
                $dest = [IO.Path]::Combine($existing.outDir,[IO.Path]::GetFileNameWithoutExtension($existing.model))
            }
            if ($dest) { $reserved[$dest] = $true }
            if ($doSolve -and $existing.mode -ne 'export') {
                $savedModel = $existing.solvedFile
                if (-not $savedModel) { $savedModel = Get-JobSolvedPath $existing }
                if ($savedModel) { $reserved[$savedModel] = $true }
            }
        }
        if ($heapMB -gt 0 -and $heapMB -gt (Get-MemoryPool $active (Get-AvailableHeapPool))) { throw '请求的 Java 堆超出可用内存预算' }
        $cpuBatchId = [guid]::NewGuid().ToString('N')
        # A second window opening as the queue is published must not adopt this batch.
        if ($TerminalSession -and -not (Open-TerminalBatch $TerminalSession $cpuBatchId)) {
            throw '本次作业已被其他窗口接管，请重试。'
        }
        $cpuOrder = 0
        $jobs = @(foreach ($plan in $plans) {
            $m = $plan.model
            # Another window may have archived an entry since this list was loaded.
            if (-not [IO.File]::Exists($m.FullName) -or -not [IO.File]::Exists($m.Entry.Path)) {
                throw ('找不到模型，请刷新列表 ' + $m.Name)
            }
            $sourceEntry = if ([IO.Path]::GetDirectoryName($m.Entry.Path) -eq $Models.TrimEnd('\','/')) { $m.Entry }
            $n = $plan.outName
            $resultDir = Get-UnusedJobPath $outDir $plan.modelName '' $reserved -ReuseEmpty
            $jobDir = Join-Path $resultDir 'log'
            $solvedFile = if ($doSolve) { Get-UnusedJobPath $solvedRoot $n '.mph' $reserved }
            $spec = New-Object System.Collections.Generic.List[string]
            $spec.Add('model='    + $m.FullName)
            $spec.Add('outdir='   + $outDir)
            $spec.Add('modelsdir=' + $Models)
            $spec.Add('outname='  + $n)
            $spec.Add('solver=batch')
            if ($doSolve) { $spec.Add('solvedfile=' + $solvedFile) }
            $spec.Add('cli=' + $script:CliVersion)
            $spec.Add('recipe=' + $recipeLabel)
            $spec.Add('study=' + $study)
            $spec.Add('resultdir=' + $resultDir)
            $spec.Add('blocks=' + $blockCount)
            $spec.Add('solve=' + $(if ($doSolve) { '1' } else { '0' }))
            if ($solveOnly) { $spec.Add('export=0') }
            if ($selection.Count -gt 1) { $spec.Add('recipes=' + $selection.Count) }
            $k = 0
            for ($i = 0; $i -lt $selection.Count; $i++) {
                $r = $selection[$i]
                $cfg = $r.Data
                $prefix = ''
                if ($selection.Count -gt 1) {
                    $prefix = 'recipe.' + ($i + 1) + '.'
                    $spec.Add($prefix + 'name=' + $r.Name)
                    $spec.Add($prefix + 'outname=' + $plan.recipeOutputs[$i])
                    $recipeStudy = if ($cfg.Study) { $cfg.Study } elseif ($doSolve) { $study } else { '' }
                    $spec.Add($prefix + 'study=' + $recipeStudy)
                    $spec.Add($prefix + 'blocks=' + $r.Blocks.Count)
                }
                $spec.Add($prefix + 'solscope=' + $r.Scope)
                if ($cfg.Solution) { $spec.Add($prefix + 'solution=' + $cfg.Solution) }
                $chunk = if ($cfg.Chunk) { [int]$cfg.Chunk } else { 200 }
                $spec.Add($prefix + 'chunk=' + $chunk)
                foreach ($b in $r.Blocks) {
                    $k++
                    foreach ($key in $b.Keys) {
                        $val = $b[$key]
                        if ($null -eq $val) { continue }
                        if ($val -is [array]) { $val = $val -join '|' }
                        $spec.Add('block.' + $k + '.' + ([string]$key).ToLowerInvariant() + '=' + [string]$val)
                    }
                }
            }
            [IO.Directory]::CreateDirectory($jobDir) | Out-Null
            $createdDirs.Add($jobDir)
            [IO.File]::WriteAllLines((Join-Path $jobDir 'job.properties'), $spec, [Text.UTF8Encoding]::new($false))
            [pscustomobject]@{
                id = $n; model = $m.FullName; displayName = $plan.modelName; recipe = $recipeLabel; comsolBatch = $comsolBatch; driverDir = $driverDir
                pid = 0; jobDir = $jobDir; outDir = $outDir; resultDir = $resultDir; solvedFile = $solvedFile
                sourceEntry = $sourceEntry
                cores = $Cores; heapMB = $heapMB; requestedCpuGroup = $plan.cpuGroup
                cpuMode = $cpuMode; cpuBatchId = $cpuBatchId; cpuOrder = $cpuOrder
                tui = [bool]$TuiRequest; pinnedDriver = $(if ($TuiRequest) { $pinnedDriver })
                created = (Get-Date).ToString('o'); started = ''
                status = 'pending'; mode = $(if ($solveOnly) { 'solve-only' } elseif ($doSolve) { 'solve' } else { 'export' })
            }
            $cpuOrder++
        })
        Save-Queue (@($queue) + @($jobs))
        foreach ($job in $jobs) { Write-JobEvent $job 'submitted' }
    } catch {
        # Save-Queue 可能已替换队列、随后才在写交接清单时失败。只清理确实未入队的规格。
        if ($createdDirs.Count) {
            $publishedDirs = @(Get-Queue | ForEach-Object { $_.jobDir })
            foreach ($dir in $createdDirs) {
                if ($publishedDirs -contains $dir) { continue }
                [IO.File]::Delete([IO.Path]::Combine($dir,'job.properties'))
                [IO.Directory]::Delete($dir,$false)
            }
        }
        throw
    } finally { $transaction.Dispose() }
    return $jobs
}

# A desktop handoff has no console handles. Consume its one-shot marker before
# starting any job controllers so their ordinary redirected CLI stays unchanged.
$script:DesktopTicket=$env:COMSOL_TUI_DESKTOP
$env:COMSOL_TUI_DESKTOP=$null
if ($script:DesktopTicket -cnotmatch '^[0-9a-f]{32}$' -or $script:DesktopTicket -cne $env:COMSOL_TUI_LAUNCHER) {
    $script:DesktopTicket=$null
}
$script:UseTerminal = -not ($Classic -or $DryRun -or $Resume -or $KillJob -or $Diag -or $DispatchBatch -or
    $Mode -or $Recipe -or $ModelIndex -or $ProgressStyle -or
    (!$script:DesktopTicket -and ($script:IsRedirected -or [Console]::IsInputRedirected)))
if ($script:UseTerminal) {
    . (Join-Path $ScriptDir 'driver\ConsoleUi.ps1')
    Start-Terminal
    if ($script:UseTerminal) { exit $script:CliExit }
}
if ($DispatchBatch -and ($DispatchBatch -notmatch '^[a-f0-9]{32}$' -or $DryRun -or $Resume -or $Mode -or $Diag -or $KillJob)) {
    throw '无效的调度批次'
}
$script:PStyle = $ProgressStyle
if ([string]::IsNullOrWhiteSpace($script:PStyle)) {
    $script:PStyle = [string](Read-Config).ProgressStyle
    if ([string]::IsNullOrWhiteSpace($script:PStyle)) { $script:PStyle = '2' }
}
if ($env:COMSOL_EXPORT_STYLE) { $script:PStyle = [string]$env:COMSOL_EXPORT_STYLE }
$script:WinDebug = [bool]$WinDebug
Write-Host ''
if (-not $DispatchBatch) { Initialize-FrameGlyphs; Write-Banner }
if (($DryRun -and ($Resume -or $KillJob -or $Diag -or $Mode -eq 'watch')) -or
    ($Resume -and ($Mode -or $KillJob -or $Diag)) -or ($KillJob -and ($Mode -or $Diag))) {
    throw '预演、监视、续跑、诊断和终止参数组合冲突。'
}
# 直接监视和按 ID 终止只使用队列。交互启动、续跑和诊断先检查运行环境。
if ($Mode -eq 'watch') { Watch-Queue; exit 0 }
if (-not $KillJob -and -not $DispatchBatch) {
    Write-Host '  正在检查 COMSOL 安装…' -ForegroundColor DarkGray
    $comsolBatch = Resolve-Comsol $ComsolPath
    $comsolRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $comsolBatch))
    $javaExe    = Join-Path $comsolRoot 'java\win64\jre\bin\java.exe'
    $needsExport = $Mode -ne 'solve-only' -and (-not $Resume -or @(Get-Queue | Where-Object { $_.status -in @('pending','running') -and $_.mode -ne 'solve-only' }).Count)
    if ($needsExport -and -not (Test-Path -LiteralPath $javaExe)) { throw ('找不到 Java: ' + $javaExe) }
    $driverDir  = Join-Path $ScriptDir 'driver'
    if ($needsExport) {
        if (-not (Test-Path -LiteralPath (Join-Path $driverDir 'ExportDriver.class'))) {
            throw ('驱动未编译，先运行: comsolcompile ' + (Join-Path $driverDir 'ExportDriver.java'))
        }

        Write-Host ('  正在检查 COMSOL 导出驱动 ' + $comsolRoot) -ForegroundColor DarkGray -NoNewline
        Assert-DriverFiles $comsolRoot $driverDir
        if ($Diag) { Confirm-InstalledDriver $javaExe $comsolRoot $driverDir }
        Write-Host '  通过' -ForegroundColor Green
    }
}

$solveOnly = $Mode -eq 'solve-only'
$doSolve = $Mode -ne 'export'
if (-not $DispatchBatch -and -not $Mode -and -not $Resume -and -not $KillJob -and -not $Diag -and [string]::IsNullOrWhiteSpace($ModelIndex)) {
    $items = @('求解并导出', '导出模式', '监视模式')
    $mv = Read-Menu '选择模式' $items 1
    if ($mv -le 0) { Write-Host '  已取消，未启动任何作业。' -ForegroundColor Yellow; exit 0 }
    if ($mv -eq 3) { Watch-Queue; exit 0 }
    $doSolve = ($mv -eq 1)
}

if (-not ($Resume -or $KillJob -or $Diag -or $DispatchBatch)) {
    $TuiRequest = $null
    . (Join-Path $ScriptDir 'driver\Submission.ps1')
    if (-not $publishReady -or $DryRun) { exit 0 }
}

[IO.Directory]::CreateDirectory($StateDir) | Out-Null

# 新窗口共享只读句柄。旧版独占写者与该句柄互斥；短时写锁另管队列事务。
$guard = Open-QueueGuard
try {
if ($DispatchBatch) {
    $dirs = @(Get-Queue | Where-Object { $_.cpuBatchId -eq $DispatchBatch } | ForEach-Object { $_.jobDir })
    if (-not $dirs.Count) { throw '找不到这批作业。' }
    Invoke-Scheduler $dirs
    exit $script:CliExit
}

if ($KillJob) {
    $transaction = if ($guard) { Enter-StateWrite }
    try {
        $q = @(Get-Queue)
        Initialize-HandoffStates $q
        if ($KillJob -match '^\d+$') {
            $index = [int]$KillJob
            if ($index -lt 1 -or $index -gt $q.Count) { throw '队列历史序号超出范围' }
            $target = $q[$index-1]
        } else {
            $matchesById = @($q | Where-Object { (Get-JobName $_) -eq $KillJob })
            if ($matchesById.Count -ne 1) { throw ('作业 ID 不存在或不唯一：' + $KillJob) }
            $target = $matchesById[0]
        }
        Write-Host ('  目标: ' + (Get-JobName $target) + '   PID ' + $target.pid) -ForegroundColor Yellow
        if ($target.status -ne 'running' -or (Test-Path -LiteralPath (Join-Path $target.jobDir 'exported'))) {
            Write-Host '  目标当前没有可终止的计算。'; exit 0
        }
        if ($guard) {
            $msg = Stop-OneJob $target
            Save-Queue $q
            Write-Host ('  ' + $msg)
        } else {
            [IO.File]::WriteAllText((Join-Path $target.jobDir 'killed'), (Get-Date).ToString('o'))
            Write-Host '  已请求终止。'
            # 调度器可能停在菜单或刚退出。即便如此也能停止后台作业，队列仍只由持锁者写入。
            Start-Sleep -Seconds 1
            $latest = @(Get-Queue | Where-Object { $_.jobDir -eq $target.jobDir -and $_.status -eq 'running' })
            if ($latest.Count -eq 1 -and -not (Test-Path -LiteralPath (Join-Path $target.jobDir 'exported'))) {
                Write-Host ('  ' + (Stop-OneJob $latest[0]))
            }
        }
        exit 0
    } finally { if ($transaction) { $transaction.Dispose() } }
}

if ($Diag) {
    $cands = @(Get-JobDirectories @(Get-Queue) | ForEach-Object { Get-Item -LiteralPath $_ } |
               Sort-Object LastWriteTime -Descending)
    if ($cands.Count -eq 0) { Write-Host ('  没有可调试的作业: ' + $JobsDir) -ForegroundColor Yellow; exit 1 }
    $jd = $cands[0].FullName
    if ((Read-JobSpec $jd)['export'] -eq '0') { throw '最近的作业为仅求解，没有导出步骤可供诊断。' }
    Write-Host ('  调试运行: ' + $(if ((Split-Path -Leaf $jd) -eq 'log') { Split-Path -Leaf (Split-Path -Parent $jd) } else { Split-Path -Leaf $jd })) -ForegroundColor Cyan
    Write-Host ('  java   : ' + $javaExe)
    Write-Host ('  直接输出到本窗口，崩溃信息会留在屏幕上') -ForegroundColor DarkGray
    $cpD = (Join-Path $comsolRoot 'plugins\*') + ';' + $driverDir
    Push-Location $jd
    $heapArgs = @(Get-HeapArg)
    & $javaExe @heapArgs '-Dfile.encoding=UTF-8' '-Dsun.stdout.encoding=UTF-8' '-Dsun.stderr.encoding=UTF-8' '-Dstdout.encoding=UTF-8' '-Dstderr.encoding=UTF-8' '-cp' $cpD 'ExportDriver' (Join-Path $jd 'job.properties')
    $rc = $LASTEXITCODE
    Pop-Location
    Write-Host ('  退出码: ' + $rc) -ForegroundColor Yellow
    $hs = @(Get-ChildItem -LiteralPath $jd -Filter 'hs_err_pid*.log' -ErrorAction SilentlyContinue)
    if ($hs.Count -gt 0) { Write-Host ('  Java 崩溃日志: ' + $hs[0].FullName) -ForegroundColor Red }
    exit $rc
}

if ($Resume) {
    Write-Host ''
    Write-Host '  接着跑队列里未完成的作业（已关掉的计算不会被杀）' -ForegroundColor Cyan
    Invoke-Scheduler
    exit $script:CliExit
}

$jobs = @(Publish-JobBatch)
Invoke-Scheduler @($jobs | ForEach-Object { $_.jobDir })

} finally { if ($guard) { $guard.Dispose() } }
exit $script:CliExit
