# budget-ledger.tests.ps1 - rank8 コスト会計のユニットテスト (PS5.1 自前ハーネス)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'budget-ledger.ps1')

$script:fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("bl_" + (Get-Random) + ".jsonl")
$now = [datetime]'2026-06-17T12:00:00'

# --- Read-ClaudeJsonResult: parses result + cost
$jf = Join-Path ([IO.Path]::GetTempPath()) ("cj_" + (Get-Random) + ".json")
'{ "result": "done. NEEDS-HUMAN: check X", "total_cost_usd": 0.42, "session_id": "s1" }' | Out-File $jf -Encoding utf8
$r = Read-ClaudeJsonResult $jf
Assert ($r.Ok -and [math]::Abs($r.CostUsd - 0.42) -lt 1e-9) 'json: cost 0.42 parsed'
Assert ($r.Result -match 'NEEDS-HUMAN') 'json: result text extracted (signal still scannable)'
# non-json file -> raw as result, Ok false
$tf = Join-Path ([IO.Path]::GetTempPath()) ("cj_" + (Get-Random) + ".txt")
'plain text output' | Out-File $tf -Encoding utf8
$r2 = Read-ClaudeJsonResult $tf
Assert ((-not $r2.Ok) -and $r2.Result -match 'plain text') 'non-json: raw kept as result'

# --- Add/Get day & month scope
Add-BudgetEntry -Usd 1.50 -LedgerPath $tmp -Now $now
Add-BudgetEntry -Usd 2.00 -LedgerPath $tmp -Now $now
Add-BudgetEntry -Usd 5.00 -LedgerPath $tmp -Now ([datetime]'2026-05-20T09:00:00')  # 別月
$day = Get-BudgetSpent -Scope day -LedgerPath $tmp -Now $now
$month = Get-BudgetSpent -Scope month -LedgerPath $tmp -Now $now
Assert ([math]::Abs($day - 3.50) -lt 1e-9) 'day spent = 3.50 (excludes other month)'
Assert ([math]::Abs($month - 3.50) -lt 1e-9) 'month spent = 3.50 (June only, excludes May 5.00)'

# --- Assert-BudgetAvailable caps
$a1 = Assert-BudgetAvailable -DailyCapUsd 10 -LedgerPath $tmp -Now $now
Assert ($a1.Ok) 'under daily cap -> Ok'
$a2 = Assert-BudgetAvailable -DailyCapUsd 3 -LedgerPath $tmp -Now $now
Assert ((-not $a2.Ok) -and $a2.Reason -match 'daily cap') 'over daily cap -> blocked'
$a3 = Assert-BudgetAvailable -MonthlyCapUsd 3 -LedgerPath $tmp -Now $now
Assert ((-not $a3.Ok) -and $a3.Reason -match 'monthly cap') 'over monthly cap -> blocked'
$a4 = Assert-BudgetAvailable -LedgerPath $tmp -Now $now
Assert ($a4.Ok) 'no caps (0) -> always Ok'

Write-Host ("RESULT: {0} failure(s)" -f $script:fail) -ForegroundColor Cyan
exit $script:fail
