# fleet-run.ps1 - 並列ループ艦隊 (loop engineering v3 / human-on-the-loop, rank9)
# PowerShell 5.1 互換。ゴールを分解した worker 群を git worktree で隔離し、各 worktree で
# loop-run.ps1 (closed loop) を並列実行、全 green を統合ブランチで最終検証する。
# 人間はゴールと分割設計 (plan.json) だけ与え、起動・監視・集約から外れる。
#
# 3 相 (相境界で共有 .git 競合を避ける):
#   SETUP    : git worktree add を直列。各 worktree に loop.json を配置
#   RUN      : 各 worktree で loop-run.ps1 を Start-Process 並列。全 worker は loop-settings 強制 (Web 遮断)
#   AGGREGATE: 全 green なら統合 worktree に worker ブランチを逐次マージ→fleet_verify_command を最終ゲート
#
# Windows のため tmux は使わず Start-Process 並列。worktree はファイル衝突を物理的に防ぐ。
# 失敗時は worktree を保全 (調査用に残す)。予算超過/timeout は Stop-Fleet で全 worker を kill。
#
#   fleet-run.ps1 -PlanFile fleet-plan.json            # 実行
#   fleet-run.ps1 -PlanFile fleet-plan.json -DryRun    # 計画のみ (worktree を作らない)
#
# plan.json:
# { "repo_root":"C:\\repo", "base_branch":"main", "fleet_verify_command":"uv run pytest -q",
#   "worktree_root":"", "workers":[ {"name":"auth","prompt":"...","verify_command":"...","max_iterations":5} ] }

param(
    [Parameter(Mandatory)][string]$PlanFile,
    [string]$SettingsFile = "$env:USERPROFILE\.claude\loop-settings.json",
    [string]$NotifyWebhook = "",
    [string]$NotifyChannel = "review",
    [int]$TimeoutMinutes = 120,
    [double]$MaxRunUsd = 0,
    [double]$DailyUsdCap = 0,
    [double]$MonthlyUsdCap = 0,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$script:ScriptDir = Split-Path -Parent $PSCommandPath
$script:LoopRun = Join-Path $script:ScriptDir "loop-run.ps1"
$script:NotifyScript = Join-Path $script:ScriptDir "notify-run.ps1"
$script:BudgetLib = Join-Path $script:ScriptDir "lib\budget-ledger.ps1"
$script:RegressionsFile = "$env:USERPROFILE\.claude\state\fleet-regressions.md"
if (Test-Path $script:BudgetLib) { . $script:BudgetLib }

if (-not (Test-Path $PlanFile)) { throw "PlanFile not found: $PlanFile" }
if (-not (Test-Path $SettingsFile)) { throw "Settings profile not found: $SettingsFile" }
if (-not (Test-Path $script:LoopRun)) { throw "loop-run.ps1 not found: $script:LoopRun" }
$plan = Get-Content $PlanFile -Raw | ConvertFrom-Json
$repoRoot = [string]$plan.repo_root
if (-not $repoRoot -or -not (Test-Path $repoRoot)) { throw "plan.repo_root not found: $repoRoot" }
$baseBranch = if ($plan.base_branch) { [string]$plan.base_branch } else { "main" }
$worktreeRoot = if ($plan.worktree_root) { [string]$plan.worktree_root } else { Join-Path $repoRoot ".fleet" }
$workers = @($plan.workers)
if ($workers.Count -eq 0) { throw "plan.workers is empty" }

function Notify([string]$status, [string]$title, [string]$body) {
    try {
        if (-not (Test-Path $script:NotifyScript)) { return }
        . $script:NotifyScript
        [void](Send-LoopNotification -Title $title -Body $body -Status $status -Channel $NotifyChannel -WebhookUrl $NotifyWebhook)
    } catch { Write-Host "fleet notify failed: $($_.Exception.Message)" -ForegroundColor DarkYellow }
}

function Invoke-Git([string[]]$gitArgs) {
    $out = & git @gitArgs 2>&1
    return @{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
}

function Get-WorkerBranch($name) { "loop/fleet-$name" }
function Get-WorkerWorktree($name) { Join-Path $worktreeRoot $name }

function Build-WorkerArgs($worker, $wt) {
    # loop-settings を**強制** (-SettingsFile をハードコード) — 全 worker が同一安全境界で走る
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:LoopRun,
        '-WorkDir', $wt,
        '-Prompt', [string]$worker.prompt,
        '-VerifyCommand', [string]$worker.verify_command,
        '-SettingsFile', $SettingsFile)
    if ($worker.max_iterations) { $a += @('-MaxIterations', [string]$worker.max_iterations) }
    if ($worker.model)          { $a += @('-Model', [string]$worker.model) }
    if ($worker.use_goal)       { $a += '-UseGoal' }
    if ($worker.rubric) {
        $rp = [string]$worker.rubric
        if (-not [IO.Path]::IsPathRooted($rp)) { $rp = Join-Path $wt $rp }
        $a += @('-RubricFile', $rp)
    }
    if ($MaxRunUsd -gt 0) { $a += @('-MaxRunUsd', [string]$MaxRunUsd) }
    if ($NotifyWebhook)   { $a += @('-NotifyWebhook', $NotifyWebhook) }
    $a += @('-NotifyChannel', $NotifyChannel)
    return $a
}

# --- DRY RUN: print the plan without touching git/worktrees
if ($DryRun) {
    Write-Host "=== FLEET DRY RUN: $($workers.Count) worker(s), repo=$repoRoot base=$baseBranch ===" -ForegroundColor Cyan
    foreach ($w in $workers) {
        $wt = Get-WorkerWorktree $w.name
        Write-Host "  [$($w.name)] branch=$(Get-WorkerBranch $w.name) worktree=$wt"
        Write-Host "    would: git -C $repoRoot worktree add -b $(Get-WorkerBranch $w.name) $wt $baseBranch" -ForegroundColor DarkGray
        Write-Host "    would: powershell $((Build-WorkerArgs $w $wt) -join ' ')" -ForegroundColor DarkGray
    }
    Write-Host "  AGGREGATE: merge all green branches into loop/fleet-integration, then fleet verify:"
    Write-Host "    $($plan.fleet_verify_command)" -ForegroundColor DarkGray
    return
}

# --- budget gate (cross-run cap)
if (($DailyUsdCap -gt 0 -or $MonthlyUsdCap -gt 0) -and (Get-Command Assert-BudgetAvailable -ErrorAction SilentlyContinue)) {
    $b = Assert-BudgetAvailable -DailyCapUsd $DailyUsdCap -MonthlyCapUsd $MonthlyUsdCap
    if (-not $b.Ok) {
        Write-Host "FLEET ABORT: budget gate - $($b.Reason)" -ForegroundColor Red
        Notify 'budget' "fleet aborted: budget cap" $b.Reason
        exit 1
    }
}

# --- SETUP (serial): create one isolated worktree per worker
if (-not (Test-Path $worktreeRoot)) { New-Item -ItemType Directory -Path $worktreeRoot -Force | Out-Null }
$running = @()
foreach ($w in $workers) {
    $br = Get-WorkerBranch $w.name
    $wt = Get-WorkerWorktree $w.name
    if (Test-Path $wt) { Write-Host "worktree exists, reusing: $wt" -ForegroundColor Yellow }
    else {
        $g = Invoke-Git @('-C', $repoRoot, 'worktree', 'add', '-b', $br, $wt, $baseBranch)
        if ($g.ExitCode -ne 0) { throw "git worktree add failed for $($w.name): $($g.Output)" }
    }
    # 宣言を worktree にも残す (再現性)
    $loopDecl = [ordered]@{ prompt = $w.prompt; verify_command = $w.verify_command; max_iterations = $w.max_iterations }
    [IO.File]::WriteAllText((Join-Path $wt "loop.json"), ($loopDecl | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    $running += [pscustomobject]@{ name = $w.name; worker = $w; wt = $wt; branch = $br; proc = $null }
}

# --- RUN (parallel): each worktree runs loop-run.ps1 (closed loop, loop-settings enforced)
function Stop-Fleet([string]$why) {
    Write-Host "STOP-FLEET: $why -> killing running workers (worktrees preserved)" -ForegroundColor Red
    foreach ($r in $running) {
        if ($r.proc -and -not $r.proc.HasExited) { try { $r.proc.Kill() } catch {} }
    }
    Notify 'timeout' "fleet stopped: $why" "running workers killed; worktrees preserved for investigation under $worktreeRoot"
}

foreach ($r in $running) {
    $argList = Build-WorkerArgs $r.worker $r.wt
    $outFile = Join-Path $r.wt "fleet-worker.out.txt"
    $r.proc = Start-Process -FilePath "powershell" -ArgumentList $argList -PassThru -NoNewWindow -RedirectStandardOutput $outFile
    Write-Host "RUN [$($r.name)] pid=$($r.proc.Id) worktree=$($r.wt)" -ForegroundColor Cyan
}

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while ($true) {
    $alive = @($running | Where-Object { $_.proc -and -not $_.proc.HasExited })
    if ($alive.Count -eq 0) { break }
    if ((Get-Date) -gt $deadline) { Stop-Fleet "fleet timeout ${TimeoutMinutes}m"; break }
    Start-Sleep -Seconds 5
}

# collect each worker's status from its loop-result.json
foreach ($r in $running) {
    $rj = Join-Path $r.wt "loop-result.json"
    $status = "unknown"
    if (Test-Path $rj) { try { $status = (Get-Content $rj -Raw | ConvertFrom-Json).status } catch {} }
    $r | Add-Member -NotePropertyName status -NotePropertyValue $status -Force
    Write-Host "  worker [$($r.name)] status=$status"
}

# --- AGGREGATE (serial)
$greens = @($running | Where-Object { $_.status -eq 'green' })
$notGreen = @($running | Where-Object { $_.status -ne 'green' })
if ($notGreen.Count -gt 0) {
    $summary = ($notGreen | ForEach-Object { "$($_.name)=$($_.status)" }) -join ', '
    Write-Host "FLEET NOT GREEN: $summary" -ForegroundColor Red
    # 失敗パターンを次回 rubric 用に記録
    $dir = Split-Path -Parent $script:RegressionsFile
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::AppendAllText($script:RegressionsFile, "## $(Get-Date -Format 'o') $PlanFile`n- not green: $summary`n`n", (New-Object System.Text.UTF8Encoding($false)))
    Notify 'needs-human' "fleet not green" "non-green workers: $summary (worktrees preserved under $worktreeRoot)"
    exit 2
}

Write-Host "all $($greens.Count) worker(s) green -> integration merge + fleet verify" -ForegroundColor Green
$intBranch = "loop/fleet-integration"
$intWt = Join-Path $worktreeRoot "_integration"
if (Test-Path $intWt) { Invoke-Git @('-C', $repoRoot, 'worktree', 'remove', '--force', $intWt) | Out-Null }
$g = Invoke-Git @('-C', $repoRoot, 'worktree', 'add', '-b', $intBranch, $intWt, $baseBranch)
if ($g.ExitCode -ne 0) {
    # 統合ブランチが残存している場合の保険
    Invoke-Git @('-C', $repoRoot, 'branch', '-D', $intBranch) | Out-Null
    $g = Invoke-Git @('-C', $repoRoot, 'worktree', 'add', '-b', $intBranch, $intWt, $baseBranch)
    if ($g.ExitCode -ne 0) { throw "integration worktree add failed: $($g.Output)" }
}
foreach ($r in $greens) {
    $m = Invoke-Git @('-C', $intWt, 'merge', '--no-edit', $r.branch)
    if ($m.ExitCode -ne 0) {
        Invoke-Git @('-C', $intWt, 'merge', '--abort') | Out-Null
        Write-Host "FLEET MERGE CONFLICT on $($r.name) -> needs-human" -ForegroundColor Red
        Notify 'needs-human' "fleet merge conflict" "branch $($r.branch) conflicts on integration. 人手で解消してください。"
        exit 2
    }
}
# fleet verify (最終ゲート): 統合 worktree で plan.fleet_verify_command を実行
$fleetVerify = [string]$plan.fleet_verify_command
if ($fleetVerify) {
    Push-Location $intWt
    try { $vout = cmd /c "$fleetVerify 2>&1"; $vcode = $LASTEXITCODE } finally { Pop-Location }
    if ($vcode -eq 0) {
        Write-Host "FLEET GREEN: all workers merged and fleet verify passed." -ForegroundColor Green
        Notify 'green' "FLEET GREEN" "all $($greens.Count) workers merged into $intBranch; fleet verify passed."
        exit 0
    } else {
        Write-Host "FLEET RED: integration fleet verify failed (workers individually green)." -ForegroundColor Red
        Notify 'needs-human' "fleet red on integration" "workers green individually but fleet verify failed. integration worktree: $intWt"
        exit 2
    }
}
Write-Host "FLEET GREEN: all workers green (no fleet_verify_command set)." -ForegroundColor Green
Notify 'green' "FLEET GREEN" "all $($greens.Count) workers green; no aggregate verify configured."
exit 0
