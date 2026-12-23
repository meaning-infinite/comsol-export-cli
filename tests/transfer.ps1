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

    $name='参数 样品.bin'
    $src=Join-Path $control $name
    $bytes=New-Object byte[] 131123
    for ($i=0;$i -lt $bytes.Length;$i++) { $bytes[$i]=[byte](($i*37+11)%256) }
    [IO.File]::WriteAllBytes($src,$bytes)
    $inbox=Join-Path $b.PairRoot 'inbox'
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=4;$q.LocalFile=$src
    Assert $a.Queue($q) 'queue a manual send'
    $in=Wait-Request $b
    Assert ($in.Action -eq 4 -and !$in.Agent -and $in.FileName -eq $name -and
        (Hash-Bytes $in.FileData) -eq (Hash-Bytes $bytes)) 'send transfers the selected file in one request'
    $saved=[ComsolCli.TerminalLink]::SaveIncomingFile($inbox,$in.FileName,$in.FileData)
    Assert ([IO.File]::Exists($saved) -and (Hash-Bytes ([IO.File]::ReadAllBytes($saved))) -eq (Hash-Bytes $bytes)) 'compute receives the original bytes in its workspace inbox'
    $in.Result="已保存到计算端：$saved"
    $in.Accepted=$true;$in.Completed=$true
    $done=Finish-Request $a
    Assert ($done -and $done.Accepted -and $done.Result.Contains($saved)) 'control receives the saved compute-side path'

    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=4;$q.LocalFile=$src
    Assert $a.Queue($q) 'queue a duplicate filename'
    $in=Wait-Request $b
    $again=[ComsolCli.TerminalLink]::SaveIncomingFile($inbox,$in.FileName,$in.FileData)
    Assert ($again -ne $saved -and [IO.File]::Exists($again) -and [IO.Path]::GetFileName($again) -eq '参数 样品 (2).bin') 'a duplicate filename gets a separate new file'
    $in.Result="已保存到计算端：$again"
    $in.Accepted=$true;$in.Completed=$true
    $done=Finish-Request $a
    Assert ($done.Accepted -and (Hash-Bytes ([IO.File]::ReadAllBytes($saved))) -eq (Hash-Bytes $bytes)) 'receiving a duplicate never overwrites the first file'

    $replyName='结果 值.csv'
    $replyBytes=[Text.Encoding]::UTF8.GetBytes("波长,透过率`n808,0.97`n")
    $replySource=Join-Path $compute $replyName
    [IO.File]::WriteAllBytes($replySource,$replyBytes)
    $dest=Join-Path $control '收到'
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$dest
    Assert $a.Queue($q) 'queue a receive request'
    $in=Wait-Request $b
    Assert ($in.Action -eq 5 -and !$in.Agent -and $null -eq $in.FileData) 'receive request asks the compute side to choose a file without exposing the destination path'
    $in.FileName=$replyName;$in.FileData=$replyBytes
    $in.Accepted=$true;$in.Completed=$true
    $done=Finish-Request $a
    Assert ($done -and $done.Accepted -and [IO.Path]::GetFileName($done.LocalFolder) -eq $replyName -and
        (Hash-Bytes ([IO.File]::ReadAllBytes($done.LocalFolder))) -eq (Hash-Bytes $replyBytes)) 'compute file arrives in the selected control directory'

    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$dest
    Assert $a.Queue($q) 'queue a second receive request'
    $in=Wait-Request $b
    $in.FileName=$replyName;$in.FileData=$replyBytes
    $in.Accepted=$true;$in.Completed=$true
    $doneAgain=Finish-Request $a
    Assert ($doneAgain.Accepted -and $doneAgain.LocalFolder -ne $done.LocalFolder -and
        [IO.Path]::GetFileName($doneAgain.LocalFolder) -eq '结果 值 (2).csv') 'received duplicate also gets a new name on the control computer'

    $before=@([IO.Directory]::GetFiles($dest)).Count
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=5;$q.LocalFolder=$dest
    Assert $a.Queue($q) 'queue a receive request that the compute user cancels'
    $in=Wait-Request $b
    $in.Result='计算端已取消选择文件';$in.Accepted=$false;$in.Completed=$true
    $done=Finish-Request $a
    Assert (!$done.Accepted -and $done.Result.Contains('取消') -and @([IO.Directory]::GetFiles($dest)).Count -eq $before) 'cancelling on the compute side writes no file'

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
        $rejected=$false
        try { [void][ComsolCli.TerminalLink]::SaveIncomingFile($inbox,$bad,[byte[]]@(1)) }
        catch [IO.InvalidDataException] { $rejected=$true }
        Assert $rejected "unsafe filename '$bad' is rejected"
    }

    $handlerRoot=Join-Path $base 'handler'
    $state=@{Root=$handlerRoot}
    $handled=[ComsolCli.WorkspaceRequest]::new()
    $handled.Action=4;$handled.FileName=$replyName;$handled.FileData=$replyBytes
    Invoke-WorkspaceRequest $handled $state $null $null
    $handledPath=Join-Path (Join-Path $handlerRoot 'inbox') $replyName
    Assert ([IO.File]::Exists($handledPath) -and $handled.Result.Contains($handledPath) -and
        (Hash-Bytes ([IO.File]::ReadAllBytes($handledPath))) -eq (Hash-Bytes $replyBytes) -and !$handled.FileData) 'compute handler writes into its workspace inbox and releases the received buffer'

    $script:testSendPath=$replySource
    function Show-WorkspaceOpenFile([string]$Title) { return $script:testSendPath }
    $handled=[ComsolCli.WorkspaceRequest]::new()
    $handled.Action=5
    Invoke-WorkspaceRequest $handled $state $null $null
    Assert ($handled.FileName -eq $replyName -and (Hash-Bytes $handled.FileData) -eq (Hash-Bytes $replyBytes)) 'compute handler reads the file chosen through the file picker'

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
