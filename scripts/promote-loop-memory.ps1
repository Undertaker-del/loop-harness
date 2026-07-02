# promote-loop-memory.ps1 - 横断メモリ昇格 (loop engineering v3 / human-on-the-loop, rank6)
# WorkDir の loop-memory.md から [GLOBAL] タグ付きの一般規則を収穫し、複数ラン横断の
# ~/.claude/loop-memory-global.md へ昇格 (dedup・行数上限)。loop-run.ps1 が green 達成時に best-effort で呼ぶ。
# これで「失敗を次ランの知識に固定」する flywheel が WorkDir を越えて閉じる。
#
#   promote-loop-memory.ps1 -WorkDir <dir> [-GlobalPath <md>] [-MaxLines 200]

param(
    [Parameter(Mandatory)][string]$WorkDir,
    [string]$GlobalPath = "$env:USERPROFILE\.claude\loop-memory-global.md",
    [int]$MaxLines = 200
)

$ErrorActionPreference = "Stop"

function Write-Utf8Bom([string]$path, [string]$text) {
    # PS5.1 の Get-Content は BOM 無し UTF-8 を ANSI 誤読する。日本語の round-trip 安定のため BOM 付きで書く。
    [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($true)))
}

$header = @"
# Loop Memory (GLOBAL) — 複数ラン横断の蒸留知識
# このリポジトリ非依存の一般規則・反証された仮説のみ。各ランの冒頭で consult し、
# [GLOBAL] タグ付き規則を promote-loop-memory.ps1 が昇格する (rank6)。

## 一般規則 (GLOBAL)
"@

# 既存 global の昇格済み行 (重複判定用) を読む
$existing = @()
if (Test-Path $GlobalPath) {
    foreach ($line in (Get-Content $GlobalPath -Encoding UTF8)) {
        $t = $line.Trim()
        if ($t -and -not $t.StartsWith("#") -and -not $t.StartsWith("##") -and $t -ne "(なし)") { $existing += $t }
    }
}

# WorkDir の loop-memory.md から [GLOBAL] 行を収穫
$harvested = @()
$localMem = Join-Path $WorkDir "loop-memory.md"
if (Test-Path $localMem) {
    foreach ($line in (Get-Content $localMem -Encoding UTF8)) {
        if ($line -match '\[GLOBAL\]') { $harvested += $line.Trim() }
    }
}

# dedup (既存 + 収穫を順序保持でユニーク化)
$seen = @{}
$merged = @()
foreach ($line in (@($existing) + @($harvested))) {
    $key = ($line -replace '\s+', ' ').Trim()
    if (-not $key) { continue }
    if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $merged += $line }
}

# 行数上限: 直近 (末尾) を優先して保持
if ($merged.Count -gt $MaxLines) { $merged = $merged[($merged.Count - $MaxLines)..($merged.Count - 1)] }

$body = if ($merged.Count -gt 0) { ($merged -join "`n") } else { "(なし)" }
Write-Utf8Bom $GlobalPath ($header + "`n" + $body + "`n")
Write-Host ("promoted {0} new rule(s); global now has {1} rule(s) -> {2}" -f $harvested.Count, $merged.Count, $GlobalPath)
