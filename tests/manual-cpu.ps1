#requires -Version 5.1
# A three-group topology exercises menu indices and the exact requested ID on a single-group test host.
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
namespace ComsolCli {
    public class CpuGroups {
        public int Id, Count;
        public double Idle;
        public static int Started = -1;
        public static CpuGroups[] Topology() { return new[] {
            new CpuGroups { Id=0, Count=64, Idle=63 }, new CpuGroups { Id=1, Count=24, Idle=12 },
            new CpuGroups { Id=2, Count=64, Idle=1 } }; }
        public static CpuGroups[] Sample() { return Topology(); }
        public static object Start(CpuGroups g, string exe, string args, string dir, string output, string error) {
            Started=g.Id; return new object();
        }
    }
}
"@
. (Join-Path $PSScriptRoot '../driver/CpuPlacement.ps1')
function Read-Menu($Title, $Items, $Default, [switch]$Quiet) {
    if ($Items.Count -ne 3 -or $Items[0] -notmatch '^G0' -or $Items[1] -notmatch '^G2' -or
        $Items[2] -ne '取消本次作业') { throw 'Group list did not filter by requested cores' }
    return 2
}
function Set-JobProp($job,$name,$value) { $job[$name] = $value }
function Start-Process { throw 'Unexpected system scheduling fallback' }
$selected = Read-RequestedCpuGroup 32
if ($selected -ne 2) { throw 'Filtered menu index did not resolve to G2' }
$job = @{requestedCpuGroup=$selected; cores=32}
$log = Join-Path ([IO.Path]::GetTempPath()) ('TEMP_manual_group_' + [guid]::NewGuid().ToString('N') + '.log')
try {
    $null = Start-CpuWorker $job @{} $log @()
    if ([ComsolCli.CpuGroups]::Started -ne 2 -or $job.cpuGroup -ne 2) { throw 'Manual G2 was replaced by the less busy G0' }
    foreach ($id in @(1,99)) {
        $job.requestedCpuGroup = $id
        $errorText = ''
        try { $null = Start-CpuWorker $job @{} $log @() } catch { $errorText = $_.Exception.Message }
        if ($errorText -notlike "无法在指定的 G$id 启动*" -or $null -ne $job.cpuGroup -or [ComsolCli.CpuGroups]::Started -ne 2) {
            throw "Invalid G$id was silently accepted"
        }
    }
    Write-Output 'PASS filtered G2 selection, manual override, insufficient capacity and missing group'
} finally { [IO.File]::Delete($log) }
