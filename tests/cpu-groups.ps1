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
