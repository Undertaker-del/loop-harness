# budget-ledger.ps1 - コスト会計 (loop engineering v3 / human-on-the-loop, rank8)
# PowerShell 5.1 互換。dot-source して使う。MaxIterations はイテレーション数の上限であって
# コスト上限ではない。無人 fleet は 50万〜200万トークン級になりうるため、2 層キャップを持たせる:
#   - 1 ラン上限: loop-run.ps1 が claude -p --output-format json の total_cost_usd を加算し -MaxRunUsd で停止
#   - 横断累積上限: ここの ~/.claude/state/budget-ledger.jsonl に追記し日次/月次キャップで新規起動を拒否
#
# 出典: Run Claude Code programmatically (--output-format json の total_cost_usd / per-model cost) —
#   https://code.claude.com/docs/en/headless

$script:DefaultBudgetLedger = "$env:USERPROFILE\.claude\state\budget-ledger.jsonl"

# claude -p --output-format json の出力をパースし { Result(本文), CostUsd, Ok } を返す。
# JSON でない (text モード等) なら raw を Result に入れ Ok=$false。
function Read-ClaudeJsonResult([string]$file) {
    $res = @{ Result = ""; CostUsd = 0.0; Ok = $false }
    if (-not (Test-Path $file)) { return $res }
    $raw = Get-Content $file -Raw
    if (-not $raw) { return $res }
    try {
        $j = $raw | ConvertFrom-Json
        if ($null -ne $j.result) { $res.Result = [string]$j.result }
        if ($null -ne $j.total_cost_usd) { $res.CostUsd = [double]$j.total_cost_usd }
        $res.Ok = $true
    } catch {
        $res.Result = $raw  # JSON でない -> raw をそのまま本文扱い
    }
    return $res
}

function Add-BudgetEntry {
    param(
        [Parameter(Mandatory)][double]$Usd,
        [int]$Tokens = 0,
        [string]$Session = "",
        [string]$LedgerPath = $script:DefaultBudgetLedger,
        $Now
    )
    $ts = if ($Now) { ([datetime]$Now).ToString('o') } else { (Get-Date).ToString('o') }
    $rec = [pscustomobject]@{ timestamp = $ts; usd = $Usd; tokens = $Tokens; session = $Session }
    $dir = Split-Path -Parent $LedgerPath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::AppendAllText($LedgerPath, ($rec | ConvertTo-Json -Compress) + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Get-BudgetSpent {
    param(
        [ValidateSet('day', 'month')][string]$Scope = 'day',
        [string]$LedgerPath = $script:DefaultBudgetLedger,
        $Now
    )
    if (-not (Test-Path $LedgerPath)) { return 0.0 }
    $nowDt = if ($Now) { [datetime]$Now } else { Get-Date }
    $sum = 0.0
    foreach ($line in (Get-Content $LedgerPath)) {
        if (-not $line.Trim()) { continue }
        try { $r = $line | ConvertFrom-Json } catch { continue }
        $t = [datetime]$r.timestamp
        $inRange = if ($Scope -eq 'day') { $t.Date -eq $nowDt.Date }
                   else { ($t.Year -eq $nowDt.Year) -and ($t.Month -eq $nowDt.Month) }
        if ($inRange) { $sum += [double]$r.usd }
    }
    return $sum
}

# 日次/月次キャップに対し新規起動可能か。Cap=0 は無制限。dispatch/fleet が起動前ゲートに使う。
function Assert-BudgetAvailable {
    param(
        [double]$DailyCapUsd = 0,
        [double]$MonthlyCapUsd = 0,
        [string]$LedgerPath = $script:DefaultBudgetLedger,
        $Now
    )
    $day = Get-BudgetSpent -Scope day -LedgerPath $LedgerPath -Now $Now
    $month = Get-BudgetSpent -Scope month -LedgerPath $LedgerPath -Now $Now
    $ok = $true; $reason = ""
    if ($DailyCapUsd -gt 0 -and $day -ge $DailyCapUsd) {
        $ok = $false; $reason = "daily cap $DailyCapUsd USD reached (spent $([math]::Round($day,2)))"
    } elseif ($MonthlyCapUsd -gt 0 -and $month -ge $MonthlyCapUsd) {
        $ok = $false; $reason = "monthly cap $MonthlyCapUsd USD reached (spent $([math]::Round($month,2)))"
    }
    return @{ Ok = $ok; DaySpent = $day; MonthSpent = $month; Reason = $reason }
}
