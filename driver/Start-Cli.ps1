#requires -Version 5.1
# run.bat 的交互窗口使用专用字体。管道、SSH 和旧终端在原控制台运行。
$ErrorActionPreference = 'Stop'
$script:ProfileFile = Join-Path $PSScriptRoot 'terminal-profile.json'
$script:CliFile = Join-Path (Split-Path -Parent $PSScriptRoot) 'cli.ps1'
$script:PowerShellExe = Join-Path $PSHOME 'powershell.exe'
$script:LauncherFile = $PSCommandPath

function Start-CliProgram([string]$exe, [string[]]$arguments) {
    # .NET Framework 没有 ArgumentList，按 Windows argv 规则保留空串、引号和末尾反斜杠。
    $quoted = foreach ($value in $arguments) {
        if ($value -and $value -notmatch '[\s"]') { $value; continue }
        '"' + (($value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $start = [Diagnostics.ProcessStartInfo]::new($exe, ($quoted -join ' '))
    $start.WorkingDirectory = (Get-Location).ProviderPath
    $start.UseShellExecute = $false
    return [Diagnostics.Process]::Start($start)
}

function Set-ClassicCliFont {
    try {
        if (-not ('ComsolCli.ClassicFont' -as [type])) {
            Add-Type -Namespace ComsolCli -Name ClassicFont -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
public struct FontInfo {
    public uint Size, Index;
    public short Width, Height;
    public int Family, Weight;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string Face;
}
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int id);
[DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
public static extern bool GetCurrentConsoleFontEx(IntPtr handle, bool max, ref FontInfo font);
[DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
public static extern bool SetCurrentConsoleFontEx(IntPtr handle, bool max, ref FontInfo font);
'@
        }
        $handle = [ComsolCli.ClassicFont]::GetStdHandle(-11)
        $old = New-Object 'ComsolCli.ClassicFont+FontInfo'
        $old.Size = [Runtime.InteropServices.Marshal]::SizeOf($old)
        if (-not [ComsolCli.ClassicFont]::GetCurrentConsoleFontEx($handle,$false,[ref]$old) -or $old.Face -eq 'Consolas') { return }
        $font = $old
        $font.Face = 'Consolas'; $font.Width = 0; $font.Family = 54
        if ([ComsolCli.ClassicFont]::SetCurrentConsoleFontEx($handle,$false,[ref]$font)) { return $old }
    } catch { }
}

function Invoke-CliHere([string[]]$arguments) {
    $old = if ($script:Interactive -and -not $env:WT_SESSION -and -not $env:TERM_PROGRAM) { Set-ClassicCliFont }
    try {
        $child = Start-CliProgram $script:PowerShellExe (@('-NoProfile','-ExecutionPolicy','Bypass','-File',$script:CliFile) + $arguments)
        try { $child.WaitForExit(); $code = $child.ExitCode } finally { $child.Dispose() }
        [Console]::WriteLine()
        $pause = Start-CliProgram $env:ComSpec @('/d','/c','pause')
        try { $pause.WaitForExit() } finally { $pause.Dispose() }
        return $code
    } finally {
        if ($old) { [void][ComsolCli.ClassicFont]::SetCurrentConsoleFontEx([ComsolCli.ClassicFont]::GetStdHandle(-11),$false,[ref]$old) }
    }
}

function Get-FontTerminal {
    $cmd = Get-Command wt.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { return }
    # 便携版直接读版本；应用执行别名本身没有版本资源。
    $binary = Get-Item -LiteralPath (Join-Path (Split-Path -Parent $cmd.Source) 'WindowsTerminal.exe') -ErrorAction SilentlyContinue
    if ($binary -and $binary.VersionInfo.FileMajorPart -gt 0) {
        $version = [version]::new($binary.VersionInfo.FileMajorPart,$binary.VersionInfo.FileMinorPart)
    } else {
        $aliases = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\WindowsApps'
        if ((Split-Path -Parent $cmd.Source) -ne $aliases) { return }
        $package = Get-AppxPackage -Name Microsoft.WindowsTerminal -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $package) { $package = Get-AppxPackage -Name Microsoft.WindowsTerminalPreview -ErrorAction SilentlyContinue | Select-Object -First 1 }
        if ($package) { $version = [version]$package.Version }
    }
    if ($version -and $version -ge [version]'1.21') { return $cmd.Source }
}

function Install-CliFontProfile([string]$localAppData) {
    $dir = Join-Path $localAppData 'Microsoft\Windows Terminal\Fragments\ComsolExportCli'
    $target = Join-Path $dir 'terminal-profile.json'
    if ([IO.File]::Exists($target)) { return }
    [void][IO.Directory]::CreateDirectory($dir)
    $temp = Join-Path $dir ('TEMP_' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::Copy($script:ProfileFile,$temp)
        try { [IO.File]::Move($temp,$target) }
        catch [IO.IOException] { if (-not [IO.File]::Exists($target)) { throw } }
    } finally { [IO.File]::Delete($temp) }
}

# wt.exe 可以把新窗口交给已运行的终端进程。由实际标签页报告退出码，保留 run.bat 的同步语义。
function Invoke-CliTab([string]$pipeName) {
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $pipeName, 'InOut')
    try {
        try { $pipe.Connect(8000) } catch [TimeoutException] { return 0 }
        $writer = [IO.StreamWriter]::new($pipe); $writer.AutoFlush = $true
        $reader = [IO.StreamReader]::new($pipe)
        $writer.WriteLine([string]$env:WT_PROFILE_ID)
        $line = $reader.ReadLine()
        if (-not $line) { return 0 }
        $request = $line | ConvertFrom-Json
        Set-Location -LiteralPath $request.Directory
        $code = Invoke-CliHere $request.Arguments
        try { $writer.WriteLine([string]$code) } catch [IO.IOException] { } # 调用方可能已关窗。
        return $code
    } finally { $pipe.Dispose() }
}

function Open-CliFontWindow([string[]]$arguments) {
    $sent = $false
    $pipe = $null
    try {
        $profileId = (Get-Content -LiteralPath $script:ProfileFile -Raw -Encoding UTF8 | ConvertFrom-Json).profiles[0].guid
        if ($env:WT_PROFILE_ID -eq $profileId) { return }
        $terminal = Get-FontTerminal
        if (-not $terminal) { return }
        Install-CliFontProfile $env:LOCALAPPDATA
        $name = 'comsol-cli-' + [guid]::NewGuid().ToString('N')
        $acl = [IO.Pipes.PipeSecurity]::new()
        $acl.AddAccessRule([IO.Pipes.PipeAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User,'FullControl','Allow'))
        $pipe = [IO.Pipes.NamedPipeServerStream]::new($name,'InOut',1,'Byte','Asynchronous',4096,4096,$acl)
        $connect = $pipe.BeginWaitForConnection($null,$null)
        try { $size = '{0},{1}' -f [Console]::WindowWidth,[Console]::WindowHeight }
        catch [IO.IOException] { $size = '88,45' }
        # WT 用分号分隔多个动作；命令行中只有固定入口和本次管道名，作业参数经管道传递。
        $entry = $script:LauncherFile.Replace(';','\;')
        $launch = Start-CliProgram $terminal @('-w','new','--size',$size,'new-tab','-p',$profileId,'--inheritEnvironment',
            $script:PowerShellExe,'-NoProfile','-ExecutionPolicy','Bypass','-File',$entry,'-ComsolTerminalPipe',$name)
        $launch.Dispose()
        if (-not $connect.AsyncWaitHandle.WaitOne(10000)) { return }
        $pipe.EndWaitForConnection($connect)
        $reader = [IO.StreamReader]::new($pipe)
        $ready = $reader.ReadLineAsync()
        if (-not $ready.Wait(3000) -or $ready.Result -ne $profileId) { return }
        $writer = [IO.StreamWriter]::new($pipe); $writer.AutoFlush = $true
        $request = @{ Directory=(Get-Location).ProviderPath; Arguments=$arguments }
        $sent = $true
        $writer.WriteLine((ConvertTo-Json -InputObject $request -Compress))
        $result = $reader.ReadLine()
        if ($result -match '^-?\d+$') { return [int]$result }
        return 1
    } catch {
        # 收到请求的标签页可能已启动作业；断线后不能在原窗口重复执行。
        Write-Verbose $_.Exception.Message
        if ($sent) { return 1 }
    } finally { if ($pipe) { $pipe.Dispose() } }
}

$script:Interactive = $Host.Name -eq 'ConsoleHost' -and -not $env:SSH_CONNECTION -and
    -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and -not [Console]::IsErrorRedirected
if ($args.Count -eq 2 -and $args[0] -eq '-ComsolTerminalPipe' -and $args[1] -cmatch '^comsol-cli-[0-9a-f]{32}$') {
    exit (Invoke-CliTab $args[1])
}
if ($script:Interactive) {
    $result = Open-CliFontWindow $args
    if ($null -ne $result) { exit $result }
}
exit (Invoke-CliHere $args)
