#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../driver/CpuGroups.cs'))
$tests = @"
namespace ComsolCli {
    public static class CpuGroupAffinityTest {
        static CpuGroups.Affinity Entry(ushort group, ulong mask) {
            return new CpuGroups.Affinity { Group=group, Mask=new UIntPtr(mask) };
        }
        static void Reject(CpuGroups.Affinity[] entries, int bytes) {
            try { CpuGroups.ValidateAffinity(entries, bytes, 2, UInt64.MaxValue); }
            catch (InvalidDataException) { return; }
            throw new Exception("Invalid binding passed verification");
        }
        public static void Run() {
            var entries = new[] { Entry(0,0), Entry(1,0), Entry(2,UInt64.MaxValue), Entry(3,1) };
            int stride = Marshal.SizeOf(typeof(CpuGroups.Affinity));
            int bytes = 3 * stride;
            CpuGroups.ValidateAffinity(entries, bytes, 2, UInt64.MaxValue);
            CpuGroups.ValidateAffinity(new[] { entries[2] }, stride, 2, UInt64.MaxValue);
            Reject(entries, bytes - 1);
            Reject(entries, 5 * stride);
            Reject(entries, 2 * stride);
            Reject(entries, 4 * stride);
            entries[2] = Entry(2, UInt64.MaxValue >> 1);
            Reject(entries, bytes);
            entries[1] = entries[2] = Entry(2, UInt64.MaxValue);
            Reject(entries, bytes);
        }
    }
}
"@
Add-Type -TypeDefinition ($source + [Environment]::NewLine + $tests)
[ComsolCli.CpuGroupAffinityTest]::Run()
Write-Output 'PASS synthetic multi-group buffers: G2 full mask, record length and unintended affinity'

. (Join-Path $PSScriptRoot '../driver/CpuPlacement.ps1')
function Assert-Selection([double[]]$idlePercent, [int]$expected, [int]$cores = 0, $reserved = @{}) {
    $sizes = @(64,24,64)
    $groups = @(for ($i = 0; $i -lt $sizes.Count; $i++) {
        [pscustomobject]@{Id=$i;Count=$sizes[$i];Idle=$sizes[$i] * $idlePercent[$i] / 100.0}
    })
    foreach ($order in @(,($groups)) + @(,($groups[2..0]))) {
        $result = Select-CpuGroup $order $cores $reserved
        if ($expected -lt 0) {
            if ($null -ne $result) { throw 'An oversized request was bound to one group' }
        } elseif ($null -eq $result -or $result.Id -ne $expected) { throw "Expected G$expected for $idlePercent, got G$($result.Id)" }
    }
}
Assert-Selection @(0,0,99.7) 2
Assert-Selection @(0,0,0) 0
Assert-Selection @(25,25,25) 0
Assert-Selection @(0,5,1) 2
Assert-Selection @(0,5,0) 0
Assert-Selection @(0,5.1,0) 0
Assert-Selection @(0,21,0) 1
Assert-Selection @(20,40,0) 1
Assert-Selection @(1,99,2) 1
Assert-Selection @(1,99,2) 2 32
Assert-Selection @(0,2,0) 0 0 @{0=64;2=64}
Assert-Selection @(100,100,100) -1 65
Write-Output 'PASS group ranking: large groups first, small group only when it alone is idle, ties and requested cores'

$sizes = @(64,64,64)
function Check-Initial([double[]]$idlePercent, [int[]]$expected, [int]$cores = 0, $active = @()) {
    $groups = @(for ($i = 0; $i -lt $sizes.Count; $i++) {
        [pscustomobject]@{Id=$i;Count=$sizes[$i];Idle=$sizes[$i] * $idlePercent[$i] / 100.0}
    })
    $actual = @(Get-InitialCpuAssignments $groups $cores $expected.Count $active)
    if (($actual -join ',') -ne ($expected -join ',')) { throw "Initial plan $idlePercent yielded $actual, expected $expected" }
}
Check-Initial @(90,85,5) @(0,1,0,1)
Check-Initial @(90,5,85) @(0,2,0,2)
Check-Initial @(5,5,90) @(2,2,2)
$sizes = @(64,24,64)
Check-Initial @(5,90,5) @(1,1)
Check-Initial @(5,90,5) @(0,2) 32
Check-Initial @(5,5,4) @(0,2,0)
Check-Initial @(90,95,99) @(2,0,1,2)
Check-Initial @(90,95,99) @(2,0,2) 32
Check-Initial @(90,20,99) @(2,0,2)
Check-Initial @(15,95,99) @(2,1,2)
$loading = @{status='running';cpuGroup=2;cpuBoundUtc=[datetime]::UtcNow.AddMinutes(-2).ToString('o')}
$queued = @{status='pending';requestedCpuGroup=0}
Check-Initial @(90,95,99) @(0,1,2) 0 @($loading)
Check-Initial @(90,95,99) @(1) 0 @($loading,$queued)
Check-Initial @(90,95,99) @(2) 0 @(@{status='done';cpuGroup=2})
Write-Output 'PASS mixed-size groups spread idle jobs, respect explicit cores and reserve queued or loading workers across windows'
Write-Output 'PASS A/B/C initial placement, shared idle groups, sole idle small group and all-busy 64-processor fallback'

# A real recorder launches a deliberately stalled child. The other phase must finish
# and closing the first attempt's job must release its entire process tree.
$temp = Join-Path ([IO.Path]::GetTempPath()) ('TEMP_cpu_timeout_' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
try {
    $fixture = Join-Path $temp 'TEMP_delayed.exe'
    $program = @"
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;
public class DelayedProbe {
    public static int Main(string[] args) {
        if (Environment.CurrentDirectory.EndsWith("_solve_1")) {
            File.WriteAllText("child.pid", Process.GetCurrentProcess().Id.ToString());
            Thread.Sleep(120000);
        }
        Console.WriteLine("G" + args[0]);
        return 0;
    }
}
"@
    Add-Type -TypeDefinition $program -OutputAssembly $fixture -OutputType ConsoleApplication
    $group = [ComsolCli.CpuGroups]::Topology()[0]
    $normal = [ComsolCli.CpuGroups]::Start($group,$fixture,([string]$group.Id),$temp,(Join-Path $temp 'normal.out'),(Join-Path $temp 'normal.err'))
    try {
        if (-not $normal.WaitForExit(5000) -or $normal.ExitCode -ne 0 -or
            [IO.File]::ReadAllText((Join-Path $temp 'normal.out')).Trim() -ne ('G' + $group.Id)) {
            throw 'Production worker did not survive the launch handle closing'
        }
    } finally { $normal.Dispose() }
    $checks = @(foreach ($phase in 'solve','export') { [pscustomobject]@{Group=$group;Phase=$phase;Status='';Detail=''} })
    Invoke-CpuProbeRound $checks $fixture $temp 1 5000
    if ($checks[0].Status -ne '超时' -or $checks[1].Status -ne '✓') { throw ('Unexpected first round: ' + ($checks.Status -join ', ')) }
    $childId = [int][IO.File]::ReadAllText((Join-Path $temp ('G{0}_solve_1/child.pid' -f $group.Id)))
    $child = Get-Process -Id $childId -ErrorAction SilentlyContinue
    if ($child) {
        try { if (-not $child.WaitForExit(2000)) { throw 'Timed-out probe child survived disposal' } } finally { $child.Dispose() }
    }
    Invoke-CpuProbeRound @($checks | Where-Object Status -eq '超时') $fixture $temp 2 5000
    if (@($checks | Where-Object Status -ne '✓').Count -or
        (Test-Path -LiteralPath (Join-Path $temp ('G{0}_export_2' -f $group.Id)))) { throw 'Retry failed or repeated a completed phase' }
    Write-Output 'PASS timed-out solve, successful export, child cleanup and successful isolated retry'
} finally {
    $target = [IO.Path]::GetFullPath($temp)
    if ([IO.Path]::GetDirectoryName($target) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($target) -match '^TEMP_cpu_timeout_[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
