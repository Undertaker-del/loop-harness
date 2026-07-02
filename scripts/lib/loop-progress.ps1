# loop-progress.ps1 - no-progress (spinning) 検出 (loop engineering v4.1)
# PowerShell 5.1 互換。dot-source して使う。
#
# Why (記事「knowing when to stop」4つ目のブレーキ): 客観ゲートが red のまま、worker が
# 「同じ変更をして同じ結果」を繰り返すと、MaxIterations まで予算を空費する。各イテレーション
# 終了時の累積 diff (baseline コミットからの net 変更) をハッシュ化し、連続で同一なら空回りと
# 判定して早期に打ち切る (needs-human へエスカレ — 再投入では自己解決しないため)。
#
# 純ロジックのみここに置きテスト可能にする。git 取得と打ち切りは loop-run.ps1 側。

function Get-TextHash([string]$text) {
    if ($null -eq $text) { $text = "" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "")
    } finally { $sha.Dispose() }
}

# 前回ハッシュ・今回ハッシュ・現在の stall カウント・上限から次の stall 状態を返す純関数。
#   - limit <= 0 は検出無効 (常に Stalled=$false)
#   - prevHash が空 (初回イテレーション) はカウントしない
#   - 同一ハッシュ連続でカウント加算、limit 到達で Stalled=$true
#   - ハッシュが変われば前進とみなしカウント 0 リセット
function Update-StallState([string]$prevHash, [string]$curHash, [int]$stallCount, [int]$limit) {
    if ($limit -le 0) { return @{ StallCount = 0; Stalled = $false } }
    if ($prevHash -and $curHash -eq $prevHash) {
        $n = $stallCount + 1
    } else {
        $n = 0
    }
    return @{ StallCount = $n; Stalled = ($n -ge $limit) }
}
