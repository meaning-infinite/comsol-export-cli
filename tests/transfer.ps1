#requires -Version 5.1
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
$source=(@('TerminalLink.cs','PairedWorkspace.cs','LinkAccess.cs','LinkRoutes.cs','SoftwareLog.cs')|ForEach-Object {
    [IO.File]::ReadAllText((Join-Path $repo "driver/$_"))
}) -join [Environment]::NewLine
$source=$source.Replace('if(!ValidAddress(ip)||port<1024)','if(!IPAddress.IsLoopback(ip)||port<1024)')
$source+=@'
namespace ComsolCli {
    using System;
    using System.IO;
    using System.Net;
    using System.Threading;
    public sealed partial class TerminalLink {
        public static void WaitFixture(TerminalLink link,string mode){
            for(int i=0;i<300;i++){
                lock(link.gate){
                    if(link.stage==mode)return;
                    if(link.stage=="error")throw new Exception(link.note);
                }
                Thread.Sleep(40);
            }
            throw new Exception("Timeout: "+mode+" / "+link.stage);
        }
        public static void PairFixture(TerminalLink a,TerminalLink b){
            a.personal=true;
            a.Start(delegate{a.Host(IPAddress.Loopback);});
            WaitFixture(a,"invite");
            string code=a.invitation;
            b.Start(delegate{b.Join(code);});
            WaitFixture(b,"ready");WaitFixture(a,"ready");
        }
        public static void SetPeerMask(TerminalLink link,int peer,int agent){
            lock(link.gate){link.peerMask=peer;link.agentMask=agent;}
        }
        public static bool RejectsIncomingFixture(string folder,string name){
            string path;
            try { using(var stream=CreateIncomingFile(folder,name,out path)){} return false; }
            catch(InvalidDataException){ return true; }
        }
    }
}
'@
Add-Type -TypeDefinition $source -ReferencedAssemblies System.dll,System.Core.dll,System.Security.dll,System.Windows.Forms.dll,System.Web.Extensions.dll
. (Join-Path $repo 'driver/Workspace.ps1')

function Assert($test,$name) { if (-not $test) { throw $name }; Write-Output "PASS $name" }
function Hash-Bytes([byte[]]$data) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($sha.ComputeHash($data)) } finally { $sha.Dispose() }
}
function Hash-File([string]$path) {
    $sha=[Security.Cryptography.SHA256]::Create()
    $stream=[IO.File]::OpenRead($path)
    try { return [Convert]::ToBase64String($sha.ComputeHash($stream)) }
    finally { $stream.Dispose(); $sha.Dispose() }
}
function New-BigFile([string]$path,[long]$length) {
    $chunk=New-Object byte[] (1MB)
    $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($chunk) } finally { $rng.Dispose() }
    $fs=[IO.File]::Create($path)
    try {
        [long]$left=$length
        while ($left -gt 0) {
            $n=[int][Math]::Min([long]$chunk.Length,$left)
            $fs.Write($chunk,0,$n)
            $left-=$n
        }
    } finally { $fs.Dispose() }
}
function Wait-Request($link) {
    for ($i=0;$i -lt 300;$i++) {
        $q=$link.Take()
        if ($q) { return $q }
        Start-Sleep -Milliseconds 20
    }
    throw 'Timed out waiting for a file request'
}
function Finish-Request($link) {
    [ComsolCli.TerminalLink]::WaitFixture($link,'ready')
    return $link.Finish()
}

$base=Join-Path ([IO.Path]::GetTempPath()) ('TEMP_transfer_'+[guid]::NewGuid().ToString('N'))
$control=Join-Path $base 'control'
$compute=Join-Path $base 'compute'
[void][IO.Directory]::CreateDirectory($control)
[void][IO.Directory]::CreateDirectory($compute)
$a=$null
$b=$null
try {
    $a=[ComsolCli.TerminalLink]::new($control,(Join-Path $control 'device.pair'),$false)
    $b=[ComsolCli.TerminalLink]::new($compute,(Join-Path $compute 'device.pair'),$false)
    [ComsolCli.TerminalLink]::PairFixture($a,$b)
    Assert ($a.Allows(4,$false) -and $a.Allows(5,$false) -and !$a.Allows(4,$true) -and !$a.Allows(5,$true)) 'temporary transfers allow the paired human but never an Agent'
    [ComsolCli.TerminalLink]::SetPeerMask($b,7,15)
    Assert (!$b.Allows(4,$true) -and !$b.Allows(5,$true)) 'all Agent permission bits still cannot enable file transfer'
    [ComsolCli.TerminalLink]::SetPeerMask($b,2,0)
    Assert ($b.Allows(4,$false) -and !$b.Allows(5,$false)) 'send follows the compute-side Submit permission'
    [ComsolCli.TerminalLink]::SetPeerMask($b,4,0)
    Assert (!$b.Allows(4,$false) -and $b.Allows(5,$false)) 'receive follows the compute-side Download permission'
    [ComsolCli.TerminalLink]::SetPeerMask($b,7,0)

    $inbox=Join-Path $b.PairRoot 'inbox'
    $bState=@{Root=$b.PairRoot}
    $name='参数 样品.bin'
    $src=Join-Path $control $name
    $bytes=New-Object byte[] 131123
    for ($i=0;$i -lt $bytes.Length;$i++) { $bytes[$i]=[byte](($i*37+11)%256) }
    [IO.File]::WriteAllBytes($src,$bytes)
    $srcHash=Hash-Bytes $bytes
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=4;$q.LocalFile=$src
    Assert $a.Queue($q) 'queue a manual send'
    $in=Wait-Request $b
    Assert ($in.Action -eq 4 -and !$in.Agent -and $in.Accepted -and $in.FileName -eq $name) 'send reaches the compute inbox as an accepted request'
    $saved=$in.SavedFile
    Assert ($saved -and [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($saved)) -ieq [IO.Path]::GetFullPath($inbox) -and
        [IO.File]::Exists($saved) -and [IO.Path]::GetFileName($saved) -eq $name -and (Hash-File $saved) -eq $srcHash) 'compute streams the original bytes into its workspace inbox'
    Invoke-WorkspaceRequest $in $bState $null $null
    Assert ($in.Result.Contains($saved)) 'compute handler reports the saved inbox path'
    $in.Completed=$true
    $done=Finish-Request $a
    Assert ($done -and $done.Accepted -and $done.Result.Contains($saved)) 'control receives the saved compute-side path'

    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=4;$q.LocalFile=$src
    Assert $a.Queue($q) 'queue a duplicate filename'
    $in=Wait-Request $b
    $again=$in.SavedFile
    Assert ($again -ne $saved -and [IO.File]::Exists($again) -and [IO.Path]::GetFileName($again) -eq '参数 样品 (2).bin' -and
        (Hash-File $again) -eq $srcHash) 'a duplicate filename gets a separate new file'
    Invoke-WorkspaceRequest $in $bState $null $null
    $in.Completed=$true
    $done=Finish-Request $a
    Assert ($done.Accepted -and (Hash-File $saved) -eq $srcHash -and $done.Result.Contains($again)) 'receiving a duplicate never overwrites the first file'

    $replyName='结果 值.csv'
    $replyBytes=[Text.Encoding]::UTF8.GetBytes("波长,透过率`n808,0.97`n")
    $replySource=Join-Path $compute $replyName
    [IO.File]::WriteAllBytes($replySource,$replyBytes)
    $replyHash=Hash-Bytes $replyBytes
    $dest=Join-Path $control '收到'
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$dest
    Assert $a.Queue($q) 'queue a receive request'
    $in=Wait-Request $b
    Assert ($in.Action -eq 5 -and !$in.Agent -and [string]::IsNullOrEmpty($in.LocalFolder) -and
        [string]::IsNullOrEmpty($in.FileName)) 'receive request asks compute to choose a file without exposing the destination'
    $in.FileName=$replyName;$in.LocalFile=$replySource
    $in.Accepted=$true;$in.Completed=$true
    $done=Finish-Request $a
    Assert ($done -and $done.Accepted -and [IO.Path]::GetFileName($done.LocalFolder) -eq $replyName -and
        (Hash-File $done.LocalFolder) -eq $replyHash) 'compute file arrives in the selected control directory'

    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$dest
    Assert $a.Queue($q) 'queue a second receive request'
    $in=Wait-Request $b
    $in.FileName=$replyName;$in.LocalFile=$replySource
    $in.Accepted=$true;$in.Completed=$true
    $doneAgain=Finish-Request $a
    Assert ($doneAgain.Accepted -and $doneAgain.LocalFolder -ne $done.LocalFolder -and
        [IO.Path]::GetFileName($doneAgain.LocalFolder) -eq '结果 值 (2).csv' -and
        (Hash-File $doneAgain.LocalFolder) -eq $replyHash) 'received duplicate also gets a new name on the control computer'

    $before=@([IO.Directory]::GetFiles($dest)).Count
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$dest
    Assert $a.Queue($q) 'queue a receive request that the compute user cancels'
    $in=Wait-Request $b
    $in.Result='计算端已取消选择文件';$in.Accepted=$false;$in.Completed=$true
    $done=Finish-Request $a
    Assert (!$done.Accepted -and $done.Result.Contains('取消') -and @([IO.Directory]::GetFiles($dest)).Count -eq $before) 'cancelling on the compute side writes no file'

    $bigName='大文件 流式传输.bin'
    $bigSrc=Join-Path $control $bigName
    $bigSize=[long](64MB+1MB+123)
    New-BigFile $bigSrc $bigSize
    $bigHash=Hash-File $bigSrc

    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=4;$q.LocalFile=$bigSrc
    Assert $a.Queue($q) 'queue a file larger than the old 64 MiB in-memory limit'
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $in=$null;$sendSeenA=$false;$recvSeenB=$false;$sendNoteA='';$recvNoteB=''
    while (-not $in) {
        if ($watch.Elapsed.TotalSeconds -gt 120) { throw 'Timed out sending the large file' }
        $s=$a.Read(-1)
        if ($s -and $s.Percent -gt 0 -and $s.Percent -lt 100 -and $s.Note -match '^发送') {
            if (!$sendSeenA) { $sendNoteA=$s.Note }; $sendSeenA=$true
        }
        $s=$b.Read(-1)
        if ($s -and $s.Percent -gt 0 -and $s.Percent -lt 100 -and $s.Note -match '^接收') {
            if (!$recvSeenB) { $recvNoteB=$s.Note }; $recvSeenB=$true
        }
        $in=$b.Take()
        if (-not $in) { Start-Sleep -Milliseconds 1 }
    }
    $sendSeconds=$watch.Elapsed.TotalSeconds
    $bigSaved=$in.SavedFile
    Assert ($in.Action -eq 4 -and $in.Accepted -and $in.FileName -eq $bigName -and $bigSaved) 'the full request arrives after streaming a file above 64 MiB'
    Assert ((Get-Item -LiteralPath $bigSaved).Length -eq $bigSize -and (Hash-File $bigSaved) -eq $bigHash) 'the large file is complete and byte-identical without a per-file cap'
    Invoke-WorkspaceRequest $in $bState $null $null
    $in.Completed=$true
    $done=Finish-Request $a
    Assert ($done.Accepted -and $done.Result.Contains($bigSaved)) 'compute confirms the large file and the control receives the path'
    Assert ($sendSeenA -and $recvSeenB) ("large send updates both progress bars (sender=$sendSeenA receiver=$recvSeenB seconds=$sendSeconds)")
    Assert ($sendNoteA -match '^发送' -and $sendNoteA.Contains($bigName) -and $sendNoteA -match '剩余' -and
        $recvNoteB -match '^接收' -and $recvNoteB.Contains($bigName) -and $recvNoteB -match 'MB') 'progress notes show direction, filename, bytes and remaining time'

    $bigDest=Join-Path $control '收到大文件'
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$bigDest
    Assert $a.Queue($q) 'request the large file back from the compute side'
    $in=Wait-Request $b
    Assert ($in.Action -eq 5 -and !$in.Agent -and [string]::IsNullOrEmpty($in.FileName)) 'compute receives the large-file request before choosing the file'
    $in.FileName=$bigName;$in.LocalFile=$bigSrc
    $in.Accepted=$true;$in.Completed=$true
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $done=$null;$recvSeenA=$false;$sendSeenB=$false;$recvNoteA='';$sendNoteB=''
    while (-not $done) {
        if ($watch.Elapsed.TotalSeconds -gt 120) { throw 'Timed out receiving the large file' }
        $s=$a.Read(-1)
        if ($s -and $s.Percent -gt 0 -and $s.Percent -lt 100 -and $s.Note -match '^接收') {
            if (!$recvSeenA) { $recvNoteA=$s.Note }; $recvSeenA=$true
        }
        $s=$b.Read(-1)
        if ($s -and $s.Percent -gt 0 -and $s.Percent -lt 100 -and $s.Note -match '^发送') {
            if (!$sendSeenB) { $sendNoteB=$s.Note }; $sendSeenB=$true
        }
        $done=$a.Finish()
        if (-not $done) { Start-Sleep -Milliseconds 1 }
    }
    $recvSeconds=$watch.Elapsed.TotalSeconds
    Assert ($done.Accepted -and [IO.Path]::GetDirectoryName($done.LocalFolder) -ieq [IO.Path]::GetFullPath($bigDest) -and
        [IO.Path]::GetFileName($done.LocalFolder) -eq $bigName -and (Get-Item -LiteralPath $done.LocalFolder).Length -eq $bigSize -and
        (Hash-File $done.LocalFolder) -eq $bigHash) 'the large compute-side file arrives intact on the control computer'
    Assert ($recvSeenA -and $sendSeenB) ("large receive updates both progress bars (receiver=$recvSeenA sender=$sendSeenB seconds=$recvSeconds)")
    Assert ($recvNoteA -match '^接收' -and $recvNoteA.Contains($bigName) -and $recvNoteA -match 'MB' -and
        $sendNoteB -match '^发送' -and $sendNoteB.Contains($bigName) -and $sendNoteB -match '剩余') 'receive-side progress notes show the transferred bytes and estimate'

    foreach ($operation in 4,5) {
        $q=[ComsolCli.WorkspaceRequest]::new()
        $q.Action=$operation;$q.Agent=$true;$q.LocalFolder=$dest;$q.LocalFile=$src
        Assert $a.Queue($q) "queue Agent file operation $operation"
        $done=Finish-Request $a
        Assert (!$done.Accepted -and $done.Result.Contains('Agent') -and !$b.Take()) "Agent file operation $operation is rejected before dispatch"
    }

    [ComsolCli.TerminalLink]::SetPeerMask($b,0,0)
    foreach ($operation in 4,5) {
        $q=[ComsolCli.WorkspaceRequest]::new()
        $q.Action=$operation;$q.LocalFolder=$dest;$q.LocalFile=$src
        Assert $a.Queue($q) "queue unauthorized human file operation $operation"
        $done=Finish-Request $a
        Assert (!$done.Accepted -and $done.Result.Contains('未授权') -and !$b.Take()) "compute policy rejects file operation $operation"
    }
    [ComsolCli.TerminalLink]::SetPeerMask($b,7,0)

    foreach ($bad in '..\escape.txt','sub/file.txt','') {
        Assert ([ComsolCli.TerminalLink]::RejectsIncomingFixture($inbox,$bad)) "unsafe filename '$bad' is rejected"
    }

    $handlerRoot=Join-Path $base 'handler'
    $handlerInbox=Join-Path $handlerRoot 'inbox'
    [void][IO.Directory]::CreateDirectory($handlerInbox)
    $state=@{Root=$handlerRoot}
    $handledPath=Join-Path $handlerInbox $replyName
    [IO.File]::WriteAllBytes($handledPath,$replyBytes)
    $handled=[ComsolCli.WorkspaceRequest]::new()
    $handled.Action=4;$handled.SavedFile=$handledPath
    Invoke-WorkspaceRequest $handled $state $null $null
    Assert ([IO.File]::Exists($handledPath) -and $handled.Result.Contains($handledPath) -and
        (Hash-File $handledPath) -eq $replyHash) 'compute handler accepts the already-saved file only from its workspace inbox'
    $outside=Join-Path $base 'outside.bin'
    [IO.File]::WriteAllBytes($outside,$replyBytes)
    $badHandled=[ComsolCli.WorkspaceRequest]::new()
    $badHandled.Action=4;$badHandled.SavedFile=$outside
    $rejected=$false
    try { Invoke-WorkspaceRequest $badHandled $state $null $null } catch { $rejected=$true }
    Assert $rejected 'compute handler rejects a saved path outside the inbox'

    $script:testSendPath=$replySource
    function Show-WorkspaceOpenFile([string]$Title) { return $script:testSendPath }
    $handled=[ComsolCli.WorkspaceRequest]::new()
    $handled.Action=5
    Invoke-WorkspaceRequest $handled $state $null $null
    Assert ($handled.FileName -eq $replyName -and $handled.LocalFile -eq $replySource -and
        [string]::IsNullOrEmpty($handled.SavedFile) -and $null -eq $handled.GetType().GetProperty('FileData')) 'compute handler only records the chosen path and has no in-memory file buffer'

    $script:testSendPath=$null
    $handled=[ComsolCli.WorkspaceRequest]::new()
    $handled.Action=5
    $cancelled=$false
    try { Invoke-WorkspaceRequest $handled $state $null $null } catch { $cancelled=$true }
    Assert ($cancelled -and $handled.Result.Contains('取消')) 'closing the compute-side file picker cancels without a file'
    Write-Output 'TRANSFER ALL PASS'
} finally {
    if ($a) { $a.Dispose() }
    if ($b) { $b.Dispose() }
    if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue }
}
