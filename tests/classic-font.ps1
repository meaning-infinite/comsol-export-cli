#requires -Version 5.1
# Run in a real classic console. A native stand-in for the final pause observes its
# character cells while run.bat still owns the window, before any font restoration.
$ErrorActionPreference = 'Stop'
if ($env:WT_SESSION -or $env:TERM_PROGRAM -or $env:SSH_CONNECTION -or [Console]::IsInputRedirected -or [Console]::IsOutputRedirected -or [Console]::IsErrorRedirected) {
    Write-Output 'SKIP classic font test requires an interactive conhost.exe window'
    return
}
$repo = Split-Path -Parent $PSScriptRoot
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$box = Join-Path $tempRoot ('TEMP_cli_cells_' + [guid]::NewGuid().ToString('N'))
$cmd = $env:ComSpec
$oldPath = $env:PATH
$oldLocal = $env:LOCALAPPDATA
$probe = Join-Path $box 'TEMP_cells.exe'
Push-Location -LiteralPath $repo
try {
    [void][IO.Directory]::CreateDirectory($box)
    Add-Type -OutputAssembly $probe -OutputType ConsoleApplication -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
public class Cells {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct Font {
        public int Size, Index; public short Width, Height; public int Family, Weight;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string Name;
    }
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern bool GetCurrentConsoleFontEx(IntPtr handle, bool maximum, ref Font info);
    public static int Main(string[] args) {
        Font f = new Font(); f.Size = Marshal.SizeOf(typeof(Font));
        if (!GetCurrentConsoleFontEx(GetStdHandle(-11), false, ref f)) return 1;
        string report = String.Format("{0} {1}x{2}", f.Name, f.Width, f.Height);
        File.WriteAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,
            args.Length == 0 ? "before.txt" : "during.txt"), report);
        return 0;
    }
}
"@
    $env:LOCALAPPDATA = $box
    $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot;$PSHOME"
    $env:ComSpec = $probe
    & $probe
    if ($LASTEXITCODE -ne 0) { throw 'Cannot measure the starting console font' }
    & $cmd /d /c run.bat -Classic -Modules
    if ($LASTEXITCODE -ne 0) { throw "run.bat failed with exit code $LASTEXITCODE" }
    $before = [IO.File]::ReadAllText((Join-Path $box 'before.txt'))
    $during = [IO.File]::ReadAllText((Join-Path $box 'during.txt'))
    if ($before -cne $during) { throw "Classic console font changed: $before -> $during" }
    Write-Output "PASS classic CLI font and cell size: $before -> $during"
} finally {
    Pop-Location
    $env:ComSpec = $cmd
    $env:PATH = $oldPath
    $env:LOCALAPPDATA = $oldLocal
    if ([IO.Directory]::GetParent($box).FullName -eq $tempRoot -and
        [IO.Path]::GetFileName($box) -like 'TEMP_cli_cells_*' -and [IO.Directory]::Exists($box)) {
        Remove-Item -LiteralPath $box -Recurse -Force
    }
}
