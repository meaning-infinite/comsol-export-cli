#requires -Version 5.1
# Headless model picker and progress page with a private queue and text fixtures.
$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $PSScriptRoot
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$Root = Join-Path $temp ('TEMP_comsol_archive_' + [guid]::NewGuid().ToString('N'))
$Models = Join-Path $Root '模型'
$StateDir = Join-Path $Root 'state'
$QueueFile = Join-Path $StateDir 'queue.json'
$script:HandoffStates = @{}
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $ScriptDir 'cli.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw $errors[0] }
foreach ($fn in $ast.FindAll({param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
. (Join-Path $ScriptDir 'driver/ModelArchive.ps1')
. (Join-Path $ScriptDir 'driver/ConsoleUi.ps1')
. (Join-Path $ScriptDir 'driver/CpuPlacement.ps1')
function Assert($ok, $message) { if (-not $ok) { throw $message }; Write-Output "PASS $message" }
function Get-Recipes { [pscustomobject]@{Name='one'}; [pscustomobject]@{Name='two'} }
function Press([ConsoleKey]$key) {
    $ui.Key($key,0,$false,$false)
    if ($key -eq 'N') {
        $request = $ui.Next(0)
        if ($request.Kind -ne 'Refresh' -or -not $request.PreserveSelection) { throw 'Missing refresh command' }
        $next = Get-TerminalCatalog $Models
        Set-TerminalCatalog $ui $next $catalog
        $script:catalog = $next
    }
}
function Archive {
    Press R
    Press Y
    $request = $ui.Next(100)
    if ($request.Kind -ne 'Archive') { throw 'Expected an archive request' }
    $note = Invoke-TerminalArchive $request $catalog $session $Models
    $ui.Notify($note)
    Sync-TerminalArchive $ui $catalog -Force
    $note
}
function Restore-Selection {
    Press Enter; Press Y
    $request = $ui.Next(100)
    if ($request.Kind -ne 'Restore') { throw 'Expected a restore request' }
    $note = Invoke-TerminalArchive $request $catalog $session $Models
    Show-TerminalArchive $ui $catalog
    $ui.Notify($note)
    Sync-TerminalArchive $ui $catalog -Force
    $note
}
try {
    [void][IO.Directory]::CreateDirectory($StateDir)
    [void][IO.Directory]::CreateDirectory((Join-Path $Models 'solved'))
    Import-CliRuntime
    $session = New-TerminalSession
    $ui = [ComsolCli.Terminal]::new('test',@([ComsolCli.CpuGroup]@{Id=0;Count=8}))
    $archive = Join-Path $Models 'archive'
    $external = Join-Path $Root 'external.mph'
    [IO.File]::WriteAllText($external,'target')
    [IO.File]::WriteAllText((Join-Path $Models 'B.link'),$external)
    foreach ($name in 'A.mph','C.mph','D.mph','solved/A.mph') {
        [IO.File]::WriteAllText((Join-Path $Models $name),$name)
    }
    $catalog = Get-TerminalCatalog $Models
    Set-TerminalCatalog $ui $catalog
    Assert ([IO.Directory]::Exists($archive) -and $catalog.Source.Count -eq 4) 'create archive and keep solved models separate'
    [IO.File]::WriteAllText((Join-Path $archive 'A.mph'),'older')
    Press Tab; Press S; Press Tab; Press Tab
    Press Spacebar; Press S; Press Spacebar
    Press R; Press Escape
    Assert (-not $ui.Next(0) -and [IO.File]::Exists((Join-Path $Models 'A.mph'))) 'cancel before moving any file'
    $note = Archive
    Assert ($note -match '已归档 2' -and $catalog.Source.Count -eq 2 -and
        [IO.File]::ReadAllText((Join-Path $archive 'A.mph')) -eq 'older' -and
        [IO.File]::ReadAllText((Join-Path $archive 'A (2).mph')) -eq 'A.mph' -and
        [IO.File]::Exists((Join-Path $archive 'B.link')) -and [IO.File]::ReadAllText($external) -eq 'target') 'multi-select, same-name suffix, shortcut only'
    Press Enter
    Assert (-not $ui.Next(0)) 'archive does not select a replacement input'
    Press Spacebar; Press Enter
    $submit = $ui.Next(0)
    Assert ($submit.Kind -eq 'Submit' -and $submit.Models[0] -eq 0 -and $catalog.Source[0].Name -eq 'C.mph' -and
        $submit.Recipes[0] -eq 1) 'preserve recipe and submit the intended remaining model'
    $ui.Notify('')
    Press M; Press M; Press R; Press Y
    Assert (-not $ui.Next(0) -and [IO.File]::Exists((Join-Path $Models 'solved/A.mph'))) 'export picker excludes solved files from archive'
    Press M
    $entry = $catalog.Source[0].Entry
    $job = [pscustomobject]@{id='C'; sourceEntry=$entry; model=$entry.Path; jobDir=(Join-Path $Root 'job'); status='pending'}
    Save-Queue @($job)
    Assert ((Archive) -match '排队' -and [IO.File]::Exists($job.model)) 'pending job protects the input'
    $job.status = 'running'
    Save-Queue @($job)
    Assert ((Archive) -match '正在使用' -and [IO.File]::Exists($job.model)) 'running job protects the input'
    $job.status = 'killed'
    Save-Queue @($job)
    [void]$session.Dirs.Add($job.jobDir)
    $ui.SetJobs((Get-TerminalSnapshot $session.Dirs).Rows)
    Press P
    [IO.File]::WriteAllText($job.model+'.lock','external')
    Assert ((Archive) -match '有锁' -and [IO.File]::ReadAllText($job.model+'.lock') -eq 'external') 'external lock left untouched'
    [IO.File]::Delete($job.model+'.lock')
    $note = Archive
    $saved = @(Get-Queue)[0]
    Assert ($saved.status -eq 'killed' -and $saved.archivedSource -eq (Join-Path $archive 'C.mph') -and
        [IO.File]::Exists($saved.archivedSource) -and $catalog.Source.Count -eq 1) 'archive a stopped input from progress, preserve job status'
    Press N; Press Spacebar
    $path = $catalog.Source[0].Entry.Path
    [IO.File]::AppendAllText($path,'changed')
    Assert ((Archive) -match '已更改' -and [IO.File]::Exists($path)) 'never move a replacement behind stale selection'
    Assert (@(Get-ModelFiles $Models).Count -eq 1) 'archive is not scanned as input'

    $entry = @(Get-ModelFiles $Models)[0].Entry
    $solved = Join-Path $Models 'solved/D.mph'
    [void][IO.Directory]::CreateDirectory($job.jobDir)
    [IO.File]::WriteAllLines((Join-Path $job.jobDir 'job.properties'),@("modelsdir=$Models","solvedfile=$solved"),[Text.Encoding]::UTF8)
    [IO.File]::WriteAllText((Join-Path $job.jobDir 'solved'),'')
    [IO.File]::WriteAllText($solved,'solution')
    $job = [pscustomobject]@{sourceEntry=$entry; model=$path; jobDir=$job.jobDir; status='running'; mode='solve'}
    $other = [pscustomobject]@{sourceEntry=$entry; model=$path; jobDir='other'; status='pending'}
    Invoke-AutoArchive $job @($job)
    Assert ([IO.File]::Exists($path) -and -not $job.archivedSource) 'default settings protect the input'
    [IO.File]::WriteAllText((Join-Path $StateDir 'tui-settings.json'),'{"AutoArchive":true}')
    Invoke-AutoArchive $job @($job,$other) 3>$null
    Assert ($job.archiveError -match '排队' -and $job.status -eq 'running' -and [IO.File]::Exists($path)) 'archive failure leaves solve and source intact'
    $other.status = 'done'
    Invoke-AutoArchive $job @($job,$other)
    Assert ($other.archivedSource -eq $job.archivedSource -and [IO.File]::Exists($job.archivedSource) -and
        -not $job.archiveError -and [IO.File]::ReadAllText($solved) -eq 'solution') 'shared jobs track the same archived source and retain the solution'

    [IO.File]::WriteAllText((Join-Path $Models 'C.mph'),'replacement')
    [IO.File]::WriteAllText((Join-Path $Models 'Z.mph'),'keep-selected')
    Sync-TerminalArchive $ui $catalog -Force
    Press End; Press Spacebar
    Press G
    Assert ($ui.Next(0).Kind -eq 'ListArchive') 'archive tab requests its own catalog'
    Show-TerminalArchive $ui $catalog
    Assert ($catalog.Archived.Count -eq 5 -and $catalog.Archived.Name -contains 'B.link') 'archive lists real file names and named shortcuts'
    Press A; Press Enter; Press Escape
    Assert (-not $ui.Next(0) -and [IO.File]::Exists($saved.archivedSource)) 'cancel restore without moving files'
    $note = Restore-Selection
    $updated = @(Get-Queue)[0]
    Assert ($note -match '恢复 5 项' -and $catalog.Archived.Count -eq 0 -and $catalog.Source.Count -eq 7 -and
        [IO.File]::ReadAllText((Join-Path $Models 'C.mph')) -eq 'replacement' -and
        [IO.File]::ReadAllText((Join-Path $Models 'C (2).mph')) -eq 'C.mph') 'multi-restore protects same-name workspace files'
    Assert (-not $updated.archivedSource -and $updated.sourceEntry.Path -eq (Join-Path $Models 'C (2).mph') -and
        $updated.model -eq (Join-Path $Models 'C.mph') -and $updated.status -eq 'killed') 'restore updates the archive action but keeps original job metadata'
    Assert ([IO.File]::ReadAllText((Join-Path $Models 'B.link')) -eq $external -and [IO.File]::ReadAllText($external) -eq 'target' -and
        [IO.File]::ReadAllText($solved) -eq 'solution') 'restore leaves external shortcut targets and solved outputs alone'
    Press N; Press Enter
    $submit = $ui.Next(0)
    Assert ($submit.Kind -eq 'Submit' -and $submit.Models.Count -eq 1 -and $catalog.Source[$submit.Models[0]].Name -eq 'Z.mph' -and
        $submit.Recipes[0] -eq 1) 'restored models appear immediately without changing the workspace selection'
    $ui.Notify('')
    [IO.File]::WriteAllText((Join-Path $archive 'changed.mph'),'before')
    Press G
    $null = $ui.Next(0)
    Show-TerminalArchive $ui $catalog
    [IO.File]::AppendAllText((Join-Path $archive 'changed.mph'),'after')
    Assert ((Restore-Selection) -match '已更改' -and -not [IO.File]::Exists((Join-Path $Models 'changed.mph'))) 'stale archive selection cannot restore a replacement'
    Press Spacebar
    [IO.File]::WriteAllText((Join-Path $archive 'another.mph'),'from another window')
    $catalog.ArchiveTime = [datetime]::MinValue
    Sync-TerminalArchive $ui $catalog
    Assert ($catalog.Archived.Count -eq 2 -and (Restore-Selection) -match 'changed.mph' -and
        [IO.File]::Exists((Join-Path $archive 'another.mph'))) 'background additions do not redirect a marked restore'
    Press N
    Press A; Press A; Press Home; Press Spacebar
    $chosen = $catalog.Source[0].Entry.Path
    [IO.File]::WriteAllText((Join-Path $Models '000_new.mph'),'new source')
    [IO.File]::WriteAllText((Join-Path $Models 'solved/000_new.mph'),'new solution')
    function Get-Recipes { [pscustomobject]@{Name='added'}; [pscustomobject]@{Name='one'}; [pscustomobject]@{Name='two'} }
    Press N; Press Enter
    $submit = $ui.Next(0)
    Assert ($catalog.Source[0].Name -eq '000_new.mph' -and $catalog.Solved[0].Name -eq '000_new.mph' -and
        $submit.Kind -eq 'Submit' -and $submit.Models.Count -eq 1 -and $catalog.Source[$submit.Models[0]].Entry.Path -eq $chosen -and
        $catalog.Recipes[$submit.Recipes[0]].Name -eq 'two') 'workspace refresh remaps source and recipe after new entries sort ahead'
    $ui.Notify('')
    [IO.File]::AppendAllText($chosen,'replacement')
    Press N; Press Enter
    Assert (-not $ui.Next(0)) 'workspace refresh does not arm a replaced input'
} finally {
    if ($ui) { $ui.Dispose() }
    $path = [IO.Path]::GetFullPath($Root)
    if ([IO.Path]::GetDirectoryName($path) -eq $temp -and [IO.Path]::GetFileName($path) -like 'TEMP_comsol_archive_*') {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
