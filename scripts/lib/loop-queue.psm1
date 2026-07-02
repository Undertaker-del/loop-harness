# loop-queue.psm1 - 汎用ループキューの状態機械 (loop engineering v3 / human-on-the-loop, rank5)
# PowerShell 5.1 互換。Night Shift の queue.py (実証済み) を汎用ループ層へ移植したもの。
#
# 責務分離: queue = 状態の台帳 / 各 task_dir の loop.json = 実行宣言。
# 状態遷移は全てここに置き、loop-dispatch.ps1 はプロセス起動だけの薄いラッパーに保つ。
#
# 状態: queued(実行待ち) / looping(loop-run.ps1 実行中) / done(green) / failed(予算切れ) /
#       needs-human(人間判断待ち=終端) / limit-paused(usage limit, resume_at で再開)
# exit code -> status: 0=done / 1=budget(retry上限まで queued 再投入, 超えたら failed) /
#                       2=needs-human / 3=limit-paused(resume_at=now+N分)

$script:VALID_STATUSES    = @('queued', 'looping', 'done', 'failed', 'needs-human', 'limit-paused')
$script:TERMINAL_STATUSES = @('done', 'failed', 'needs-human')
# 実行可能順: 中断 (limit-paused) を未着手 (queued) より優先 (queue.py の _RUNNABLE_ORDER 準拠)
$script:RUNNABLE_ORDER    = @('limit-paused', 'queued')

function _NowIso { param($Now)
    if ($Now) { return ([datetime]$Now).ToString('o') }
    return (Get-Date).ToString('o')
}

function _NewTask { param($src)
    [pscustomobject]@{
        id         = [string]$src.id
        task_dir   = [string]$src.task_dir
        status     = if ($src.status) { [string]$src.status } else { 'queued' }
        updated    = [string]$src.updated
        iterations = [int]($src.iterations)
        retries    = [int]($src.retries)
        detail     = if ($src.detail) { [string]$src.detail } else { '' }
        resume_at  = if ($src.resume_at) { [string]$src.resume_at } else { $null }
    }
}

function New-LoopQueue { [pscustomobject]@{ tasks = @() } }

function Get-LoopQueue { param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return (New-LoopQueue) }
    $data = Get-Content $Path -Raw | ConvertFrom-Json
    $tasks = @()
    if ($data.tasks) { $tasks = @($data.tasks | ForEach-Object { _NewTask $_ }) }
    [pscustomobject]@{ tasks = $tasks }
}

function Save-LoopQueue { param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $payload = [pscustomobject]@{ tasks = @($Queue.tasks) }
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($payload | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $Path -Force
}

function Get-QueueTask { param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][string]$Id)
    foreach ($t in $Queue.tasks) { if ($t.id -eq $Id) { return $t } }
    return $null
}

# loop.json を持つ task_dir を投入。既存 id はスキップ (冪等)。追加なら $true。
function Add-LoopTask { param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$TaskDir, $Now)
    if (Get-QueueTask -Queue $Queue -Id $Id) { return $false }
    $task = _NewTask ([pscustomobject]@{ id = $Id; task_dir = $TaskDir; status = 'queued'; updated = (_NowIso $Now) })
    $Queue.tasks = @($Queue.tasks) + $task
    return $true
}

function Set-TaskStatus {
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Status,
          $Now, [string]$Detail = '', $ResumeAt = $null)
    if ($script:VALID_STATUSES -notcontains $Status) {
        throw "invalid status '$Status' (expected one of: $($script:VALID_STATUSES -join ', '))"
    }
    $t = Get-QueueTask -Queue $Queue -Id $Id
    if (-not $t) { throw "unknown task '$Id'" }
    $t.status = $Status
    $t.updated = (_NowIso $Now)
    if ($Detail) { $t.detail = $Detail }
    if ($ResumeAt) { $t.resume_at = ([datetime]$ResumeAt).ToString('o') }
    return $t
}

# 次に実行すべきタスク。limit-paused は resume_at <= now のものだけ実行可。無ければ $null。
function Get-NextPendingTask { param([Parameter(Mandatory)]$Queue, $Now)
    $nowDt = if ($Now) { [datetime]$Now } else { Get-Date }
    foreach ($status in $script:RUNNABLE_ORDER) {
        foreach ($t in $Queue.tasks) {
            if ($t.status -ne $status) { continue }
            if ($status -eq 'limit-paused' -and $t.resume_at) {
                if (([datetime]$t.resume_at) -gt $nowDt) { continue }  # 再開時刻前
            }
            return $t
        }
    }
    return $null
}

function Get-RunningCount { param([Parameter(Mandatory)]$Queue)
    @($Queue.tasks | Where-Object { $_.status -eq 'looping' }).Count
}

# 並列上限未満なら新規開始可。直列運用 (MaxConcurrent=1) では looping が無い時だけ true。
function Test-CanStart { param([Parameter(Mandatory)]$Queue, [int]$MaxConcurrent = 1)
    return ((Get-RunningCount -Queue $Queue) -lt $MaxConcurrent)
}

# loop-run.ps1 の exit code を status へ反映。budget(1) は retry 上限まで自動再投入。
function Update-StatusByExit {
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][int]$ExitCode,
          [int]$MaxRetries = 2, [int]$ResumeAfterMinutes = 60, $Now)
    $t = Get-QueueTask -Queue $Queue -Id $Id
    if (-not $t) { throw "unknown task '$Id'" }
    $nowDt = if ($Now) { [datetime]$Now } else { Get-Date }
    switch ($ExitCode) {
        0 { Set-TaskStatus -Queue $Queue -Id $Id -Status 'done' -Now $nowDt | Out-Null }
        1 {
            if ($t.retries -lt $MaxRetries) {
                $t.retries = $t.retries + 1
                Set-TaskStatus -Queue $Queue -Id $Id -Status 'queued' -Now $nowDt -Detail "budget retry $($t.retries)/$MaxRetries" | Out-Null
            } else {
                Set-TaskStatus -Queue $Queue -Id $Id -Status 'failed' -Now $nowDt -Detail "budget exhausted after $($t.retries) retries" | Out-Null
            }
        }
        2 { Set-TaskStatus -Queue $Queue -Id $Id -Status 'needs-human' -Now $nowDt | Out-Null }
        3 { Set-TaskStatus -Queue $Queue -Id $Id -Status 'limit-paused' -Now $nowDt -ResumeAt $nowDt.AddMinutes($ResumeAfterMinutes) | Out-Null }
        default { Set-TaskStatus -Queue $Queue -Id $Id -Status 'failed' -Now $nowDt -Detail "unexpected exit $ExitCode" | Out-Null }
    }
    return (Get-QueueTask -Queue $Queue -Id $Id).status
}

# 終端 (done/failed/needs-human) をアーカイブへ移し queue から外す。戻り値=移動数。
# 注: これを怠ると running/started 計数が持ち越され can-start が詰まる (Night Shift E2E 2026-06-11 知見)。
function Move-FinishedTasks { param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][string]$ArchivePath)
    $finished = @($Queue.tasks | Where-Object { $script:TERMINAL_STATUSES -contains $_.status })
    if ($finished.Count -eq 0) { return 0 }
    $existing = @()
    if (Test-Path $ArchivePath) {
        $a = Get-Content $ArchivePath -Raw | ConvertFrom-Json
        if ($a.tasks) { $existing = @($a.tasks) }
    }
    $existing = @($existing) + $finished
    $dir = Split-Path -Parent $ArchivePath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $payload = [pscustomobject]@{ tasks = @($existing) }
    $tmp = "$ArchivePath.tmp"
    [IO.File]::WriteAllText($tmp, ($payload | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Path $tmp -Destination $ArchivePath -Force
    $Queue.tasks = @($Queue.tasks | Where-Object { $script:TERMINAL_STATUSES -notcontains $_.status })
    return $finished.Count
}

Export-ModuleMember -Function New-LoopQueue, Get-LoopQueue, Save-LoopQueue, Get-QueueTask,
    Add-LoopTask, Set-TaskStatus, Get-NextPendingTask, Get-RunningCount, Test-CanStart,
    Update-StatusByExit, Move-FinishedTasks
