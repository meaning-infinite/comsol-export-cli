#requires -Version 5.1
# Keep the entry shown by the model picker separate from the resolved COMSOL input.
function New-ModelEntry([IO.FileInfo]$file) {
    [pscustomobject]@{
        Path = $file.FullName
        Stamp = '{0}/{1}/{2}' -f $file.Length,$file.CreationTimeUtc.Ticks,$file.LastWriteTimeUtc.Ticks
    }
}

# The caller holds the queue write lock, shared by all submitting and dispatching windows.
function Move-ModelEntry([string]$folder, $entry, $queue, [string]$solvedJobDir, [switch]$Restore) {
    if (-not $entry.Path -or -not $folder) { throw '缺少源文件记录，请从工作区选择模型' }
    $archive = Join-Path $folder 'archive'
    $source = if ($Restore) { $archive } else { $folder }
    $target = if ($Restore) { $folder } else { $archive }
    $file = [IO.FileInfo]::new($entry.Path)
    if ($file.DirectoryName -ne [IO.Path]::GetFullPath($source).TrimEnd('\','/') -or
        $file.Extension -notin @('.mph','.lnk','.link','.url')) { throw '只能在工作区与归档目录之间移动模型' }
    if (-not $file.Exists) { throw '源文件已移走或不存在，请按 F5 刷新' }
    if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '跳过文件系统链接' }
    $reserved = @{}
    foreach ($other in $queue) {
        if ($other.status -notin @('pending','running') -or ($solvedJobDir -and $other.jobDir -eq $solvedJobDir)) { continue }
        foreach ($path in $other.model,$other.sourceEntry.Path,$other.solvedFile) {
            if ($path) { $reserved[$path] = $true }
        }
    }
    if ($reserved.ContainsKey($file.FullName)) { throw '其他作业正在使用此文件或已排队' }
    if (-not $Restore) { [void][IO.Directory]::CreateDirectory($archive) }
    if ([IO.File]::GetAttributes($archive) -band [IO.FileAttributes]::ReparsePoint) { throw '归档目录不能是文件系统链接' }
    $dest = Get-UnusedJobPath $target ([IO.Path]::GetFileNameWithoutExtension($file.Name)) $file.Extension $reserved
    if ([IO.File]::Exists($dest + '.lock')) { throw '目标文件有锁，已保留源文件' }
    $file.Refresh()
    if ((New-ModelEntry $file).Stamp -ne $entry.Stamp) { throw '源文件已更改，请按 F5 刷新后重新选择' }
    if ([IO.File]::Exists($file.FullName + '.lock')) { throw '源文件有锁，已保留' }
    [IO.File]::Move($file.FullName,$dest)
    return $dest
}

# A later job can release an input that was still busy when an earlier job finished.
function Set-ArchivedSource($queue, $entry, [string]$dest, [switch]$Restore) {
    $changed = $false
    foreach ($job in $queue) {
        if ($job.sourceEntry.Stamp -ne $entry.Stamp) { continue }
        if ($Restore) {
            if ($job.archivedSource -ne $entry.Path) { continue }
            # Preserve job.model and job.properties as the original solver input.
            $job.sourceEntry.Path = $dest
            $job.archivedSource = ''
        } else {
            if ($job.sourceEntry.Path -ne $entry.Path -or $job.archivedSource) { continue }
            Set-JobProp $job 'archivedSource' $dest
        }
        if ($job.archiveError) { $job.archiveError = '' }
        $changed = $true
    }
    return $changed
}

# Called only at a verified solve handoff, including a pending job resumed from its solved marker.
function Invoke-AutoArchive($job, $queue) {
    if (-not $job.sourceEntry -or $job.archivedSource -or $job.mode -notin @('solve','solve-only') -or
        $job.status -notin @('running','pending') -or $script:QueueRecovered) { return }
    try {
        $path = Join-Path $StateDir 'tui-settings.json'
        if (-not [IO.File]::Exists($path)) { return }
        $prefs = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        if ($prefs.AutoArchive -isnot [bool] -or -not $prefs.AutoArchive) { return }
        $spec = Read-JobSpec $job.jobDir
        if ([IO.File]::Exists((Join-Path $job.jobDir 'killed')) -or -not [IO.File]::Exists((Join-Path $job.jobDir 'solved')) -or
            -not [IO.File]::Exists($spec.solvedfile) -or ([IO.FileInfo]::new($spec.solvedfile)).Length -eq 0) { return }
        $dest = Move-ModelEntry $spec.modelsdir $job.sourceEntry $queue $job.jobDir
        [void](Set-ArchivedSource $queue $job.sourceEntry $dest)
    } catch {
        # Failure to tidy the source must never invalidate the solution or block export.
        Set-JobProp $job 'archiveError' $_.Exception.GetBaseException().Message
        Write-Warning ('未归档 ' + $job.sourceEntry.Path + ' · ' + $job.archiveError)
    }
}

function Invoke-TerminalArchive($request, $catalog, $session, [string]$folder) {
    $lock = Enter-StateWrite
    try {
        $queue = @(Get-Queue)
        if ($script:QueueRecovered) { throw '队列正在使用备份，暂不能移动模型' }
        $restore = $request.Kind -eq 'Restore'
        if ($restore) {
            $entries = @(foreach ($i in $request.Models) { $catalog.Archived[$i].Entry })
        } elseif ($request.JobDir) {
            $jobs = @($queue | Where-Object { $_.jobDir -eq $request.JobDir })
            if (-not $session.Dirs.Contains($request.JobDir) -or $jobs.Count -ne 1 -or
                $jobs[0].status -notin @('done','killed','failed') -or $jobs[0].archivedSource) {
                throw '此作业当前不可归档'
            }
            $entries = @($jobs[0].sourceEntry)
        } else {
            $entries = @(foreach ($i in $request.Models) { $catalog.Source[$i].Entry })
        }
        $moved = 0
        $changed = $false
        foreach ($entry in $entries) {
            try { $dest = Move-ModelEntry $folder $entry $queue -Restore:$restore }
            catch {
                $issue = [IO.Path]::GetFileName($entry.Path) + ' · ' + $_.Exception.GetBaseException().Message
                continue
            }
            $moved++
            if (Set-ArchivedSource $queue $entry $dest -Restore:$restore) { $changed = $true }
        }
        if ($changed) {
            Initialize-HandoffStates $queue
            Save-Queue $queue
        }
        $action = if ($restore) { '恢复' } else { '归档' }
        if ($moved -lt $entries.Count) { return "已$action $moved/$($entries.Count) · $issue" }
        if ($restore) {
            if ($moved -eq 1) { return ('已恢复至工作区  ' + [IO.Path]::GetFileName($dest)) }
            return "已恢复 $moved 项至工作区"
        }
        if ($moved -eq 1) { return ('已归档至 archive/' + [IO.Path]::GetFileName($dest)) }
        return "已归档 $moved 项至 archive/"
    } finally { $lock.Dispose() }
}
