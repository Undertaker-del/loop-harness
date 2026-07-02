# redact-secrets.tests.ps1 - secret レダクションのユニットテスト (PS5.1 自前ハーネス)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'redact-secrets.ps1')

$script:fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}

# --- AC1: 既知トークン形がレダクトされる（原文字列が残らない）
$cases = @(
    @{ secret = 'sk-ant-api03-abcDEF1234567890abcDEF1234567890ZZ'; label = 'anthropic key' },
    @{ secret = 'sk-abcDEF1234567890abcDEF1234567890ZZ';           label = 'openai key' },
    @{ secret = 'ghp_ABCdef0123456789ABCdef0123456789abcd';        label = 'github token' },
    @{ secret = 'github_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789ABCD'; label = 'github_pat' },
    @{ secret = 'AKIAIOSFODNN7EXAMPLE';                            label = 'aws access key id' },
    @{ secret = 'AIzaSyD-1234567890abcdefghijklmnopqrstuv';        label = 'google api key' },
    # 実行時連結: リテラルで書くと GitHub push protection がダミーを実トークンと誤検知して push を拒否する
    @{ secret = ('xox' + 'b-123456789012-1234567890123-abcdEFGHijklMNOPqrstUVWX'); label = 'slack token' }
)
foreach ($c in $cases) {
    $txt = "config value is $($c.secret) here"
    $out = Protect-Secret $txt
    Assert ($out -notmatch [regex]::Escape($c.secret)) "redacts $($c.label): original gone"
    Assert ($out -match '\[REDACTED:') "redacts $($c.label): marker present"
}

# JWT
$jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c'
$o = Protect-Secret "token: $jwt"
Assert ($o -notmatch [regex]::Escape($jwt)) 'redacts JWT'

# Bearer header
$o = Protect-Secret 'Authorization: Bearer abcDEF1234567890abcDEF1234567890'
Assert ($o -match 'Bearer \[REDACTED' -and $o -notmatch 'abcDEF1234567890abcDEF1234567890') 'redacts Bearer token, keeps scheme'

# PEM private key block
$pem = "-----BEGIN RSA PRIVATE KEY-----`nMIIBOgIBAAJBAKj34GkxFhD9`n-----END RSA PRIVATE KEY-----"
$o = Protect-Secret $pem
Assert ($o -match '\[REDACTED:private-key\]' -and $o -notmatch 'MIIBOgIBAAJB') 'redacts PEM private key block'

# generic key=value
$o = Protect-Secret 'API_KEY=supersecretvalue123'
Assert ($o -match 'API_KEY' -and $o -notmatch 'supersecretvalue123') 'redacts generic key=value, keeps key name'
$o = Protect-Secret 'password: "hunter2hunter2"'
Assert ($o -notmatch 'hunter2hunter2') 'redacts password assignment'

# --- AC2: 通常テキスト・signal マーカーは破壊されない
$signals = @(
    'NEEDS-HUMAN: spec is ambiguous about the timezone',
    'VERDICT: PASS',
    'VERDICT: FAIL - regression test missing',
    'REVIEW: BLOCK - hardcoded branch for tests',
    'def add(a, b): return a + b',
    'usage limit reached, pausing'
)
foreach ($s in $signals) {
    Assert ((Protect-Secret $s) -eq $s) "preserves signal/text: $($s.Substring(0,[Math]::Min(24,$s.Length)))"
}

# --- 冪等性 & null安全
Assert ((Protect-Secret '') -eq '') 'empty string safe'
Assert ($null -eq (Protect-Secret $null) -or (Protect-Secret $null) -eq '') 'null safe'
$once = Protect-Secret 'key sk-abcDEF1234567890abcDEF1234567890ZZ end'
Assert ((Protect-Secret $once) -eq $once) 'idempotent (redacting twice is stable)'

Write-Host ("RESULT: {0} failure(s)" -f $script:fail) -ForegroundColor Cyan
exit $script:fail
