# loop-dispatch.ps1 - 自動トリガ層 (loop engineering v3 / human-on-the-loop, rank5)
# PowerShell 5.1 互換。queue を読み、can-start なら next-pending を loop-run.ps1 で起動し、
# exit code で status を更新する。人間はキューに loop.json を積むだけ (= ゴール投入) になり、
# 起動・反復・失敗対応のトリガから外れる (DISCOVER の自走化)。
#
# 状態遷移は lib/loop-queue.psm1 (状態機械) に委譲し、この script はプロセス起動だけの薄いラッパー。
#   exit 0=done / 1=budget(retry上限まで自動再投入) / 2=needs-human / 3=limit-paused(時刻で自動再開)
#
# 使い方:
#   # task_dir をキューに投入 (id = フォルダ名、task_dir に loop.json が要る)
#   loop-dispatch.ps1 -Enqueue "C:\...\tasks\2026-06-17_foo"
#   # キュー一覧
#   loop-dispatch.ps1 -List
#   # 1 巡だけドレイン (Scheduler から呼ぶ既定動作)
#   loop-dispatch.ps1
#   # 実起動せず計画だけ確認
#   loop-dispatch.ps1 -DryRun
#   # 常駐 poll
#   loop-dispatch.ps1 -Watch -IntervalSeconds 300
#
# trust: 公式 settings docs に programmatic な trust 事前承認手段は無い (2026-06-17 確認)。
#   未 trust の WorkDir は起動せず needs-human にして通知する (~/.claude.json を読み取りのみで確認)。

param(
    [string]$QueueFile = "$env:USERPROFILE\.claude\loop-queue.json",
    [int]$MaxConcurrent = 1,
    [int]$MaxRetries = 2,
    [int]$ResumeAfterMinutes = 60,
    [int]$MaxTasksPerRun = 0,          # 0 = この呼び出しで runnable を全てドレイン
    [double]$DailyUsdCap = 0,          # rank8: 日次コスト上限 (0=無制限)。超過で新規起動を拒否
    [double]$MonthlyUsdCap = 0,        # rank8: 月次コスト上限 (0=無制限)
    [string]$NotifyWebhook = "",
    [string]$NotifyChannel = "review",
    [switch]$ArchiveOnStart,
    [switch]$AssumeTrusted,            # trust 確認をスキップ (ユーザーが保証する場合)
    [switch]$DryRun,
    [switch]$List,
    [string]$Enqueue = "",
    [switch]$Watch,
    [int]$IntervalSeconds = 300
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot "lib\loop-queue.psm1") -Force
$script:BudgetLib = Join-Path $PSScriptRoot "lib\budget-ledger.ps1"
if (Test-Path $script:BudgetLib) { . $script:BudgetLib }
$script:LoopRun = Join-Path $PSScriptRoot "loop-run.ps1"
$script:NotifyScript = Join-Path $PSScriptRoot "notify-run.ps1"
$script:ArchivePath = [IO.Path]::ChangeExtension($QueueFile, $null).TrimEnd('.') + "-archive.json"

function Send-DispatchNotify([string]$status, [string]$title, [string]$body) {
    try {
        if (-not (Test-Path $script:NotifyScript)) { return }
        . $script:NotifyScript
        [void](Send-LoopNotification -Title $title -Body $body -Status $status -Channel $NotifyChannel -WebhookUrl $NotifyWebhook)
    } catch { Write-Host "dispatch notify failed: $($_.Exception.Message)" -ForegroundColor DarkYellow }
}

# 公式に programmatic trust 承認手段が無いため、読み取りのみで確認 (書き込まない)。
function Test-WorkspaceTrust([string]$dir) {
    $cfg = Join-Path $env:USERPROFILE ".claude.json"
    if (-not (Test-Path $cfg)) { return $false }
    try { $json = Get-Content $cfg -Raw | ConvertFrom-Json } catch { return $false }
    if (-not $json.projects) { return $false }
    $target = $null
    try { $target = [IO.Path]::GetFullPath($dir).TrimEnd('\') } catch { return $false }
    foreach ($p in $json.projects.PSObject.Properties) {
        $pn = $null
        try { $pn = [IO.Path]::GetFullPath($p.Name).TrimEnd('\') } catch { continue }
        if ($pn -ieq $target) { return [bool]$p.Value.hasTrustDialogAccepted }
    }
    return $false
}

function Read-LoopConfig([string]$taskDir) {
    $loopJson = Join-Path $taskDir "loop.json"
    if (-not (Test-Path $loopJson)) { return $null }
    try { return (Get-Content $loopJson -Raw | ConvertFrom-Json) } catch { return $null }
}

function Build-LoopRunArgs($task, $cfg) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:LoopRun,
        '-WorkDir', $task.task_dir,
        '-Prompt', [string]$cfg.prompt,
        '-VerifyCommand', [string]$cfg.verify_command)
    if ($cfg.max_iterations) { $a += @('-MaxIterations', [string]$cfg.max_iterations) }
    if ($cfg.model)          { $a += @('-Model', [string]$cfg.model) }
    if ($cfg.effort)         { $a += @('-Effort', [string]$cfg.effort) }
    if ($cfg.use_goal)       { $a += '-UseGoal' }
    if ($cfg.rubric) {
        $rp = [string]$cfg.rubric
        if (-not [IO.Path]::IsPathRooted($rp)) { $rp = Join-Path $task.task_dir $rp }
        $a += @('-RubricFile', $rp)
    }
    if ($cfg.max_run_usd) { $a += @('-MaxRunUsd', [string]$cfg.max_run_usd) }
    if ($cfg.review)      { $a += '-Review' }
    if ($NotifyWebhook) { $a += @('-NotifyWebhook', $NotifyWebhook) }
    $a += @('-NotifyChannel', $NotifyChannel)
    return $a
}

# runnable なタスクを RUNNABLE 順で列挙 (DryRun/プレビュー用、queue を変更しない)
function Get-RunnablePreview($queue, $now) {
    $out = @()
    foreach ($status in @('limit-paused', 'queued')) {
        foreach ($t in $queue.tasks) {
            if ($t.status -ne $status) { continue }
            if ($status -eq 'limit-paused' -and $t.resume_at -and ([datetime]$t.resume_at) -gt $now) { continue }
            $out += $t
        }
    }
    return $out
}

# --- One drain pass: pick runnable tasks and run them through loop-run.ps1 ---
function Invoke-DrainOnce {
    $q = Get-LoopQueue -Path $QueueFile
    if ($ArchiveOnStart) {
        $moved = Move-FinishedTasks -Queue $q -ArchivePath $script:ArchivePath
        if ($moved -gt 0) { Save-LoopQueue -Queue $q -Path $QueueFile; Write-Host "archived $moved finished task(s)" }
    }

    if ($DryRun) {
        $preview = @(Get-RunnablePreview $q (Get-Date))
        Write-Host "=== DRY RUN: $($preview.Count) runnable task(s) (queue not modified) ===" -ForegroundColor Cyan
        foreach ($t in $preview) {
            $cfg = Read-LoopConfig $t.task_dir
            if (-not $cfg) { Write-Host "  [$($t.id)] SKIP: loop.json not found in $($t.task_dir)" -ForegroundColor Yellow; continue }
            $trust = if ($AssumeTrusted) { "assumed" } elseif (Test-WorkspaceTrust $t.task_dir) { "trusted" } else { "UNTRUSTED->needs-human" }
            $argLine = (Build-LoopRunArgs $t $cfg) -join ' '
            Write-Host "  [$($t.id)] status=$($t.status) trust=$trust"
            Write-Host "    would run: powershell $argLine" -ForegroundColor DarkGray
        }
        return
    }

    $processed = 0
    while ($true) {
        if (-not (Test-CanStart -Queue $q -MaxConcurrent $MaxConcurrent)) { break }
        if ($MaxTasksPerRun -gt 0 -and $processed -ge $MaxTasksPerRun) { Write-Host "MaxTasksPerRun=$MaxTasksPerRun reached"; break }
        # rank8: cross-run budget gate (stop launching new tasks once a cap is hit)
        if (($DailyUsdCap -gt 0 -or $MonthlyUsdCap -gt 0) -and (Get-Command Assert-BudgetAvailable -ErrorAction SilentlyContinue)) {
            $b = Assert-BudgetAvailable -DailyCapUsd $DailyUsdCap -MonthlyCapUsd $MonthlyUsdCap
            if (-not $b.Ok) {
                Write-Host "budget gate: $($b.Reason) -> stop draining" -ForegroundColor Yellow
                Send-DispatchNotify 'budget' "dispatch paused: budget cap" $b.Reason
                break
            }
        }
        $task = Get-NextPendingTask -Queue $q -Now (Get-Date)
        if (-not $task) { break }

        $cfg = Read-LoopConfig $task.task_dir
        if (-not $cfg -or -not $cfg.prompt -or -not $cfg.verify_command) {
            Set-TaskStatus -Queue $q -Id $task.id -Status 'needs-human' -Detail 'loop.json missing or lacks prompt/verify_command' | Out-Null
            Save-LoopQueue -Queue $q -Path $QueueFile
            Send-DispatchNotify 'needs-human' "dispatch: $($task.id) needs setup" "loop.json missing or invalid in $($task.task_dir)"
            continue
        }
        if (-not $AssumeTrusted -and -not (Test-WorkspaceTrust $task.task_dir)) {
            Set-TaskStatus -Queue $q -Id $task.id -Status 'needs-human' -Detail 'workspace not trusted (open it once interactively to accept trust)' | Out-Null
            Save-LoopQueue -Queue $q -Path $QueueFile
            Send-DispatchNotify 'needs-human' "dispatch: $($task.id) not trusted" "WorkDir 未 trust。一度対話で開いて承認してください: $($task.task_dir)"
            continue
        }

        Set-TaskStatus -Queue $q -Id $task.id -Status 'looping' | Out-Null
        Save-LoopQueue -Queue $q -Path $QueueFile
        Write-Host "=== dispatch -> loop-run [$($task.id)] $($task.task_dir) ===" -ForegroundColor Cyan

        $argList = Build-LoopRunArgs $task $cfg
        & powershell @argList
        $code = $LASTEXITCODE

        $newStatus = Update-StatusByExit -Queue $q -Id $task.id -ExitCode $code -MaxRetries $MaxRetries -ResumeAfterMinutes $ResumeAfterMinutes
        Save-LoopQueue -Queue $q -Path $QueueFile
        Write-Host "  [$($task.id)] loop-run exit=$code -> status=$newStatus"
        $processed++
    }
    Write-Host "drain done: processed $processed task(s)"
}

# --- entry points ---
if ($Enqueue) {
    if (-not (Test-Path $Enqueue)) { throw "Enqueue path not found: $Enqueue" }
    $dir = (Resolve-Path $Enqueue).Path
    $id = Split-Path $dir -Leaf
    $q = Get-LoopQueue -Path $QueueFile
    $added = Add-LoopTask -Queue $q -Id $id -TaskDir $dir
    Save-LoopQueue -Queue $q -Path $QueueFile
    Write-Host $(if ($added) { "enqueued '$id' -> $QueueFile" } else { "'$id' already in queue (idempotent)" })
    return
}

if ($List) {
    $q = Get-LoopQueue -Path $QueueFile
    if ($q.tasks.Count -eq 0) { Write-Host "(queue empty: $QueueFile)"; return }
    $q.tasks | ForEach-Object {
        "{0,-28} {1,-13} retries={2} {3}" -f $_.id, $_.status, $_.retries, $_.detail
    }
    return
}

if ($Watch) {
    Write-Host "watching queue every $IntervalSeconds s (Ctrl+C to stop): $QueueFile"
    while ($true) {
        Invoke-DrainOnce
        Start-Sleep -Seconds $IntervalSeconds
    }
}
else {
    Invoke-DrainOnce
}
