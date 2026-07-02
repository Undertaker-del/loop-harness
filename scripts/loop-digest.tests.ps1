# loop-digest.tests.ps1 - v4 comprehension-debt digest のユニットテスト (PS5.1 自前ハーネス)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'loop-digest.ps1')   # dot-source: main body は InvocationName='.' でスキップ

$script:fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}

$now = [datetime]'2026-06-27T12:00:00'
function Ts([string]$d) { ([datetime]$d).ToString('o') }

# --- サンプル run 台帳 (green2 / budget1 / needs-human1 が窓内、green1 が窓外)
$runs = Join-Path ([IO.Path]::GetTempPath()) ("digest_runs_" + (Get-Random) + ".jsonl")
$lines = @(
  (@{ timestamp=(Ts '2026-06-26T09:00:00'); workdir='C:\t\alpha'; verify_command='pytest'; result='green'; reason='ok'; iterations=2; diff_stat='3 files changed, 12 insertions' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-25T09:00:00'); workdir='C:\t\beta';  verify_command='pytest'; result='green'; reason='ok'; iterations=1; diff_stat='1 file changed, 4 insertions' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-24T09:00:00'); workdir='C:\t\gamma'; verify_command='pytest'; result='budget'; reason='exhausted'; iterations=5; diff_stat='' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-23T09:00:00'); workdir='C:\t\delta'; verify_command='pytest'; result='needs-human'; reason='spec ambiguous'; iterations=2; diff_stat='2 files changed' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-10T09:00:00'); workdir='C:\t\old';   verify_command='pytest'; result='green'; reason='ok'; iterations=1; diff_stat='9 files changed' } | ConvertTo-Json -Compress)
)
[IO.File]::WriteAllText($runs, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))

# --- サンプル budget 台帳 (窓内 0.50+0.30+0.40+0.20=1.40、窓外 2.00 は除外)
$bud = Join-Path ([IO.Path]::GetTempPath()) ("digest_bud_" + (Get-Random) + ".jsonl")
$bl = @(
  (@{ timestamp=(Ts '2026-06-26T09:00:00'); usd=0.50; tokens=0; session='alpha' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-25T09:00:00'); usd=0.30; tokens=0; session='beta' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-24T09:00:00'); usd=0.40; tokens=0; session='gamma' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-23T09:00:00'); usd=0.20; tokens=0; session='delta' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-01T09:00:00'); usd=2.00; tokens=0; session='old' } | ConvertTo-Json -Compress)
)
[IO.File]::WriteAllText($bud, (($bl -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))

# --- 古い settings (40日前) で再監査警告
$settings = Join-Path ([IO.Path]::GetTempPath()) ("digest_settings_" + (Get-Random) + ".json")
'{ "permissions": {} }' | Out-File $settings -Encoding utf8
(Get-Item $settings).LastWriteTime = $now.AddDays(-40)

$d = Get-LoopDigestData -LedgerPath $runs -BudgetLedgerPath $bud -SettingsFile $settings -Now $now -Since 7 -ReauditDays 30

# --- AC3: 集計
Assert ($d.Total -eq 4) "total in window = 4 (excludes out-of-window run)"
Assert ($d.Green -eq 2) "green = 2"
Assert ($d.Budget -eq 1) "budget = 1"
Assert ($d.NeedsHuman -eq 1) "needs-human = 1"
Assert ([math]::Abs($d.AcceptedRate - 0.5) -lt 1e-9) "accepted-change rate = 0.50"
Assert ([math]::Abs($d.TotalUsd - 1.40) -lt 1e-9) "window USD = 1.40 (excludes out-of-window)"
Assert ([math]::Abs($d.CostPerAccepted - 0.70) -lt 1e-9) "cost per accepted change = 0.70"
Assert ($d.NeedsHumanItems.Count -eq 1 -and $d.NeedsHumanItems[0].Reason -match 'ambiguous') "needs-human item surfaced with reason"
Assert ($d.RecentGreen.Count -eq 2 -and ($d.RecentGreen | Where-Object { $_.DiffStat -match 'changed' }).Count -eq 2) "recent green diffstats surfaced for spot-check"

# --- AC4: 再監査警告
Assert ($d.ReauditWarn -and $d.SettingsAgeDays -ge 40) "stale loop-settings -> re-audit warning"

# --- below-50% フラグ (rate=0.5 は厳密に下回らない)
Assert (-not $d.BelowHalf) "rate=0.50 is not flagged as below-half"

# --- accepted=0 のとき cost-per-accepted は null (ゼロ除算しない)
$runs0 = Join-Path ([IO.Path]::GetTempPath()) ("digest_runs0_" + (Get-Random) + ".jsonl")
$l0 = @(
  (@{ timestamp=(Ts '2026-06-26T09:00:00'); workdir='C:\t\x'; result='budget'; reason='exhausted'; diff_stat='' } | ConvertTo-Json -Compress),
  (@{ timestamp=(Ts '2026-06-25T09:00:00'); workdir='C:\t\y'; result='needs-human'; reason='x'; diff_stat='' } | ConvertTo-Json -Compress)
)
[IO.File]::WriteAllText($runs0, (($l0 -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
$d0 = Get-LoopDigestData -LedgerPath $runs0 -BudgetLedgerPath $bud -SettingsFile $settings -Now $now -Since 7
Assert ($null -eq $d0.CostPerAccepted) "accepted=0 -> cost-per-accepted is null (no div-by-zero)"
Assert ($d0.BelowHalf) "0% accepted -> below-half flagged"

# --- フォーマッタが主要指標を含む markdown を返す
$md = Format-LoopDigest $d
Assert ($md -match 'accepted' -and $md -match '0.70' -and $md -match 'ambiguous') "markdown digest includes metrics + escalation"

# --- 空台帳でも落ちない
$empty = Join-Path ([IO.Path]::GetTempPath()) ("digest_empty_" + (Get-Random) + ".jsonl")
'' | Out-File $empty -Encoding utf8
$de = Get-LoopDigestData -LedgerPath $empty -BudgetLedgerPath $empty -SettingsFile $settings -Now $now -Since 7
Assert ($de.Total -eq 0 -and $de.AcceptedRate -eq 0) "empty ledger -> zeros, no throw"

Write-Host ("RESULT: {0} failure(s)" -f $script:fail) -ForegroundColor Cyan
exit $script:fail
