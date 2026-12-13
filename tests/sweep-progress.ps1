#requires -Version 5.1
# Synthetic XML and logs only. No COMSOL process, user queue, model or output directory.
$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $PSScriptRoot
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $ScriptDir 'cli.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($fn in $ast.FindAll({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] },$false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Assert($ok, $message) { if (-not $ok) { throw $message }; Write-Output "PASS $message" }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = Join-Path $root ('TEMP_sweep_' + [guid]::NewGuid().ToString('N'))
$xml = @'
<Model>
<ModelParam>
  <expressions name="lo" expr="700[nm]"/>
  <expressions name="hi" expr="if(i&lt;=1,703[nm],if(abs(i-4)==0,703[nm],700[nm]))"/>
  <expressions name="angle" expr="if(i==1||i==4,15[deg],20[deg])"/>
  <expressions name="delta" expr="if(angle&gt;15[deg],0.1[nm],0.5[nm])"/>
</ModelParam>
<StudyList>
  <Study tag="other"><StudyFeatureList><StudyFeature op="Eigenfrequency"/></StudyFeatureList></Study>
  <Study tag="std1"><StudyFeatureList>
    <StudyFeature op="Eigenfrequency"><entityFlags>DISABLED</entityFlags></StudyFeature>
    <StudyFeature op="Parametric">
      <propertyValue name="p:pname" valueMatrix="1|1,'i'"/>
      <propertyValue name="p:punit" valueMatrix="1|1,''"/>
      <propertyValue name="p:plistarr" ValueRows="1,'1 2 3 4'"/>
    </StudyFeature>
    <StudyFeature op="Wavelength">
      <propertyValue name="p:punit" value="nm"/>
      <propertyValue name="p:plist" value="range(lo,delta,hi)" valueMatrix="1|7"/>
    </StudyFeature>
  </StudyFeatureList></Study>
</StudyList>
</Model>
'@
function New-TestArchive([string]$body) {
    $path = Join-Path $dir ([guid]::NewGuid().ToString('N')+'.zip')
    $archive = [IO.Compression.ZipFile]::Open($path,'Create')
    try {
        $writer = [IO.StreamWriter]::new($archive.CreateEntry('dmodel.xml').Open())
        try { $writer.Write($body) } finally { $writer.Dispose() }
    } finally { $archive.Dispose() }
    return $path
}
$script:SolveKinds = @{}
$script:SweepCounters = @{}
$script:SolveMessages = @{}
$script:ProgState = @{}
$clock = [datetime]'2026-04-02 10:00:00'
$script:now = $clock
function Get-Date { $script:now }
try {
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $model = New-TestArchive $xml
    $job = [pscustomobject]@{ jobDir=$dir; model=$model; phase='solve'; mode='solve'; started=$clock.AddSeconds(-90).ToString('o') }
    $log = Join-Path $dir 'solve.log'
    [IO.File]::WriteAllText((Join-Path $dir 'job.properties'), 'study=std1')
    $start = '<---- 研究1 中的“稳态求解器 1”'
    $end = '求解时间：70 s。'
    [IO.File]::WriteAllLines($log,[string[]]@($start,'开始于 2026年4月2日 10:00:00。','参数 lambda0 = 7e-07。','当前进度: 1 % - 组装矩阵'))
    $info = Get-ProgressInfo $job
    $counter = $script:SweepCounters[$dir]
    Assert ($counter.Total -eq 16 -and $counter.Done -eq 0 -and $info.Eta -lt 0) '7+1+1+7 points, excluding disabled study, startup and unfinished first point'
    [IO.File]::AppendAllText($log,'参数 lambda0 = 7.005')
    $counter.Read($log)
    Assert ($counter.Done -eq 0 -and !$counter.Invalid) 'partial line is held until its newline'
    [IO.File]::AppendAllLines($log,[string[]]@('e-7。','参数 lambda0 = 7.01e-7。','参数 lambda0 = 7.015e-7。',
        '参数 lambda0 = 7.02e-7。','参数 lambda0 = 7.025e-7。','参数 lambda0 = 7.03e-7。',$end,'当前进度: 25 % - 组装矩阵'))
    $script:now = $clock.AddSeconds(70)
    $info = Get-ProgressInfo $job
    Assert ($info.Pct -eq 25 -and $counter.Done -eq 7 -and $info.Eta -eq 90) 'native percentage stays visible, ETA uses points since first solver'
    $script:now = $clock.AddSeconds(74)
    Assert ((Get-ProgressInfo $job).Eta -eq 86 -and $counter.Done -eq 7) 'repeated read counts down without duplicate points'
    [IO.File]::AppendAllLines($log,[string[]]@($start,'求解时间：9 s。','<---- Stationary Solver 1','Solution time: 9 s.'))
    $script:now = $clock.AddSeconds(90)
    $script:SolveKinds = @{}
    $script:SweepCounters = @{}
    $script:ProgState = @{}
    $info = Get-ProgressInfo $job
    $counter = $script:SweepCounters[$dir]
    Assert ($counter.Done -eq 9 -and $info.Eta -eq 70) 'resume reconstructs both singletons without parameter lines'
    [IO.File]::AppendAllLines($log,[string[]]@($start,'Parameter lambda0 = 7.3e-7.','Current progress: 80 % - Assembling'))
    $info = Get-ProgressInfo $job
    Assert ($counter.Invalid -and $info.Pct -eq 80 -and $info.Eta -eq 45) 'unexpected wavelength disables point estimates and preserves elapsed fallback'
    $script:now = $clock.AddSeconds(100)
    $job.phase = 'export'
    [IO.File]::WriteAllLines((Join-Path $dir 'progress.txt'),[string[]]@('done=1','total=4','block=1','blocks=2'))
    $info = Get-ProgressInfo $job
    Assert ($info.Eta -lt 0 -and $info.Pct -eq 12) 'export starts fresh and keeps fractional block progress'
    $counter = $null
    $unsupported = New-TestArchive ($xml.Replace('range(lo,delta,hi)','range(lo,unknown(i),hi)'))
    $kind = Get-StudyProgressKind $unsupported std1 ([ref]$counter)
    Assert ($kind -eq 'sweep' -and !$counter) 'unsupported expressions keep the existing progress source'
    $cartesian = $xml.Replace("1|1,'i'","1|2,'i','bias'").Replace("1|1,''","1|2,'',''").Replace(
        "1,'1 2 3 4'","2,'1 2 3 4','-1 1'").Replace('<StudyFeature op="Parametric">','<StudyFeature op="Parametric"><propertyValue name="p:sweeptype" value="filled"/>')
    $kind = Get-StudyProgressKind (New-TestArchive $cartesian) std1 ([ref]$counter)
    Assert ($counter.Total -eq 32) 'Cartesian sweep repeats all windows'
    [IO.File]::WriteAllLines($log,[string[]]@($start,'参数 lambda0 = 7e-7。'))
    $counter.Read($log)
    [IO.File]::WriteAllText($log,'')
    $counter.Read($log)
    Assert ($counter.Invalid) 'truncated log discards a stale point count'
    $counter = $null
    $frequency = $xml.Replace('Wavelength','Frequency').Replace('value="nm"','value="GHz"').Replace('range(lo,delta,hi)','range(2,-0.5,1)')
    $kind = Get-StudyProgressKind (New-TestArchive $frequency) std1 ([ref]$counter)
    [IO.File]::WriteAllLines($log,[string[]]@('<---- Stationary Solver 1','Parameter freq = 2e9.','Parameter freq = 1.5e9.','Parameter freq = 1e9.','Solution time: 35 s.'))
    $counter.Read($log)
    Assert (!$counter.Invalid -and $counter.Total -eq 12 -and $counter.Done -eq 3) 'descending frequency range validates log values in Hz'
    $script:ProgState = @{}
    $null = Get-RecentEta $job sweep-points 1 100 $clock.AddSeconds(60) $clock
    $null = Get-RecentEta $job sweep-points 2 100 $clock.AddSeconds(70) $clock
    $eta = Get-RecentEta $job sweep-points 3 100 $clock.AddSeconds(80) $clock
    Assert ($eta -eq 970) 'continuous monitoring excludes first point setup'
    $eta = Get-RecentEta $job sweep-points 4 100 $clock.AddSeconds(100) $clock
    Assert ($eta -eq 1280) 'uneven increments retain measured average'
    $eta = Get-RecentEta $job sweep-points 4 200 $clock.AddSeconds(110) $clock
    Assert ($eta -lt 0) 'changed total restarts point sampling'
    $script:ProgState = @{}
    $null = Get-RecentEta $job sweep-points 10 100 $clock.AddSeconds(200) $clock
    $null = Get-RecentEta $job sweep-points 11 100 $clock.AddSeconds(210) $clock
    $eta = Get-RecentEta $job sweep-points 12 100 $clock.AddSeconds(220) $clock
    Assert ($eta -eq (88 * (0.75 * 220 / 12 + 0.25 * 10))) 'recent speed changes cannot displace the entire scan history'
    $counter = $null
    $cyclic = $xml.Replace('expr="700[nm]"','expr="lo"')
    $kind = Get-StudyProgressKind (New-TestArchive $cyclic) std1 ([ref]$counter)
    Assert ($kind -eq 'sweep' -and !$counter) 'cyclic parameter references fall back without recursion overflow'
} finally {
    if ([IO.Path]::GetDirectoryName($dir) -eq $root.TrimEnd('\') -and
        [IO.Path]::GetFileName($dir) -like 'TEMP_sweep_*' -and [IO.Directory]::Exists($dir)) {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}
