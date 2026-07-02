# loop-progress.tests.ps1 - no-progress (spinning) 検出のユニットテスト (PS5.1 自前ハーネス)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'loop-progress.ps1')

$script:fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}

# --- Get-TextHash: 決定論・差分検出・null安全
$hA = Get-TextHash "diff A"
$hA2 = Get-TextHash "diff A"
$hB = Get-TextHash "diff B"
Assert ($hA -eq $hA2) "hash deterministic for same text"
Assert ($hA -ne $hB) "hash differs for different text"
Assert ((Get-TextHash "") -eq (Get-TextHash $null)) "null treated as empty"

# --- Update-StallState: limit<=0 で無効
$s = Update-StallState "x" "x" 5 0
Assert (-not $s.Stalled) "limit<=0 disables detection"

# --- 初回 (prev 空) はカウントしない
$s = Update-StallState "" $hA 0 2
Assert ($s.StallCount -eq 0 -and -not $s.Stalled) "empty prev -> no count, not stalled"

# --- 同一ハッシュ連続でカウント増、limit で stalled
$s1 = Update-StallState $hA $hA 0 2
Assert ($s1.StallCount -eq 1 -and -not $s1.Stalled) "1st repeat -> count 1, not stalled"
$s2 = Update-StallState $hA $hA $s1.StallCount 2
Assert ($s2.StallCount -eq 2 -and $s2.Stalled) "2nd repeat reaches limit -> stalled"

# --- 差分が変われば stall カウントはリセット (空回りでない=前進)
$s3 = Update-StallState $hA $hB $s2.StallCount 2
Assert ($s3.StallCount -eq 0 -and -not $s3.Stalled) "changed diff resets stall count"

# --- limit 1 (1回でも同一なら即 stalled)
$s4 = Update-StallState $hA $hA 0 1
Assert ($s4.Stalled) "limit 1 trips on first repeat"

Write-Host ("RESULT: {0} failure(s)" -f $script:fail) -ForegroundColor Cyan
exit $script:fail
