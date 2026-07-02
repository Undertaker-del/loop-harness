# loop-digest.ps1 - 非同期バッチレビュー digest (loop engineering v4)
# PowerShell 5.1 互換。
#
# Why (記事 step11 + step13): 無人ループは loop-runs.jsonl に成果を溜めるが、人間がそれを読む導線が
# 無いと comprehension debt (ループが出荷したコードと人間の理解の乖離) が複利で増える。本スクリプトは
# 台帳を 1 コマンドで非同期レビュー可能な digest に変換し、記事が「唯一重要」と呼ぶ指標
# **cost per accepted change** と **accepted-change rate** を算出する (< 50% は赤字サイン)。
# 併せて step14d: loop-settings.json を最後に監査してから N 日超なら scope-creep 再監査を促す。
#
# 使い方:
#   powershell -File ~\.claude\scripts\loop-digest.ps1 -Since 7
#   powershell -File ~\.claude\scripts\loop-digest.ps1 -Since 1 -NotifyWebhook <url>   # 毎朝 push
#   powershell -File ~\.claude\scripts\loop-digest.ps1 -Json                            # 機械可読
#
# 出典: Run Claude Code programmatically (--output-format json の total_cost_usd) —
#   https://code.claude.com/docs/en/headless
#   "cost per accepted change" / "accepted-change rate < 50% は損" はループ工学記事の指標 (公式 docs 未掲載)。

param(
    [int]$Since = 7,
    [string]$LedgerPath = "$env:USERPROFILE\.claude\loop-runs.jsonl",
    [string]$BudgetLedgerPath = "$env:USERPROFILE\.claude\state\budget-ledger.jsonl",
    [string]$SettingsFile = "$env:USERPROFILE\.claude\loop-settings.json",
    [int]$ReauditDays = 30,
    [switch]$Json,
    [string]$NotifyWebhook = "",
    [string]$NotifyChannel = "review"
)

# 台帳行 (JSONL) を窓 (cutoff 以降) で読み、パース済みレコード配列を返す。
function Read-LedgerWindow([string]$path, [datetime]$cutoff) {
    $recs = @()
    if (-not (Test-Path $path)) { return $recs }
    foreach ($line in (Get-Content $path)) {
        if (-not $line -or -not $line.Trim()) { continue }
        try { $r = $line | ConvertFrom-Json } catch { continue }
        if (-not $r.timestamp) { continue }
        try { $t = [datetime]$r.timestamp } catch { continue }
        if ($t -ge $cutoff) { $recs += $r }
    }
    return $recs
}

# budget 台帳の窓内 USD 合計。
function Get-WindowUsd([string]$path, [datetime]$cutoff) {
    $sum = 0.0
    if (-not (Test-Path $path)) { return $sum }
    foreach ($line in (Get-Content $path)) {
        if (-not $line -or -not $line.Trim()) { continue }
        try { $r = $line | ConvertFrom-Json } catch { continue }
        if (-not $r.timestamp) { continue }
        try { $t = [datetime]$r.timestamp } catch { continue }
        if ($t -ge $cutoff) { $sum += [double]$r.usd }
    }
    return $sum
}

function Get-LoopDigestData {
    param(
        [string]$LedgerPath,
        [string]$BudgetLedgerPath,
        [string]$SettingsFile,
        [datetime]$Now = (Get-Date),
        [int]$Since = 7,
        [int]$ReauditDays = 30
    )
    $cutoff = $Now.AddDays(-$Since)
    $recs = @(Read-LedgerWindow $LedgerPath $cutoff)

    $green = @($recs | Where-Object { $_.result -eq 'green' })
    $budget = @($recs | Where-Object { $_.result -eq 'budget' })
    $needsHuman = @($recs | Where-Object { $_.result -eq 'needs-human' })
    $limitPaused = @($recs | Where-Object { $_.result -eq 'limit-paused' })
    $withDiff = @($recs | Where-Object { $_.diff_stat -and $_.diff_stat.ToString().Trim() })

    $total = $recs.Count
    $acceptedRate = if ($total -gt 0) { [double]$green.Count / $total } else { 0.0 }
    $totalUsd = Get-WindowUsd $BudgetLedgerPath $cutoff
    $costPerAccepted = if ($green.Count -gt 0) { $totalUsd / $green.Count } else { $null }

    $needsHumanItems = @($needsHuman | ForEach-Object {
        @{ Leaf = (Split-Path ([string]$_.workdir) -Leaf); Reason = [string]$_.reason; Timestamp = [string]$_.timestamp }
    })
    $recentGreen = @($green | Sort-Object { [datetime]$_.timestamp } -Descending | Select-Object -First 10 | ForEach-Object {
        @{ Leaf = (Split-Path ([string]$_.workdir) -Leaf); DiffStat = [string]$_.diff_stat; Timestamp = [string]$_.timestamp }
    })

    $reauditWarn = $false; $ageDays = 0
    if (Test-Path $SettingsFile) {
        $ageDays = [int]([math]::Floor(($Now - (Get-Item $SettingsFile).LastWriteTime).TotalDays))
        if ($ageDays -ge $ReauditDays) { $reauditWarn = $true }
    }

    return @{
        Since           = $Since
        ReauditDays     = $ReauditDays
        From            = $cutoff
        To              = $Now
        Total           = $total
        Green           = $green.Count
        Budget          = $budget.Count
        NeedsHuman      = $needsHuman.Count
        LimitPaused     = $limitPaused.Count
        RunsWithDiff    = $withDiff.Count
        AcceptedRate    = $acceptedRate
        BelowHalf       = ($total -gt 0 -and $acceptedRate -lt 0.5)
        TotalUsd        = $totalUsd
        CostPerAccepted = $costPerAccepted
        NeedsHumanItems = $needsHumanItems
        RecentGreen     = $recentGreen
        ReauditWarn     = $reauditWarn
        SettingsAgeDays = $ageDays
    }
}

function Format-LoopDigest($d) {
    $rate = [math]::Round($d.AcceptedRate * 100, 0)
    $cpa = if ($null -ne $d.CostPerAccepted) { "`$" + ('{0:0.00}' -f $d.CostPerAccepted) } else { "n/a (0 accepted)" }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# Loop digest - last $($d.Since)d  ($($d.From.ToString('MM-dd')) -> $($d.To.ToString('MM-dd')))")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("- runs: $($d.Total)  (green $($d.Green) / budget $($d.Budget) / needs-human $($d.NeedsHuman) / limit-paused $($d.LimitPaused))")
    [void]$sb.AppendLine("- accepted-change rate: ${rate}%  ($($d.Green)/$($d.Total))")
    [void]$sb.AppendLine("- spend: `$$('{0:0.00}' -f $d.TotalUsd)   cost per accepted change: $cpa")
    if ($d.BelowHalf) {
        [void]$sb.AppendLine("- WARNING: accepted-change rate < 50% -> the loop is generating review work, not saving it.")
    }
    if ($d.ReauditWarn) {
        [void]$sb.AppendLine("- WARNING: loop-settings.json last edited $($d.SettingsAgeDays)d ago (>= $($d.ReauditDays)d) -> re-audit permissions for scope creep.")
    }
    [void]$sb.AppendLine("")
    if ($d.NeedsHumanItems.Count -gt 0) {
        [void]$sb.AppendLine("## needs human (escalations - read these first)")
        foreach ($it in $d.NeedsHumanItems) {
            [void]$sb.AppendLine("- $($it.Leaf): $($it.Reason)")
        }
        [void]$sb.AppendLine("")
    }
    if ($d.RecentGreen.Count -gt 0) {
        [void]$sb.AppendLine("## shipped (green - spot-check the diffs)")
        foreach ($it in $d.RecentGreen) {
            $ds = if ($it.DiffStat) { $it.DiffStat } else { "(no diff stat)" }
            [void]$sb.AppendLine("- $($it.Leaf): $ds")
        }
    }
    return $sb.ToString()
}

# --- main (dot-source 時 InvocationName='.' なので実行しない: テストは関数だけを使う) ---
if ($MyInvocation.InvocationName -ne '.') {
    $data = Get-LoopDigestData -LedgerPath $LedgerPath -BudgetLedgerPath $BudgetLedgerPath `
        -SettingsFile $SettingsFile -Now (Get-Date) -Since $Since -ReauditDays $ReauditDays

    if ($Json) {
        $data | ConvertTo-Json -Depth 5
    } else {
        $md = Format-LoopDigest $data
        Write-Output $md
        if ($NotifyWebhook) {
            $notify = Join-Path (Split-Path -Parent $PSCommandPath) "notify-run.ps1"
            if (Test-Path $notify) {
                . $notify
                $status = if ($data.BelowHalf -or $data.NeedsHuman -gt 0) { "needs-human" } else { "green" }
                [void](Send-LoopNotification -Title "loop digest (last $Since d)" -Body $md -Status $status -Channel $NotifyChannel -WebhookUrl $NotifyWebhook)
            }
        }
    }
}
