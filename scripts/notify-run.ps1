# notify-run.ps1 - 汎用 Discord Webhook 通知ヘルパー (loop engineering v3 / human-on-the-loop)
# PowerShell 5.1 互換。dot-source して Send-LoopNotification を呼ぶか、-Title 付きで直接実行する。
#
# 設計方針:
#   - best-effort: 通知失敗でループを落とさない。成功で $true、失敗で $false を返すのみ。
#     (durable な結果は呼び出し側の loop-result.json / loop-runs.jsonl が必ず残す)
#   - UTF-8: Invoke-RestMethod は日本語を化けさせるため HttpClient + 明示 UTF-8 を使う
#     (ユーザー既知の罠。content は ConvertTo-Json が \uXXXX エスケープするので二重に安全)
#   - UA 必須: 既定 UA は Cloudflare に 403 で弾かれる (Night Shift report.py で実証済み)
#
# Webhook URL 解決順:
#   1. -WebhookUrl 明示
#   2. チャンネル別 env: review -> LOOP_WEBHOOK_REVIEW / ops -> LOOP_WEBHOOK_OPS
#   3. Night Shift の env 流用: NIGHT_WEBHOOK_REVIEW / NIGHT_WEBHOOK_NIGHTSHIFT
#   4. フォールバックファイル (KEY=URL 行): -EnvFile か webhooks.env
#
# Discord Execute Webhook: POST <url>, Content-Type application/json, body {"content": "..."} (<=2000字), 204=成功
# 出典: Execute Webhook - https://docs.discord.com/developers/resources/webhook

param(
    [string]$Title = "",
    [string]$Body = "",
    [string]$Status = "info",
    [string]$Channel = "review",
    [string]$WebhookUrl = "",
    [string]$EnvFile = ""
)

function Get-StatusEmoji([string]$status) {
    switch ($status) {
        "green"        { return "OK" }
        "budget"       { return "BUDGET" }
        "needs-human"  { return "NEEDS-HUMAN" }
        "limit-paused" { return "LIMIT" }
        "timeout"      { return "TIMEOUT" }
        default        { return "INFO" }
    }
}

function Get-WebhookFromEnvFile([string]$key, [string]$envFile) {
    if (-not $envFile -or -not (Test-Path $envFile)) { return "" }
    foreach ($line in (Get-Content $envFile)) {
        $t = $line.Trim()
        if ($t -eq "" -or $t.StartsWith("#")) { continue }
        $idx = $t.IndexOf("=")
        if ($idx -lt 1) { continue }
        $k = $t.Substring(0, $idx).Trim()
        if ($k -eq $key) { return $t.Substring($idx + 1).Trim() }
    }
    return ""
}

function Resolve-WebhookUrl {
    param([string]$Channel, [string]$WebhookUrl, [string]$EnvFile)
    if ($WebhookUrl) { return $WebhookUrl }
    $channelEnv = if ($Channel -eq "ops") { "LOOP_WEBHOOK_OPS" } else { "LOOP_WEBHOOK_REVIEW" }
    $nightEnv   = if ($Channel -eq "ops") { "NIGHT_WEBHOOK_NIGHTSHIFT" } else { "NIGHT_WEBHOOK_REVIEW" }
    foreach ($name in @($channelEnv, $nightEnv)) {
        $val = [Environment]::GetEnvironmentVariable($name)
        if ($val) { return $val }
    }
    foreach ($name in @($channelEnv, $nightEnv)) {
        $val = Get-WebhookFromEnvFile $name $EnvFile
        if ($val) { return $val }
    }
    return ""
}

function Split-DiscordChunks([string]$text) {
    # Discord content は 1 メッセージ <=2000 字。改行優先で分割する。
    $limit = 1900  # 安全マージン
    $chunks = @()
    $current = ""
    foreach ($line in ($text -split "`n")) {
        if (($current.Length + $line.Length + 1) -gt $limit) {
            if ($current) { $chunks += $current; $current = "" }
            while ($line.Length -gt $limit) {
                $chunks += $line.Substring(0, $limit)
                $line = $line.Substring($limit)
            }
        }
        if ($current) { $current += "`n" + $line } else { $current = $line }
    }
    if ($current) { $chunks += $current }
    if ($chunks.Count -eq 0) { $chunks = @("(empty)") }
    return $chunks
}

function Send-DiscordChunk {
    param([string]$Url, [string]$Content)
    try { Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue } catch {}
    $client = New-Object System.Net.Http.HttpClient
    try {
        $client.Timeout = [TimeSpan]::FromSeconds(30)
        # 既定 UA だと Cloudflare 403。独自 UA を名乗る (report.py 実証)
        $client.DefaultRequestHeaders.Add("User-Agent", "loop-engineering-notify/1.0")
        $json = (@{ content = $Content } | ConvertTo-Json -Compress)
        $payload = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, "application/json")
        $resp = $client.PostAsync($Url, $payload).Result
        $code = [int]$resp.StatusCode
        return ($code -ge 200 -and $code -lt 300)
    } catch {
        Write-Host "notify-run: POST 失敗 - $($_.Exception.Message)" -ForegroundColor DarkYellow
        return $false
    } finally {
        $client.Dispose()
    }
}

function Send-LoopNotification {
    param(
        [string]$Title,
        [string]$Body = "",
        [string]$Status = "info",
        [string]$Channel = "review",
        [string]$WebhookUrl = "",
        [string]$EnvFile = ""
    )
    $url = Resolve-WebhookUrl -Channel $Channel -WebhookUrl $WebhookUrl -EnvFile $EnvFile
    if (-not $url) {
        Write-Host "notify-run: webhook URL 未設定 (LOOP_WEBHOOK_* / NIGHT_WEBHOOK_* / -WebhookUrl) -> 通知スキップ" -ForegroundColor DarkGray
        return $false
    }
    $tag = Get-StatusEmoji $Status
    $message = "[$tag] $Title"
    if ($Body) { $message += "`n" + $Body }
    $allOk = $true
    foreach ($chunk in (Split-DiscordChunks $message)) {
        if (-not (Send-DiscordChunk -Url $url -Content $chunk)) { $allOk = $false }
    }
    return $allOk
}

# 直接実行 (-Title 付き) のときのみ送信。dot-source 時は関数定義のみ。
if ($Title) {
    $ok = Send-LoopNotification -Title $Title -Body $Body -Status $Status -Channel $Channel -WebhookUrl $WebhookUrl -EnvFile $EnvFile
    if ($ok) { exit 0 } else { exit 1 }
}
