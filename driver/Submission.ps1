$publishReady = $false
# The terminal passes the exact records it displayed. Never rescan and reinterpret indices at submit time.
if ($TuiRequest) {
    $modelList = @($chosenModels)
    $selected = @($chosenRecipes)
    if (-not $modelList.Count) { throw '请选择模型。' }
    foreach ($item in $modelList) {
        if (-not [IO.File]::Exists($item.FullName)) { throw ('找不到模型 ' + $item.FullName) }
    }
} else {
    $Models = Resolve-ModelsFolder $Models
    Write-Host ('  读取模型目录 ' + $Models) -ForegroundColor DarkGray
    $modelFiles = @(Get-ModelFiles $Models)
    $solvedDir = Join-Path $Models 'solved'
    $solvedFiles = @()
    if (Test-Path -LiteralPath $solvedDir) { $solvedFiles = @(Get-ModelFiles $solvedDir) }
    $fromSolved = $false
    # solved\ 作为“额外一项”挂在模型列表最后：序号 = 当前条数 + 1
    $solvedNo = 0
    if ($solvedFiles.Count -gt 0) { $solvedNo = $modelFiles.Count + 1 }
    if ($modelFiles.Count -eq 0 -and $solvedNo -eq 0) { throw "目录里没有 .mph 或指向 .mph 的快捷方式: $Models" }

    $miRaw = [string]$ModelIndex
    $pickAll = $false
    $idxs = @()
    if (-not [string]::IsNullOrWhiteSpace($miRaw)) {
        # -ModelIndex / 兼容旧的输入方式：直接解析，不弹菜单
        if ($miRaw -match '^\s*a\s*$') {
            $idxs = @(1..$modelFiles.Count)
            $pickAll = $true
        } elseif ($solvedNo -gt 0 -and $miRaw -match ('^\s*' + $solvedNo + '\s*$')) {
            $modelFiles = $solvedFiles
            $solvedNo = 0
            $fromSolved = $true
            $miRaw = ''
        } else {
            $idxs = @(ConvertTo-IndexList $miRaw $modelFiles.Count)
            if ($idxs.Count -eq 0) { throw ('模型序号无效: ' + $ModelIndex) }
        }
    }
    while ($idxs.Count -eq 0) {
        $items = @()
        $colors = @()
        for ($i = 0; $i -lt $modelFiles.Count; $i++) {
            # 快捷方式直接显示它指向的模型名（不再显示「链接名 → 目标」，也不做特殊标色）
            $label = [System.IO.Path]::GetFileName($modelFiles[$i].FullName)
            $color = 'Gray'
            if ($modelFiles[$i].Missing) { $label = $label + '  （目标不存在）'; $color = 'DarkYellow' }
            $items += $label
            $colors += $color
        }
        if ($solvedNo -gt 0) {
            $items += ('从 \solved 中选择（共 {0} 个）' -f $solvedFiles.Count)
            $colors += 'Gray'
        }
        $title = '选择模型'
        if ($fromSolved) { $title = '选择模型（solved\）' }

        # 空格勾选多个；回车=当前行；Esc 放弃本次运行
        $picks = @(Read-Menu $title $items 1 -Multi -ItemColors $colors)
        if ($picks.Count -eq 0) {
            Write-Host '  已取消，未启动任何作业。' -ForegroundColor Yellow
            return
        }
        if ($solvedNo -gt 0 -and ($picks -contains $solvedNo)) {
            Start-Sleep -Milliseconds 120
            $plain = @($picks | Where-Object { $_ -ne $solvedNo })
            if ($plain.Count -eq 0) {
                # 只选了 solved\：整份列表换过去重选一次（换过去后这一项不再出现，避免套娃）
                $modelFiles = $solvedFiles
                $solvedNo = 0
                $fromSolved = $true
                Write-Host ('  已切到 ' + $solvedDir) -ForegroundColor Cyan
                continue
            }
            $picks = $plain
        }
        if ($picks.Count -eq $modelFiles.Count) { $pickAll = $true }
        $idxs = $picks
    }
    # solved\ 里的是算过的模型：默认只导出。这里强制不重算——输出路径就是
    # <models>\solved\<outname>.mph，重算时输入和输出可能同名，等于边读边覆盖自己。
    if ($fromSolved -and $solveOnly) { throw '仅求解请选择 models 中的源模型。' }
    if ($fromSolved -and $doSolve) {
        $doSolve = $false
        if ($Mode -eq 'solve') {
            throw ('solved\ 里的模型是按「只导出」使用的：重算会把它自己覆盖掉。要重算请选 models\ 里的裸模型: ' + $modelFiles[0].FullName)
        }
        Write-Host '  solved\ 里的模型：只导出（要重算请选 models\ 里的裸模型）' -ForegroundColor Cyan
    }
    $modelList = @($idxs | ForEach-Object { $modelFiles[$_-1] })
    # a=全部：失效的快捷方式直接跳过并提示，不让整个队列被一条坏链接卡死
    if ($pickAll) {
        $skipped = @($modelList | Where-Object { $_.Missing })
        foreach ($s in $skipped) { Write-Host ('  跳过（快捷方式目标不存在）: ' + $s.Name) -ForegroundColor DarkYellow }
        $modelList = @($modelList | Where-Object { -not $_.Missing })
        if ($modelList.Count -eq 0) { throw '选中的模型都不可用（快捷方式都指向不存在的文件）' }
    }
    $bad = @($modelList | Where-Object { $_.Missing })
    if ($bad.Count -gt 0) {
        $msg = @('这些快捷方式的目标模型不存在（快捷方式可能过期了，重建或者改指向新文件）：')
        foreach ($b in $bad) {
            $msg += ('  ' + $b.Name + '  →  ' + $b.FullName)
            # 目标被改过名（常见：多加了 _npim 之类后缀）就给个提示，不自动改，免得指错文件
            $d = Split-Path -Parent $b.FullName
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($b.FullName)
            if ((Test-Path -LiteralPath $d) -and $stem) {
                $near = @(Get-ChildItem -LiteralPath $d -Filter ($stem + '*.mph') -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })
                if ($near.Count -eq 1) { $msg += ('      疑似同名新文件: ' + $near[0].Name) }
            }
        }
        throw ($msg -join [Environment]::NewLine)
    }
    if ($solveOnly) {
        if ($Recipe) { throw '仅求解不需要配方。' }
        $selected = @()
    } else {
        $recipes = @(Get-Recipes)
        $recipeNames = @($recipes | ForEach-Object { $_.Name })
        if ($Recipe -and ($Recipe -join '').Trim()) {
            $selected = @(foreach ($argument in $Recipe) {
                # 完整名称优先，让文件名本身含逗号的已有配方仍可单独指定。
                $names = if ($recipeNames -contains $argument) { $argument } else { $argument -split '[,，]' }
                foreach ($name in $names) {
                    $match = $recipes | Where-Object { $_.Name -eq $name.Trim() } | Select-Object -First 1
                    if (-not $match) { throw ('找不到配方 ' + $name + '（可选 ' + ($recipeNames -join '、') + '）') }
                    $match
                }
            })
        } else {
            $indices = @(Read-Menu '选择配方' $recipeNames 1 -Multi)
            if (-not $indices.Count) { Write-Host '  已取消，未启动任何作业。' -ForegroundColor Yellow; return }
            $selected = @($indices | ForEach-Object { $recipes[$_ - 1] })
        }
    }
}
$chosenNames = @{}
$selection = @(foreach ($r in $selected) {
    if ($chosenNames.ContainsKey($r.Name)) { continue }
    $chosenNames[$r.Name] = $true
    $cfg = $r.Data
    if (-not $cfg.NameTemplate) { throw ('配方缺少 NameTemplate: ' + $r.Name) }
    $scope = if ($cfg.SolScope) { ([string]$cfg.SolScope).ToLowerInvariant() } else { 'study' }
    if ($scope -notin @('study','all')) { throw ('配方 ' + $r.Name + ' 的 SolScope 取 study 或 all') }
    [pscustomobject]@{ Name=$r.Name; Data=$cfg; Scope=$scope; Blocks=@() }
})
$recipeLabel = if ($solveOnly) { '' } else { $selection.Name -join '、' }
if (-not $solveOnly -and -not $selection.Count) { throw '请选择导出配方。' }
$studies = @($selection | ForEach-Object { if ($_.Data.Study) { [string]$_.Data.Study } } | Select-Object -Unique)
if ($doSolve -and $studies.Count -gt 1) {
    throw ('同一求解作业只能运行一个研究。所选配方指定了 ' + ($studies -join '、') + '。请按研究分别提交，已有解可在「只导出」中一起选择。')
}
$study = if ($studies.Count) { $studies[0] } else { '' }
if ($Cores -lt 0 -or ($Cores -gt 0 -and $Cores -gt (Get-CpuBudget))) { throw '核数超出本机范围' }
$heapMB = if ($solveOnly) { 0 } else { Get-RequestedHeapMB }
$plans = @(foreach ($m in $ModelList) {
    $modelName = Get-ResultModelName $m
    $outputNames = @(foreach ($r in $selection) {
        Format-JobName $r.Data.NameTemplate @{ task=[string]$r.Data.Task; model=$modelName; stamp=$Stamp }
    })
    foreach ($leaf in (@($modelName) + $outputNames)) {
        if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
            $leaf -match '[. ]$|^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)') { throw ('作业输出文件名无效 ' + $leaf) }
    }
    $n = if ($selection.Count -eq 1) { $outputNames[0] } else { $modelName }
    [pscustomobject]@{ model=$m; modelName=$modelName; outName=$n; recipeOutputs=$outputNames }
})
$seen = @{}
foreach ($plan in $plans) {
    $key = $plan.model.FullName + '|' + $plan.outName
    if ($seen.ContainsKey($key)) { throw ('重复选择同一模型和输出名 ' + $plan.outName) }
    $seen[$key] = $true
}

Write-Host ''
if ($selection.Count -gt 1) { Write-Host ('  所选配方（每个模型） ' + $recipeLabel) }
$cpuMode = ''
if (-not $DryRun) {
    if ($TuiRequest) {
        $cpuMode = $TuiRequest.Policy
    } elseif ($plans.Count -eq 1) {
        $choice = Read-Menu '执行？共 1 个作业' @('自动指定 CPU 组','手动指定 CPU 组','取消执行') 1 -Quiet
        if ($choice -eq 1) { $cpuMode = 'legacy-auto' }
        elseif ($choice -eq 2) { $cpuMode = 'batch-manual' }
    } else {
        $items = @('自动指定空闲 CPU 组','全体自动指定 CPU 组（单组）',
                   '全体手动指定 CPU 组（单组）','逐个自动指定 CPU 组（允许多组）',
                   '逐个手动指定 CPU 组（允许多组）','取消执行')
        $choice = Read-Menu ('执行？共 ' + $plans.Count + ' 个作业') $items 1 -Quiet
        $cpuMode = @{1='initial-auto';2='batch-auto';3='batch-manual';4='stagger-auto';5='stagger-manual'}[[int]$choice]
    }
    if (-not $cpuMode) { Write-Host '  已取消。' -ForegroundColor Yellow; return }
    $initialGroups = $null
    if ($cpuMode -in @('initial-auto','batch-auto') -or
        ($TuiRequest -and $cpuMode -eq 'legacy-auto' -and $sample.Count -gt 1 -and
            @($sample | Where-Object { $_.Count -ge $Cores }).Count)) {
        Initialize-CpuGroups
        $groups = if ($TuiRequest -and $sample.Count) { $sample } else { [ComsolCli.CpuGroups]::Sample() }
        if ($cpuMode -eq 'batch-auto') {
            $group = Select-CpuGroup $groups $Cores @{}
            if (-not $group) { throw '没有能容纳请求核数的 CPU 组。' }
            foreach ($plan in $plans) { Set-JobProp $plan 'cpuGroup' ([int]$group.Id) }
        } else {
            # Sample outside the write lock. Rank against the latest queue inside it.
            $cpuMode = 'initial-auto'
            $initialGroups = $groups
        }
    }
    if ($cpuMode -eq 'batch-manual') {
        $group = if ($TuiRequest) { $TuiRequest.Groups[0] } else { Read-RequestedCpuGroup $Cores }
        if ($null -eq $group) { Write-Host '  已取消。' -ForegroundColor Yellow; return }
        foreach ($plan in $plans) { Set-JobProp $plan 'cpuGroup' $group }
    }
    if ($cpuMode -eq 'stagger-manual') {
        for ($i = 0; $i -lt $plans.Count; $i++) {
            $title = '作业 {0}/{1} · {2}：选择 CPU 组' -f ($i + 1),$plans.Count,$plans[$i].modelName
            $group = Read-RequestedCpuGroup $Cores $title
            if ($null -eq $group) { Write-Host '  已取消。' -ForegroundColor Yellow; return }
            Set-JobProp $plans[$i] 'cpuGroup' $group
        }
    }
}
$moduleIds = @(foreach ($r in $selection) { foreach ($u in $r.Data.Use) { if ($u.Module) { [string]$u.Module } } })
$moduleDefs = if ($moduleIds.Count) { Get-ModuleDefs -Only $moduleIds } else { @{} }
$blockCount = 0
foreach ($r in $selection) {
    $r.Blocks = @(Expand-Blocks $r.Data $moduleDefs)
    if (-not $r.Blocks.Count) { throw ('配方没有任何导出内容（Use 或 Export 为空）: ' + $r.Name) }
    $blockCount += $r.Blocks.Count
    if ($DryRun) {
        Write-Host ('  配方 ' + $r.Name)
        foreach ($b in $r.Blocks) { Write-Host ('  导出块: ' + $b.Type + ' / ' + $b.Name) }
    }
}
if ($DryRun) {
    if ($solveOnly) { Write-Host '  仅求解，保存到 models/solved，不执行导出。' }
    Write-Host ('  预览：共 ' + $plans.Count + ' 个作业，未写入队列、未启动计算。')
    return
}
$publishReady = $true
