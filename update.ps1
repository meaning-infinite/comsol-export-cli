# COMSOL 导出 CLI 更新脚本：从 GitHub 拉最新版，保留 logs / output / models 与机器配置
# 仓库是公开的，不需要 token；若哪天改回私有，脚本会在 401/403 时提示粘贴 token。
param(
    [string]$Repo = 'meaning-infinite/COMSOL-Control-Hub',
    [string]$Branch = 'master',
    [string]$Offline = '',        # 离线包：本地 zip 路径（U 盘/微信传过来的）
    [string]$Source = '',         # 指定一个 zip 直链（内网镜像）
    [string]$InstallDir = '',     # 从新包更新旧安装时使用
    [switch]$AutoOffline,         # 从工具目录的 dist 自动选包
    [switch]$CheckOnly,
    [switch]$SkipOnline,
    [switch]$SkipOffline,
    [switch]$TerminalUpdate,
    [switch]$PreferMirror,
    [string]$Commit,
    [version]$ExpectedVersion     # 自动选包后，在安装前核对包内版本
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($ExpectedVersion) {
    Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1')
}
function Fail([string]$msg, [int]$code) {
    Write-Host ''
    Write-Host ('[错误] ' + $msg) -ForegroundColor Red
    exit $code
}
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
if ($Offline) { $Offline = (Resolve-Path -LiteralPath $Offline).Path }
if ($InstallDir) {
    if (-not $Offline) { Fail 'InstallDir 仅适用于离线安装' 2 }
    $ScriptDir = (Resolve-Path -LiteralPath $InstallDir).Path
}
Set-Location -LiteralPath $ScriptDir

function Get-CliVersion([string]$text) {
    if ($text -notmatch '(?m)^\s*\$script:CliVersion\s*=\s*''v(\d+\.\d+\.\d+)''') { throw '无法识别 cli.ps1 的版本号' }
    return [version]$Matches[1]
}

function Find-OfflinePackage([string]$dist, [switch]$Optional) {
    if ($Optional -and -not [IO.Directory]::Exists($dist)) { return }
    if (-not [IO.Directory]::Exists($dist)) { throw "请将离线发布包放入 $dist 后重试。" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $packages = foreach ($file in Get-ChildItem -LiteralPath $dist -Filter '*.zip' -File) {
        if ($file.Name -match '^(?:comsol-export-v|COMSOL导出CLI_v)(\d+\.\d+\.\d+)(?:-[\w-]+)?\.zip$') {
            $version = [version]$Matches[1]
        } elseif ($file.Name -match '^comsol-export-\d{12,14}(?:-[0-9a-f]{8})?\.zip$') {
            # 旧 pack.ps1 只在文件名写时间戳。从包中读版本，无需展开。
            $archive = [IO.Compression.ZipFile]::OpenRead($file.FullName)
            try {
                $entry = $archive.Entries | Where-Object { $_.FullName -match '^[^\\/]+[\\/]cli\.ps1$' } | Select-Object -First 1
                if (-not $entry) { throw "安装包缺少 cli.ps1：$($file.Name)" }
                $reader = [IO.StreamReader]::new($entry.Open())
                try { $version = Get-CliVersion $reader.ReadToEnd() } finally { $reader.Dispose() }
            } finally { $archive.Dispose() }
        } else { continue }
        [pscustomobject]@{ Version=$version; File=$file; Modified=$file.LastWriteTimeUtc; Name=$file.Name }
    }
    $latest = $packages | Sort-Object Version,Modified,Name -Descending | Select-Object -First 1
    if (-not $latest -and -not $Optional) { throw "在 $dist 中找不到 COMSOL 导出 CLI 离线发布包。" }
    return $latest
}

# Check versions directly with GitHub. An available local package short-circuits all network I/O.
function Get-AvailableUpdate {
    $installed = Get-CliVersion ([IO.File]::ReadAllText((Join-Path $ScriptDir 'cli.ps1')))
    $result = [pscustomobject]@{ Version=''; Offline=''; Commit=''; RepoState='未检测'; Message='已是最新版' }
    if (-not $SkipOffline) {
        $package = Find-OfflinePackage (Join-Path $ScriptDir 'dist') -Optional
        if ($package -and $package.Version -gt $installed) {
            $result.Version = $package.Version.ToString()
            $result.Offline = $package.File.FullName
            $result.RepoState = '已跳过'
            $result.Message = '已找到新版离线包'
            return $result
        }
    }
    if ($SkipOnline) {
        $result.Message = '未发现新版离线包'
        return $result
    }
    try {
        $header = @{ 'User-Agent' = 'comsol-export-update' }
        $url = "https://api.github.com/repos/$Repo/commits/$Branch"
        $head = Invoke-RestMethod -Uri $url -Headers $header -TimeoutSec 6 -UseBasicParsing
        $sha = [string]$head.sha
        if ($sha -notmatch '^[0-9a-f]{40}$') { throw '无效的提交号' }
        $url = "https://raw.githubusercontent.com/$Repo/$sha/cli.ps1"
        $response = Invoke-WebRequest -Uri $url -Headers $header -TimeoutSec 6 -UseBasicParsing
        $latest = Get-CliVersion ([Text.Encoding]::UTF8.GetString($response.RawContentStream.ToArray()))
        $result.RepoState = '已连接'
        if ($latest -gt $installed) {
            $result.Version = $latest.ToString()
            $result.Commit = $sha
            $result.Message = '已找到 GitHub 新版'
        }
    } catch {
        $result.RepoState = '连接失败'
        $result.Message = '未能检查在线版本'
    }
    return $result
}

if ($CheckOnly) { Get-AvailableUpdate; return }
if ($TerminalUpdate) {
    if (-not $ExpectedVersion -or $Source -or $InstallDir -or $AutoOffline -or
        (-not $Offline -and $Commit -notmatch '^[0-9a-f]{40}$')) { throw '缺少有效更新信息' }
    if (-not $Offline) {
        $Source = "https://codeload.github.com/$Repo/zip/$Commit"
    }
}

if ($AutoOffline) {
    try {
        if ($Offline -or $Source -or $InstallDir) { throw '自动离线更新只使用工具目录的 dist。' }
        $package = Find-OfflinePackage (Join-Path $ScriptDir 'dist')
        Write-Host ("离线包：{0}" -f $package.Name)
        $worker = [powershell]::Create()
        $interactive = -not [Console]::IsOutputRedirected
        try {
            $null = $worker.AddCommand($PSCommandPath).AddParameter('Offline',$package.File.FullName).AddParameter('ExpectedVersion',$package.Version)
            $pending = $worker.BeginInvoke()
            $frame = 0
            if (-not $interactive) { Write-Host '更新中...' }
            do {
                if ($interactive) {
                    Write-Host ("`r更新中 " + '|/-\'[$frame % 4]) -NoNewline
                    $frame++
                }
            } until ($pending.AsyncWaitHandle.WaitOne(150))
            if ($interactive) { Write-Host "`r            `r" -NoNewline }
            $null = $worker.EndInvoke($pending)
            if ($worker.HadErrors) { throw $worker.Streams.Error[0] }
            foreach ($info in $worker.Streams.Information) { Write-Host $info.MessageData }
        } finally { $worker.Dispose() }
    } catch { Fail $_.Exception.GetBaseException().Message 11 }
    exit 0
}

# 脚本文件必须是 UTF-8 带 BOM：PowerShell 5.1 会把无 BOM 的 UTF-8 当 GBK 解码，
# 中文串被引号/括号吃坏，整份脚本直接解析失败（Missing closing '}'）。
# 更新后统一扫一遍，缺 BOM 的补上。
function Repair-Bom {
    param([string]$Dir)
    $bom = [byte[]](0xEF, 0xBB, 0xBF)
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -Force -File -ErrorAction SilentlyContinue)) {
        if ($f.Extension -notin @('.ps1', '.psd1')) { continue }
        if ($f.FullName -match '\\_dist\\|\\_backup\\|\\\.git\\') { continue }
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { continue }
        $all = New-Object byte[] ($bytes.Length + 3)
        [Array]::Copy($bom, 0, $all, 0, 3)
        [Array]::Copy($bytes, 0, $all, 3, $bytes.Length)
        [System.IO.File]::WriteAllBytes($f.FullName, $all)
        Write-Host ('  补 UTF-8 BOM：' + $f.Name) -ForegroundColor Yellow
    }
}
$StateDir = Join-Path $env:LOCALAPPDATA 'comsol-export\state'
if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
$tokFile = Join-Path $StateDir 'gh_token.txt'

# driver 里的 .class 必须和 .java 对得上：只更新了脚本、漏掉 driver 目录时，
# 远程会继续跑旧 class，同一个 bug 反复出现却看不出来。这里比对两者的版本串，
# 不一致就用 COMSOL 自带的 javac 重新编一遍；编不了就明确警告。
function Get-DriverVer([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $txt = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($path))
        $m = [regex]::Match($txt, 'v\d+\.\d+\.\d+')
        if ($m.Success) { return $m.Value }
    } catch { }
    return ''
}

function Repair-Driver {
    param([string]$Dir)
    $drv = Join-Path $Dir 'driver'
    $want = Get-DriverVer (Join-Path $drv 'ExportDriver.java')
    $have = Get-DriverVer (Join-Path $drv 'ExportDriver.class')
    if (-not $want) { return }
    if ($have -eq $want) {
        Write-Host ('  driver 版本 ' + $have + '，与源码一致') -ForegroundColor DarkGray
        return
    }
    Write-Host ('  driver 版本不一致：class=' + $have + ' 源码=' + $want + '，尝试重新编译 ...') -ForegroundColor Yellow
    $root = ''
    try {
        $cfgFile = Join-Path $StateDir 'config.psd1'
        if (Test-Path -LiteralPath $cfgFile) {
            $cfg = Import-PowerShellDataFile -LiteralPath $cfgFile
            $cb = [string]$cfg.ComsolBatch
            if ($cb) { $root = Split-Path (Split-Path (Split-Path $cb -Parent) -Parent) -Parent }
        }
    } catch { }
    if (-not $root) {
        foreach ($g in @('C:\Program Files\COMSOL', 'D:\COMSOL', 'D:\Program Files\COMSOL')) {
            if (-not (Test-Path -LiteralPath $g)) { continue }
            $hit = Get-ChildItem -LiteralPath $g -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'COMSOL*' } | Select-Object -First 1
            if ($hit -and (Test-Path -LiteralPath (Join-Path $hit.FullName 'Multiphysics'))) { $root = Join-Path $hit.FullName 'Multiphysics'; break }
        }
    }
    $javac = ''
    if ($root) { $javac = Join-Path $root 'java\win64\jre\bin\javac.exe' }
    if ($root -and (Test-Path -LiteralPath $javac)) {
        $cp = Join-Path $root 'plugins\*'
        & $javac -encoding UTF-8 -proc:none -source 11 -target 11 -nowarn -cp $cp -d $drv (Join-Path $drv 'ExportDriver.java') 2>&1 |
            ForEach-Object { Write-Host ('    ' + $_) }
        $after = Get-DriverVer (Join-Path $drv 'ExportDriver.class')
        if ($after -eq $want) { Write-Host ('  已重新编译，driver 版本 ' + $after) -ForegroundColor Green }
        else { Write-Host ('  编译后版本仍是 ' + $after + '，请手工检查 driver 目录') -ForegroundColor Red }
    } else {
        Write-Host '  找不到 COMSOL 的 javac，driver 仍是旧版：请手工用最新包覆盖 script\driver' -ForegroundColor Red
    }
}


# ---------- 路线 A：已是 git 仓库 ----------
$isGit = Test-Path -LiteralPath (Join-Path $ScriptDir '.git')
$git = if ($isGit) { Get-Command git -ErrorAction SilentlyContinue }
if ($isGit -and $git -and -not $Offline -and -not $Source -and -not $TerminalUpdate) {
    Write-Host '[1/2] 连接 GitHub 并拉取 ...' -ForegroundColor Cyan
    $ErrorActionPreference = 'Continue'
    & git -C $ScriptDir -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=20 fetch --depth 1 origin $Branch 2>&1 |
        ForEach-Object { Write-Host ('  ' + $_) }
    if ($LASTEXITCODE -ne 0) { Fail 'git fetch 失败：连不上 GitHub，或网络/代理有问题。' 4 }
    & git -C $ScriptDir reset --hard ('origin/' + $Branch) 2>&1 | ForEach-Object { Write-Host ('  ' + $_) }
    if ($LASTEXITCODE -ne 0) { Fail 'git reset 失败：本地文件与远端冲突，请人工检查。' 5 }
    $ver = (& git -C $ScriptDir log -1 --format='%h %ad' --date=short).Trim()
    Write-Host ''
    Repair-Bom $ScriptDir
    Repair-Driver $ScriptDir

    Write-Host ('[完成] 已更新到 ' + $ver) -ForegroundColor Green
    exit 0
}

# ---------- 路线 B：下载 zip 覆盖 ----------
$tok = $env:GITHUB_TOKEN
if (-not $TerminalUpdate -and -not $tok -and (Test-Path -LiteralPath $tokFile)) { $tok = (Get-Content -LiteralPath $tokFile -Raw).Trim() }

if (-not $PSBoundParameters.ContainsKey('PreferMirror')) {
    $settings = Join-Path $StateDir 'tui-settings.json'
    if ([IO.File]::Exists($settings)) {
        try {
            $value = ([IO.File]::ReadAllText($settings) | ConvertFrom-Json).PreferMirror
            $PreferMirror = $value -is [bool] -and $value
        } catch { Write-Verbose $_.Exception.Message }
    }
}

# GitHub supplies the commit and the file identities. A mirror only supplies
# the archive bytes. Validate those bytes before extraction or reading its scripts.
function Test-CommitArchive([string]$path, [string]$sha, $tree) {
    if ($tree.truncated -or -not $tree.tree) { return $false }
    $blobs = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($item in $tree.tree) {
        if ($item.type -eq 'tree') { continue }
        if ($item.type -ne 'blob' -or $item.mode -notin '100644','100755') { return $false }
        $blobs.Add([string]$item.path,$item)
    }
    $prefix = $Repo.Split('/')[-1] + '-' + $sha + '/'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($path)
    $hash = [Security.Cryptography.SHA1]::Create()
    try {
        foreach ($entry in $archive.Entries) {
            if (-not $entry.FullName.StartsWith($prefix,[StringComparison]::Ordinal)) { return $false }
            $rel = $entry.FullName.Substring($prefix.Length)
            if ($rel -match '[:\\]|(^|/)\.\.?(/|$)') { return $false }
            if (-not $entry.Name) { if ($entry.Length) { return $false }; continue }
            if (-not $blobs.ContainsKey($rel)) { return $false }
            $item = $blobs[$rel]
            if ($entry.Length -ne $item.size) { return $false }
            # The Git blob ID hashes its type, length, a null byte and the original bytes.
            $header = [Text.Encoding]::ASCII.GetBytes('blob ' + $entry.Length + [char]0)
            [void]$hash.TransformBlock($header,0,$header.Length,$header,0)
            $stream = $entry.Open()
            try { $actual = [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','') }
            finally { $stream.Dispose() }
            if ($actual -ne $item.sha) { return $false }
            [void]$blobs.Remove($rel)
        }
        return $blobs.Count -eq 0
    } finally { $hash.Dispose(); $archive.Dispose() }
}

function Get-MirrorPackage([string]$zip, [string]$sha) {
    $headers = @{ 'User-Agent'='comsol-export-update' }
    try {
        if (-not $sha) {
            $head = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/commits/$Branch" -Headers $headers -UseBasicParsing -TimeoutSec 6
            $sha = $head.sha
        }
        if ($sha -notmatch '^[0-9a-f]{40}$') { return $false }
        $tree = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/git/trees/${sha}?recursive=1" -Headers $headers -UseBasicParsing -TimeoutSec 8
    } catch { return $false }
    foreach ($mirror in 'https://ghfast.top/', 'https://ghproxy.net/') {
        try {
            $url = $mirror + "https://github.com/$Repo/archive/$sha.zip"
            Invoke-WebRequest -Uri $url -Headers $headers -OutFile $zip -UseBasicParsing -TimeoutSec 12
            if (Test-CommitArchive $zip $sha $tree) { return $true }
        } catch { Write-Verbose $_.Exception.Message }
        [IO.File]::Delete($zip)
    }
    return $false
}

function Get-Package([string]$token) {
    $zip = Join-Path $env:TEMP ('TEMP_comsol_online_' + [guid]::NewGuid().ToString('N') + '.zip')
    if ($PreferMirror -and -not $Source -and (Get-MirrorPackage $zip '')) { return $zip }
    $direct = @(
        ('https://codeload.github.com/' + $Repo + '/zip/refs/heads/' + $Branch),
        ('https://api.github.com/repos/' + $Repo + '/zipball/' + $Branch),
        ('https://github.com/' + $Repo + '/archive/refs/heads/' + $Branch + '.zip')
    )
    $urls = if ($Source) { @($Source) + $direct } else { $direct }
    $lastErr = ''
    foreach ($url in $urls) {
        $hdr = @{ 'User-Agent' = 'comsol-export-update' }
        if ($token -and $direct -contains $url) { $hdr['Authorization'] = 'token ' + $token }
        try {
            Invoke-WebRequest -Uri $url -Headers $hdr -OutFile $zip -UseBasicParsing -TimeoutSec 30
            if ((Test-Path -LiteralPath $zip) -and (Get-Item -LiteralPath $zip).Length -gt 1000) { return $zip }
        } catch {
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -eq 401 -or $code -eq 403) { return 'AUTH' }
            if ($code -eq 404) { $lastErr = '404 仓库不存在或无权访问'; continue }
            $lastErr = $_.Exception.Message
        }
    }
    return ('ERR:' + $lastErr)
}

if ($TerminalUpdate -and -not $Offline) {
    $res = Join-Path $env:TEMP ('TEMP_comsol_online_' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        if (-not $PreferMirror -or -not (Get-MirrorPackage $res $Commit)) {
            Invoke-WebRequest -Uri $Source -OutFile $res -UseBasicParsing -TimeoutSec 60 -Headers @{'User-Agent'='comsol-export-update'}
        }
    } catch {
        [IO.File]::Delete($res)
        throw '下载失败，请检查 GitHub 连接'
    }
} elseif ($Offline) {
    if (-not (Test-Path -LiteralPath $Offline)) { Fail ('离线包不存在：' + $Offline) 11 }
    Write-Host ('[1/3] 使用离线包：' + $Offline) -ForegroundColor Cyan
    $res = (Resolve-Path -LiteralPath $Offline).Path
} else {
    $route = if ($Source) { '指定来源' } elseif ($PreferMirror) { '镜像优先' } else { 'GitHub 直连' }
    Write-Host ("[1/3] 下载最新版（$route）...") -ForegroundColor Cyan
    $res = Get-Package $tok
}
if ($res -eq 'AUTH') {
    Write-Host '  仓库需要认证（401/403）。粘贴一个有 read 权限的 token：' -ForegroundColor Yellow
    $sec = Read-Host '  token' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    $tok = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    if (-not $tok) { Fail '没有 token，无法下载私有仓库。' 6 }
    if ((Read-Host '  把 token 存到本机（Y/N）') -match '^[Yy]') {
        [System.IO.File]::WriteAllText($tokFile, $tok, (New-Object System.Text.UTF8Encoding($false)))
    }
    $res = Get-Package $tok
    if ($res -eq 'AUTH') { Fail 'token 无效或没有该仓库的权限（401/403）。' 6 }
}
if ($res -like 'ERR:*') { Fail ('下载失败（多半是连不上 GitHub）：' + $res.Substring(4)) 8 }
$zip = $res

Write-Host '[2/3] 核对发布清单 ...' -ForegroundColor Cyan
$key = (Get-Date -Format 'yyyyMMddHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8)
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("TEMP_comsol_update_$key")
$bak = Join-Path $ScriptDir ("_backup\$key")
$applied = [Collections.Generic.List[string]]::new()
$installLock = $null
try {
    Expand-Archive -LiteralPath $zip -DestinationPath $tmp
    $roots = @(Get-ChildItem -LiteralPath $tmp -Directory)
    if ($roots.Count -ne 1) { throw '离线包需要一个顶层目录' }
    $pkg = $roots[0].FullName
    # 新版本可能重命名或停用配方，始终用待安装版本的清单核对文件。
    $layoutFile = Join-Path $pkg 'release.psd1'
    $layout = Import-PowerShellDataFile -LiteralPath $layoutFile
    $files = @($layout.Files)
    foreach ($rel in @($layout.Files) + @($layout.Directories) + @($layout.Required)) {
        if ([IO.Path]::IsPathRooted($rel) -or $rel -match '[:*?"<>|]|(?:^|[\\/])\.|[. ](?:[\\/]|$)|^(?:logs|output|models|dist|_dist|_backup)(?:[\\/]|$)' -or [string]::IsNullOrWhiteSpace($rel)) {
            throw "发布清单路径无效 $rel"
        }
    }
    foreach ($dir in $layout.Directories) {
        $parent = Join-Path $pkg $dir
        if (-not [IO.Directory]::Exists($parent)) { throw "安装包缺少目录 $dir" }
        $files += @(Get-ChildItem -LiteralPath $parent -Recurse -File | ForEach-Object { $_.FullName.Substring($pkg.Length+1).Replace('\','/') })
    }
    foreach ($rel in @($files) + @($layout.Required)) {
        if (-not [IO.File]::Exists((Join-Path $pkg $rel))) { throw "安装包缺少 $rel" }
    }
    $inventory = Join-Path $pkg 'PACKAGE_FILES.json'
    if ([IO.File]::Exists($inventory)) {
        $expected = @{}
        foreach ($entry in (Get-Content -LiteralPath $inventory -Raw -Encoding UTF8 | ConvertFrom-Json)) {
            if ($expected.ContainsKey($entry.path)) { throw "清单中重复的路径 $($entry.path)" }
            $expected[$entry.path] = $entry.sha256
        }
        if ($files.Count -ne $expected.Count) { throw '安装包文件数与清单不符' }
        foreach ($rel in $files) {
            if ((Get-FileHash -LiteralPath (Join-Path $pkg $rel)).Hash -ne $expected[$rel]) { throw "文件校验失败 $rel" }
        }
    } elseif ($Offline) { throw '离线包缺少 PACKAGE_FILES.json，请使用当前 pack.ps1 重新打包' }

    if ($TerminalUpdate -and -not $Offline -and -not $roots[0].Name.EndsWith('-' + $Commit)) {
        throw '下载包与检查到的提交不一致'
    }
    if ($ExpectedVersion -and (Get-CliVersion ([IO.File]::ReadAllText((Join-Path $pkg 'cli.ps1')))) -ne $ExpectedVersion) {
        throw 'ZIP 文件名与包内 CLI 版本不符。'
    }
    $backupRoot = [IO.Directory]::CreateDirectory((Join-Path $ScriptDir '_backup'))
    try {
        $installLock = [IO.FileStream]::new((Join-Path $backupRoot.FullName 'install.lock'), 'OpenOrCreate', 'ReadWrite', 'None', 1, 'DeleteOnClose')
    } catch [IO.IOException] { throw "无法锁定安装目录，请确认其他更新已结束。$($_.Exception.Message)" }
    $installedCli = Join-Path $ScriptDir 'cli.ps1'
    if ($ExpectedVersion -and [IO.File]::Exists($installedCli)) {
        $installedVersion = Get-CliVersion ([IO.File]::ReadAllText($installedCli))
        if ($installedVersion -gt $ExpectedVersion) { throw "已安装 v$installedVersion，跳过旧包 v$ExpectedVersion。" }
    }
    if ($TerminalUpdate -and $isGit -and $git) {
        $changes = @(& git -C $ScriptDir status --porcelain --untracked-files=no)
        if ($LASTEXITCODE -or $changes.Count) { throw '本地有修改，已保留原文件' }
    }
    Write-Host '[3/3] 备份并安装 ...' -ForegroundColor Cyan
    foreach ($rel in $files) {
        $src = Join-Path $pkg $rel
        $dst = Join-Path $ScriptDir $rel
        if ([IO.File]::Exists($dst) -and (Get-FileHash -LiteralPath $dst).Hash -eq (Get-FileHash -LiteralPath $src).Hash) { continue }
        if (-not $ExpectedVersion -and $rel -eq 'update.bat' -and [IO.File]::Exists($dst)) { $rel = 'update.bat.new'; $dst = Join-Path $ScriptDir $rel }
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dst)) | Out-Null
        if ([IO.File]::Exists($dst)) {
            $save = Join-Path $bak $rel
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($save)) | Out-Null
            [IO.File]::Copy($dst,$save)
        }
        $applied.Add($rel)
        [IO.File]::Copy($src,$dst,$true)
    }
    Repair-Driver $ScriptDir
    Write-Host ('[完成] 已检查 ' + $files.Count + ' 个发布文件，更新 ' + $applied.Count + ' 个。') -ForegroundColor Green
    if ($applied.Contains('update.bat.new')) { Write-Host '启动器更新在 update.bat.new，关闭当前窗口后替换。' }
} catch {
    for ($k=$applied.Count-1; $k -ge 0; $k--) {
        $dst=Join-Path $ScriptDir $applied[$k]
        $save=Join-Path $bak $applied[$k]
        try {
            if ([IO.File]::Exists($save)) {
                if ([IO.File]::Exists($dst) -and (Get-FileHash -LiteralPath $dst).Hash -eq (Get-FileHash -LiteralPath $save).Hash) { continue }
                [IO.File]::Copy($save,$dst,$true)
            } elseif ([IO.File]::Exists($dst)) { [IO.File]::Delete($dst) }
        } catch { Write-Warning "请从 $bak 核对并恢复 $dst。$($_.Exception.Message)" }
    }
    throw
} finally {
    if ($installLock) { $installLock.Dispose() }
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($tmp)) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($tmp) -eq "TEMP_comsol_update_$key" -and [IO.Directory]::Exists($tmp)) {
        Remove-Item -LiteralPath $tmp -Recurse -Force
    }
    if (-not $Offline -and [IO.File]::Exists($zip)) { [IO.File]::Delete($zip) }
}
