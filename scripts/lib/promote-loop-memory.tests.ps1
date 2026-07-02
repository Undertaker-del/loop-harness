# promote-loop-memory.tests.ps1 - rank6 横断メモリ昇格のユニットテスト
$ErrorActionPreference = 'Stop'
$promote = Join-Path (Split-Path $PSScriptRoot -Parent) 'promote-loop-memory.ps1'

$script:fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ("pm_" + (Get-Random))
$wd = Join-Path $root 'task'; New-Item -ItemType Directory $wd -Force | Out-Null
$global = Join-Path $root 'global.md'
@"
# Loop Memory (local)
## 一般規則
- [GLOBAL] PS5.1 の .ps1 は CRLF+BOM が必須
- これはローカル固有の規則 (昇格しない)
## 検証済み事実
- [GLOBAL] Discord webhook は UA を名乗らないと 403
"@ | Out-File (Join-Path $wd 'loop-memory.md') -Encoding utf8

# 1回目: 2件昇格
& powershell -NoProfile -File $promote -WorkDir $wd -GlobalPath $global | Out-Null
$g1 = Get-Content $global -Raw
Assert ($g1 -match 'CRLF\+BOM') 'rule A promoted'
Assert ($g1 -match '403') 'rule B promoted'
Assert (-not ($g1 -match 'ローカル固有')) 'non-[GLOBAL] line NOT promoted'

# 2回目 (冪等): 重複しない
& powershell -NoProfile -File $promote -WorkDir $wd -GlobalPath $global | Out-Null
$g2 = Get-Content $global
$countA = @($g2 | Where-Object { $_ -match 'CRLF\+BOM' }).Count
Assert ($countA -eq 1) 'idempotent: rule A appears exactly once after 2 runs'

Write-Host ("RESULT: {0} failure(s)" -f $script:fail) -ForegroundColor Cyan
exit $script:fail
