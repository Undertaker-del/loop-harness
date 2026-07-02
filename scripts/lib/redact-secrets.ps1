# redact-secrets.ps1 - ログ/出力からの秘密情報レダクション (loop engineering v4)
# PowerShell 5.1 互換。dot-source して Protect-Secret を使う。
#
# Why: 無人ループは worker の生出力 (loop-iter*.out.txt) と verify 出力の tail (loop-log.md) を
# durable に永続化する。worker や test が env/トークンを echo すると、監視されないログに平文の
# 秘密情報が残り、unattended attack surface になる (記事 step14 "Credentials in logs")。
# 出荷ロジックには触れず、ログ書き込み境界で既知のトークン形だけを [REDACTED:<type>] に置換する。
#
# 設計:
#   - 高確度の prefix 付きトークンを先に、汎用 key=value を最後に処理 (誤検出を抑える)
#   - signal マーカー (NEEDS-HUMAN: / VERDICT: / REVIEW: / usage limit) や通常コードは温存する
#     (これらは秘密パターンに一致しないため、置換しても壊れない)
#   - 冪等: 既に [REDACTED:...] を含む文字列を再処理しても安定
#
# 出典: 秘密情報の形は各ベンダーの公開仕様に基づく一般的な prefix。特定 docs に依らない一般知識のため
#       出典なし (捏造回避のため明記)。

# 順序付きの (正規表現, 置換) ルール。先頭ほど高確度。
$script:SecretRules = @(
    # PEM 秘密鍵ブロック全体
    @{ Pattern = '(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----'; Replace = '[REDACTED:private-key]' },
    # Bearer スキームは温存し、トークン本体のみ置換
    @{ Pattern = '(?i)(Bearer\s+)[A-Za-z0-9._\-]{16,}'; Replace = '$1[REDACTED:token]' },
    # JWT (3 セグメント)
    @{ Pattern = 'eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}'; Replace = '[REDACTED:jwt]' },
    # Anthropic / OpenAI (sk-ant- を先に、汎用 sk- を後に)
    @{ Pattern = 'sk-ant-[A-Za-z0-9_\-]{16,}'; Replace = '[REDACTED:anthropic-key]' },
    @{ Pattern = 'sk-[A-Za-z0-9_\-]{24,}'; Replace = '[REDACTED:openai-key]' },
    # GitHub
    @{ Pattern = 'github_pat_[A-Za-z0-9_]{40,}'; Replace = '[REDACTED:github-pat]' },
    @{ Pattern = 'gh[pousr]_[A-Za-z0-9]{30,}'; Replace = '[REDACTED:github-token]' },
    # Slack
    @{ Pattern = 'xox[baprs]-[A-Za-z0-9\-]{10,}'; Replace = '[REDACTED:slack-token]' },
    # Google API key
    @{ Pattern = 'AIza[0-9A-Za-z_\-]{35}'; Replace = '[REDACTED:google-key]' },
    # AWS access key id
    @{ Pattern = 'AKIA[0-9A-Z]{16}'; Replace = '[REDACTED:aws-key]' },
    # 汎用 key=value / key: value (キー名は温存し値だけ置換)。最後に処理して誤検出を抑える。
    @{ Pattern = '(?i)((?:api[_\-]?key|secret|secret[_\-]?key|client[_\-]?secret|password|passwd|access[_\-]?key|auth[_\-]?token|token)\s*[:=]\s*)["'']?[^\s"'']{6,}["'']?'; Replace = '$1[REDACTED:secret]' }
)

function Protect-Secret([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return $text }
    $out = $text
    foreach ($rule in $script:SecretRules) {
        $out = [regex]::Replace($out, $rule.Pattern, $rule.Replace)
    }
    return $out
}
