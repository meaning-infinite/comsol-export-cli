#requires -Version 5.1
# Only opaque local fixtures and a fake queue. Never invoke a solver.
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'driver/CpuPlacement.ps1')
. (Join-Path $repo 'driver/ConsoleUi.ps1')
Import-CliRuntime
$script:CliVersion='v2.7.0'
$base=Join-Path ([IO.Path]::GetTempPath()) ('TEMP_devices_'+[guid]::NewGuid().ToString('N'))
$modelsHome=Join-Path $base 'models'
$JobsDir=Join-Path $base 'output'
$null=[IO.Directory]::CreateDirectory($modelsHome)
$null=[IO.Directory]::CreateDirectory($JobsDir)
$groups=[ComsolCli.CpuGroup[]]@([ComsolCli.CpuGroup]@{Id=0;Count=8;Idle=4})
$ui=[ComsolCli.Terminal]::new($script:CliVersion,$groups)
function Send-Key($key,[bool]$ctrl=$false){$ui.Key($key,0,$false,$ctrl)}
function Verify-Device($condition,$name){if(!$condition){throw $name};"PASS $name"}
function Get-Queue { $items }
function Get-Recipes {param([switch]$NamesOnly) [pscustomobject]@{Name='配方';Path='mock'}}
function Get-ModelFiles($folder) {
    foreach($f in [IO.Directory]::GetFiles($folder,'*.mph')){
        [pscustomobject]@{Name=[IO.Path]::GetFileName($f);FullName=$f;Entry=[pscustomobject]@{Path=$f}}
    }
}
function ConvertTo-TerminalRow($job) {
    [ComsolCli.UiJob]@{Dir=$job.jobDir;Status='done';Name=$job.name;Pct=100;When='01-01 12:30';Stage='完成'}
}
function Open-QueueGuard { [IO.MemoryStream]::new() }
function Submit-Terminal($request,$catalog,$terminalSession,$view) {
    if($Root -ne $base -or $catalog.Source.Count -ne 1 -or $request.Mode -ne 1 -or $catalog.Source[0].Name -ne '样本.mph'){throw 'wrong submission'}
    $script:dispatches++
}
$dispatches=0
try {
    $pair=New-WorkspaceLink $modelsHome (Join-Path $base 'device.pair') $false
    $ui.SetCatalog(@('本机一','本机二'),@(),@('本机配方'))
    $ui.SetSample($groups)
    $ui.SetDevice($true,$true,$true,'2 ms')
    Send-Key D $true; Send-Key S; Send-Key Enter
    $switch=$ui.Next(0)
    Verify-Device ($switch.Kind -eq 'Switch' -and $switch.Mode -eq 1) 'Ctrl+D and switch by keyboard'
    $ui.SwitchDevice($true)
    $m='模型_20261222_123456_abcdef12'
    $dir=[IO.Directory]::CreateDirectory((Join-Path $modelsHome $m)).FullName
    [IO.File]::WriteAllText((Join-Path $dir '样本.mph'),'fixture only')
    $jobpath=[IO.Directory]::CreateDirectory((Join-Path $JobsDir 'job01')).FullName
    $items=@([pscustomobject]@{jobDir=$jobpath;name='我的结果';status='done'},
             [pscustomobject]@{jobDir=($JobsDir+'-other\job02');name='别人的结果';status='done'})
    $state=New-WorkspaceState
    $state.Root=$base
    $state.Session=@{}
    Publish-Workspace $pair $state $ui
    $flags=[Reflection.BindingFlags]'NonPublic,Instance'
    $json=$pair.GetType().GetField('published',$flags).GetValue($pair)
    $state.Frame=ConvertFrom-Json -InputObject $json
    Verify-Device ($state.Frame.Jobs.Count -eq 1 -and !$json.Contains('别人的结果') -and !$json.Contains('TEMP_devices_')) 'workspace scope and privacy'
    Show-Workspace $state ([pscustomobject]@{Source=@()}) $ui
    $frame=$ui.Frame(115,30)-join ''
    Verify-Device ($frame.Contains('样本.mph') -and $frame.Contains('课题组电脑') -and !$frame.Contains('本机一')) 'remote catalog'
    Send-Key Enter
    $cmd=$ui.Next(0)
    Verify-Device ($cmd.Kind -eq 'Submit' -and $cmd.Remote) 'submit stays on selected device'
    $ui.Notify('')
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=1;$q.Mode=1;$q.Group=-1;$q.Recipes=[string[]]@();$q.Model=$m
    Invoke-WorkspaceRequest $q $state $ui ([Collections.ArrayList]::new())
    Verify-Device ($dispatches -eq 1) 'allowlisted model reaches mock scheduler'
    $q.Model='..\unexpected'
    try {Invoke-WorkspaceRequest $q $state $ui ([Collections.ArrayList]::new())}catch{}
    Verify-Device ($dispatches -eq 1) 'unlisted model rejected'
    Send-Key P;Send-Key D
    $download=$ui.Next(0)
    Verify-Device ($download.Kind -eq 'Download' -and $download.Remote) 'D selects remote job'
    $q.Action=3;$q.Job=$download.JobDir
    Invoke-WorkspaceRequest $q $state $ui ([Collections.ArrayList]::new())
    Verify-Device ($q.LocalFolder -eq $jobpath) 'opaque job id resolves inside workspace'
    $ui.Notify('')
    $ui.SetDevice($true,$false,$true,'')
    Verify-Device (($ui.Frame(115,30)-join '').Contains('我的结果')) 'keep last progress while offline'
    Send-Key N; Send-Key Enter
    Verify-Device ($null -eq $ui.Next(0)) 'never fall back to local submission'
    $ui.SwitchDevice($false)
    Verify-Device (($ui.Frame(115,30)-join '').Contains('本机一')) 'original local catalog restored'
} finally {
    $ui.Dispose()
    if($pair){$pair.Dispose()}
    if((Split-Path -Parent $base) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($base) -match '^TEMP_devices_[0-9a-f]{32}$'){
        Remove-Item -LiteralPath $base -Force -Recurse
    }
}
