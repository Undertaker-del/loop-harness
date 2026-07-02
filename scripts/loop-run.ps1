# loop-run.ps1 - Headless autonomous loop runner for Claude Code (loop engineering v2)
# PowerShell 5.1 compatible.
#
# Termination contract:
#   - SUCCESS : VerifyCommand exits 0 (objective gate) AND rubric grader passes (if -RubricFile)
#   - STOP    : MaxIterations reached (budget guard)
# Each iteration = one hypothesis-driven cycle (OBSERVE -> HYPOTHESIZE -> ACT -> VERIFY),
# logged to <WorkDir>\loop-log.md.
#
# v2 (Fable 5 loop-design insights):
#   - loop-memory.md : cross-iteration memory (fail -> investigate -> verify -> distill -> consult)
#   - -UseGoal       : inner /goal loop in a single claude -p invocation (prompt-cache friendly;
#                      evaluator = small fast model in an independent context). Outer VERIFY stays
#                      authoritative. Requires workspace trust accepted & hooks enabled.
#   - -RubricFile    : independent grader sub-agent (read-only profile, default haiku) judges the
#                      rubric AFTER VerifyCommand is green; FAIL feedback enters the next iteration
#   - [scalar]/[structural] hypothesis labels; structural forced after 2 scalar failures
#
# v3 (human-on-the-loop): the loop no longer ends silently or with a single failure code.
#   - Multi-valued exit (the human is on the loop, not in it):
#       0 = green (VerifyCommand exit0 [+ rubric pass])
#       1 = budget exhausted (MaxIterations reached, still red; auto-retriable by raising the cap)
#       2 = needs-human (worker self-declared "NEEDS-HUMAN: <reason>": spec ambiguous /
#           destructive-change approval / structural dead-end -> escalate, do NOT auto-retry)
#       3 = limit-paused (usage limit detected; resumable later by a scheduler)
#     exit 0/1 are unchanged from v2 (backward compatible). 2/3 are NEW conditions that v2
#     would have collapsed into exit 1. Callers that test `-ne 0` still see them as failure.
#   - Every exit path writes <WorkDir>\loop-result.json and appends 1 line to
#     ~/.claude\loop-runs.jsonl (central durable ledger for async batch review).
#   - Every exit path best-effort notifies via notify-run.ps1 (Discord webhook) so the human
#     is pushed the result instead of having to read the terminal. Opt-in by -NotifyWebhook or
#     LOOP_WEBHOOK_* / NIGHT_WEBHOOK_* env; absent -> silently skipped (result.json still written).
#   - Skills layer: VISION.md / ARCHITECTURE.md / RULES.md in WorkDir are auto-injected
#     (alongside spec.md) so the loop carries "why / on which assets / under which invariants".
#
# Example:
#   powershell -File ~\.claude\scripts\loop-run.ps1 `
#     -WorkDir "C:\path\to\your\repo" `
#     -Prompt "pytest が全て通るように src/ のバグを修正して" `
#     -VerifyCommand "uv run pytest -q" `
#     -MaxIterations 5 -UseGoal -RubricFile ".\rubric.md"

param(
    [Parameter(Mandatory = $true)][string]$WorkDir,
    [Parameter(Mandatory = $true)][string]$Prompt,
    [Parameter(Mandatory = $true)][string]$VerifyCommand,
    [int]$MaxIterations = 5,
    [string]$Model = "opus",
    [string]$FallbackModel = "sonnet",
    [string]$Effort = "",
    [string]$SettingsFile = "$env:USERPROFILE\.claude\loop-settings.json",
    [int]$TimeoutMinutes = 30,
    [string]$SpecFile = "",
    [switch]$UseGoal,
    [int]$GoalMaxTurns = 25,
    [string]$RubricFile = "",
    [string]$GraderModel = "haiku",
    [string]$GraderSettingsFile = "$env:USERPROFILE\.claude\loop-grader-settings.json",
    [string]$NotifyWebhook = "",
    [string]$NotifyChannel = "review",
    [double]$MaxRunUsd = 0,
    [switch]$TrackCost,
    [switch]$Review,
    [string]$ReviewSettings = "$env:USERPROFILE\.claude\loop-reviewer-settings.json",
    [string]$ReviewModel = "sonnet",
    [string]$ReviewRubric = "",
    [int]$NoProgressLimit = 2
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $WorkDir)) { throw "WorkDir not found: $WorkDir" }
if (-not (Test-Path $SettingsFile)) { throw "Settings profile not found: $SettingsFile" }
if ($RubricFile -and -not (Test-Path $RubricFile)) { throw "RubricFile not found: $RubricFile" }
if ($RubricFile -and -not (Test-Path $GraderSettingsFile)) { throw "Grader settings profile not found: $GraderSettingsFile" }
if ($Review -and -not (Test-Path $ReviewSettings)) { throw "Reviewer settings profile not found: $ReviewSettings" }
if ($ReviewRubric -and -not (Test-Path $ReviewRubric)) { throw "ReviewRubric not found: $ReviewRubric" }

$logPath = Join-Path $WorkDir "loop-log.md"
function Write-Log([string]$text) {
    # v4: redact known credential shapes before persisting (Use-Redact is a no-op if the
    # redaction lib is absent; it is always defined before Write-Log is first called).
    if (Get-Command Use-Redact -ErrorAction SilentlyContinue) { $text = Use-Redact $text }
    $text | Out-File -FilePath $logPath -Append -Encoding utf8
}

function Write-Utf8([string]$path, [string]$text) {
    [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# --- SAFETY: assert no metered-billing auth path before any `claude -p` launch ---
# A headless `claude -p` that picks up an API key bills metered Opus off-subscription
# (documented incident: $1,800 in 2 days). Unsetting ANTHROPIC_API_KEY alone is NOT
# enough: auth resolves through several routes (AUTH_TOKEN, apiKeyHelper, Bedrock,
# Vertex). This runs ONCE before the first claude launch and hard-fails on ANY metered
# path so the loop can only ever consume the flat-rate subscription (OAuth).
$script:AuthAsserted = $false
function Assert-NoMeteredAuth([string]$settingsPath) {
    if ($script:AuthAsserted) { return }
    $bad = @()
    if (-not [string]::IsNullOrWhiteSpace($env:ANTHROPIC_API_KEY))    { $bad += "ANTHROPIC_API_KEY is set" }
    if (-not [string]::IsNullOrWhiteSpace($env:ANTHROPIC_AUTH_TOKEN)) { $bad += "ANTHROPIC_AUTH_TOKEN is set" }
    $truthy = @('1','true','yes','on')
    if ($env:CLAUDE_CODE_USE_BEDROCK -and ($env:CLAUDE_CODE_USE_BEDROCK.ToLower() -in $truthy)) { $bad += "CLAUDE_CODE_USE_BEDROCK is enabled" }
    if ($env:CLAUDE_CODE_USE_VERTEX  -and ($env:CLAUDE_CODE_USE_VERTEX.ToLower()  -in $truthy)) { $bad += "CLAUDE_CODE_USE_VERTEX is enabled" }
    # apiKeyHelper in the applied settings profile is also a metered path.
    foreach ($sp in @($settingsPath, $SettingsFile) | Where-Object { $_ } | Select-Object -Unique) {
        $clean = $sp.Trim('"')
        if (Test-Path $clean) {
            try {
                $cfg = Get-Content $clean -Raw | ConvertFrom-Json
                if ($cfg.PSObject.Properties.Name -contains 'apiKeyHelper' -and $cfg.apiKeyHelper) {
                    $bad += "apiKeyHelper present in $clean"
                }
            } catch {}
        }
    }
    if ($bad.Count -gt 0) {
        throw ("ABORT: metered-billing auth path detected before headless launch -> " +
               ($bad -join "; ") +
               ". Unset these and run on the flat-rate subscription (OAuth) only. " +
               "See docs/loop-engineering.md の安全ガード.")
    }
    Write-Host "[safety] no metered-billing auth path detected; flat-rate (OAuth) only." -ForegroundColor DarkGreen
    $script:AuthAsserted = $true
}

# --- human-on-the-loop: notification + ledger + result + multi-valued exit ---
$script:ScriptDir = Split-Path -Parent $PSCommandPath
$script:NotifyScript = Join-Path $script:ScriptDir "notify-run.ps1"

# rank8 cost accounting: dot-source budget ledger (Read-ClaudeJsonResult / Add-BudgetEntry)
$script:BudgetLib = Join-Path $script:ScriptDir "lib\budget-ledger.ps1"
if (Test-Path $script:BudgetLib) { . $script:BudgetLib }

# v4 secret hygiene: dot-source redaction (Protect-Secret). Absent -> logs are written as-is
# (backward compatible). Present -> log/out-file write boundaries scrub known credential shapes.
$script:RedactLib = Join-Path $script:ScriptDir "lib\redact-secrets.ps1"
if (Test-Path $script:RedactLib) { . $script:RedactLib }
$script:RedactAvailable = [bool](Get-Command Protect-Secret -ErrorAction SilentlyContinue)
function Use-Redact([string]$text) {
    if ($script:RedactAvailable) { return (Protect-Secret $text) }
    return $text
}

# v4.1 no-progress (spinning) detection: dot-source pure stall logic (Get-TextHash / Update-StallState).
# baseline コミットからの累積 diff を毎イテレーション ハッシュ化し、連続同一なら空回りとして打ち切る。
$script:ProgressLib = Join-Path $script:ScriptDir "lib\loop-progress.ps1"
if (Test-Path $script:ProgressLib) { . $script:ProgressLib }
$script:BaselineRef = ""
try {
    Push-Location $WorkDir
    $script:BaselineRef = (cmd /c "git rev-parse HEAD 2>NUL" | Out-String).Trim()
    Pop-Location
} catch { try { Pop-Location } catch {} }
# git 管理下 (baseline あり) かつ lib があり limit>0 のときのみ有効。非 git は誤検出回避で無効。
$script:ProgressEnabled = ($NoProgressLimit -gt 0 -and $script:BaselineRef -ne "" -and (Get-Command Update-StallState -ErrorAction SilentlyContinue))
$script:PrevDiffHash = ""
$script:StallCount = 0

function Get-DiffContent {
    if (-not $script:BaselineRef) { return "" }
    try {
        Push-Location $WorkDir
        $out = (cmd /c "git diff $($script:BaselineRef) 2>NUL" | Out-String)
        Pop-Location
        return $out
    } catch { try { Pop-Location } catch {}; return "" }
}
# Scrub a persisted out-file in place. Signal markers (NEEDS-HUMAN:/VERDICT:/REVIEW:/usage limit)
# are preserved by Protect-Secret, so downstream signal/grader scanning is unaffected.
function Protect-OutFile([string]$path) {
    if (-not $script:RedactAvailable) { return }
    try {
        if (-not (Test-Path $path)) { return }
        $raw = Get-Content $path -Raw
        if (-not $raw) { return }
        $clean = Protect-Secret $raw
        if ($clean -ne $raw) { Write-Utf8 $path $clean }
    } catch {}
}
$script:CostTracking = ($TrackCost -or $MaxRunUsd -gt 0)
$script:RunCostUsd = 0.0
$script:LastCostUsd = 0.0

function Get-DiffStat {
    try {
        Push-Location $WorkDir
        $stat = (cmd /c "git diff --stat 2>NUL" | Out-String).Trim()
        Pop-Location
        if ($stat) { return (($stat -split "`r?`n" | Select-Object -Last 1).Trim()) }
    } catch { try { Pop-Location } catch {} }
    return ""
}

# Classify a worker's output into escalation signals (worker self-declares NEEDS-HUMAN; usage limit).
function Get-LoopSignal([string]$outFile) {
    $res = @{ NeedsHuman = $false; LimitHit = $false; Reason = "" }
    if (-not (Test-Path $outFile)) { return $res }
    $txt = Get-Content $outFile -Raw
    if (-not $txt) { return $res }
    if ($txt -match '(?im)usage limit|limit reached|usage limit reached') { $res.LimitHit = $true }
    $m = [regex]::Match($txt, '(?im)^\s*NEEDS-HUMAN:\s*(.+)$')
    if ($m.Success) { $res.NeedsHuman = $true; $res.Reason = $m.Groups[1].Value.Trim() }
    return $res
}

function Append-RunLedger([string]$status, [string]$reason, [int]$iter) {
    try {
        $ledger = Join-Path $env:USERPROFILE ".claude\loop-runs.jsonl"
        $rec = [ordered]@{
            timestamp      = (Get-Date -Format 'o')
            workdir        = $WorkDir
            verify_command = $VerifyCommand
            result         = $status
            reason         = $reason
            iterations     = $iter
            max_iterations = $MaxIterations
            model          = $Model
            spec           = (Test-Path $SpecFile)
            rubric_verdict = $graderFeedback
            diff_stat      = (Get-DiffStat)
        }
        $line = ($rec | ConvertTo-Json -Compress -Depth 4)
        [IO.File]::AppendAllText($ledger, $line + "`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Host "ledger append failed: $($_.Exception.Message)" -ForegroundColor DarkYellow
    }
}

function Send-LoopResult([string]$status, [string]$reason, [int]$iter) {
    try {
        if (-not (Test-Path $script:NotifyScript)) { return }
        . $script:NotifyScript
        $leaf  = Split-Path $WorkDir -Leaf
        $title = "loop $status : $leaf  (iter $iter/$MaxIterations)"
        $body  = "verify: $VerifyCommand`nreason: $reason"
        [void](Send-LoopNotification -Title $title -Body $body -Status $status -Channel $NotifyChannel -WebhookUrl $NotifyWebhook)
    } catch {
        Write-Host "notify failed: $($_.Exception.Message)" -ForegroundColor DarkYellow
    }
}

# Centralized terminal path: write loop-result.json, append ledger, push notification, exit with code.
function Complete-Loop([string]$status, [int]$exitCode, [string]$reason, [int]$iter) {
    $verifyExit = $null
    if ($verify) { $verifyExit = $verify.ExitCode }
    $result = [ordered]@{
        status            = $status
        exit_code         = $exitCode
        reason            = $reason
        iterations        = $iter
        max_iterations    = $MaxIterations
        workdir           = $WorkDir
        verify_command    = $VerifyCommand
        verify_exit       = $verifyExit
        rubric_verdict    = $graderFeedback
        needs_human       = ($status -eq 'needs-human')
        limit_hit         = ($status -eq 'limit-paused')
        run_usd           = $script:RunCostUsd
        timestamp         = (Get-Date -Format 'o')
    }
    Write-Utf8 (Join-Path $WorkDir "loop-result.json") ($result | ConvertTo-Json -Depth 4)
    Append-RunLedger $status $reason $iter
    Send-LoopResult $status $reason $iter
    # rank8: record this run's cost into the cross-run budget ledger (best-effort)
    if ($script:RunCostUsd -gt 0 -and (Get-Command Add-BudgetEntry -ErrorAction SilentlyContinue)) {
        try { Add-BudgetEntry -Usd $script:RunCostUsd -Session (Split-Path $WorkDir -Leaf) } catch {}
    }
    # rank6: on green, promote [GLOBAL]-tagged rules into the cross-run global memory (best-effort)
    if ($status -eq 'green') {
        try {
            $promote = Join-Path $script:ScriptDir "promote-loop-memory.ps1"
            if (Test-Path $promote) { & powershell -NoProfile -ExecutionPolicy Bypass -File $promote -WorkDir $WorkDir | Out-Null }
        } catch {}
    }
    Write-Log ""
    Write-Log "## Result: $status (exit $exitCode) - $reason"
    exit $exitCode
}

function Invoke-Verify {
    Push-Location $WorkDir
    try {
        $out = cmd /c "$VerifyCommand 2>&1"
        return @{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
    } finally {
        Pop-Location
    }
}

function Invoke-Claude([string]$promptText, [string]$outFile, [string]$settings, [string]$model, [bool]$acceptEdits, [int]$timeoutMin, [bool]$trackCost = $false) {
    # SAFETY GATE: never launch headless claude with a metered-billing auth path.
    Assert-NoMeteredAuth $settings
    $cliArgs = @(
        "-p", ('"' + $promptText + '"'),
        "--settings", ('"' + $settings + '"'),
        "--model", $model
    )
    if ($acceptEdits) { $cliArgs += @("--permission-mode", "acceptEdits") }
    if ($FallbackModel) { $cliArgs += @("--fallback-model", $FallbackModel) }
    if ($Effort) { $cliArgs += @("--effort", $Effort) }
    # rank8: capture per-invocation cost from the JSON envelope (total_cost_usd)
    if ($trackCost) { $cliArgs += @("--output-format", "json") }
    if ($trackCost) { $script:LastCostUsd = 0.0 }
    Push-Location $WorkDir
    try {
        $proc = Start-Process -FilePath "claude" -ArgumentList $cliArgs `
            -NoNewWindow -PassThru -RedirectStandardOutput $outFile
        $finished = $proc.WaitForExit($timeoutMin * 60 * 1000)
        if (-not $finished) {
            $proc.Kill()
            return $false
        }
        # With --output-format json the stdout is a JSON envelope. Extract cost, then rewrite
        # $outFile with the plain-text result so downstream signal/grader scanning is unchanged.
        if ($trackCost -and (Get-Command Read-ClaudeJsonResult -ErrorAction SilentlyContinue)) {
            $parsed = Read-ClaudeJsonResult $outFile
            $script:LastCostUsd = [double]$parsed.CostUsd
            if ($parsed.Result) { Write-Utf8 $outFile $parsed.Result }
        }
        # v4: scrub credential shapes from the persisted out-file (worker/grader/reviewer output).
        # Done after the trackCost rewrite and before any signal scanning; markers are preserved.
        Protect-OutFile $outFile
        return $true
    } finally {
        Pop-Location
    }
}

# --- Rubric grader: independent context, read-only profile (verifier sub-agent > self-critique)
function Invoke-Grader([int]$iter) {
    if (-not $RubricFile) { return @{ Pass = $true; Reason = "" } }
    $rubric = Get-Content $RubricFile -Raw
    $graderPrompt = @"
あなたは独立した採点者 (grader)。この作業ディレクトリの成果物を下のルーブリックで判定する。
作業エージェントの自己申告は信用せず、ファイル・git diff・ログを自分で読んで確認すること。

## ルーブリック
$rubric

## 出力形式（厳守）
各基準の判定を箇条書きした後、最終行を必ず次のどちらかにする:
VERDICT: PASS
VERDICT: FAIL — <満たされていない基準と理由を 1 行で>
"@
    $graderPromptFile = Join-Path $WorkDir "loop-grader-prompt.md"
    Write-Utf8 $graderPromptFile $graderPrompt
    $gradeOutFile = Join-Path $WorkDir "loop-grade$iter.out.txt"
    $ok = Invoke-Claude "Read the file loop-grader-prompt.md in the current directory and follow its instructions exactly." `
        $gradeOutFile $GraderSettingsFile $GraderModel $false 10
    if (-not $ok) {
        return @{ Pass = $false; Reason = "grader timed out" }
    }
    $gradeOut = ""
    if (Test-Path $gradeOutFile) { $gradeOut = Get-Content $gradeOutFile -Raw }
    $verdictLine = ($gradeOut -split "`r?`n" | Where-Object { $_ -match '^\s*VERDICT:' } | Select-Object -Last 1)
    if ($verdictLine -and $verdictLine -match 'VERDICT:\s*PASS') {
        return @{ Pass = $true; Reason = "" }
    }
    $reason = "VERDICT 行が出力に無い（安全側で FAIL 扱い）"
    if ($verdictLine) { $reason = $verdictLine.Trim() }
    return @{ Pass = $false; Reason = $reason }
}

# --- rank7 reviewer gate: green 後に独立 read-only サブエージェントが本番品質をレビュー
# (作る人 worker と確認する人 reviewer を分離)。BLOCK は needs-human (exit 2) に合流する。
function Invoke-Reviewer([int]$iter) {
    if (-not $Review) { return @{ Pass = $true; Reason = "" } }
    $criteria = ""
    if ($ReviewRubric) {
        $criteria = Get-Content $ReviewRubric -Raw
    } else {
        $criteria = @"
## CRITICAL (1つでも該当なら BLOCK)
- ハードコードされた秘密情報 (API キー・パスワード・トークン) が無いこと
- ユーザー入力を扱う箇所で injection 対策があること / 認証・認可のバイパスが無いこと
- テストを通すためだけのハードコード・本番コードへのテスト用分岐が無いこと

## HIGH (該当なら原則 BLOCK)
- 今回修正した不具合に対応する回帰テストが tests/regression/ または spec の Regression AC にあること
- エラーが握り潰されていない (silent failure が無い) こと
- 変更が spec の AC にトレースでき Out of Scope の改変が無いこと
"@
    }
    $reviewerPrompt = @"
あなたは独立したコードレビュアー (read-only)。直近のループで green になった成果物を、下の基準で本番品質レビューする。
worker の自己申告は信用せず、ファイル・git diff (`git diff`, `git log`) を自分で読んで判定すること。

## レビュー基準
$criteria

## 出力形式（厳守）
各基準の判定を箇条書きした後、最終行を必ず次のどちらかにする:
REVIEW: PASS
REVIEW: BLOCK — <該当した CRITICAL/HIGH と理由を 1 行で>
"@
    $reviewerPromptFile = Join-Path $WorkDir "loop-reviewer-prompt.md"
    Write-Utf8 $reviewerPromptFile $reviewerPrompt
    $reviewOutFile = Join-Path $WorkDir "loop-review$iter.out.txt"
    $ok = Invoke-Claude "Read the file loop-reviewer-prompt.md in the current directory and follow its instructions exactly." `
        $reviewOutFile $ReviewSettings $ReviewModel $false 10
    if (-not $ok) { return @{ Pass = $false; Reason = "reviewer timed out" } }
    $reviewOut = ""
    if (Test-Path $reviewOutFile) { $reviewOut = Get-Content $reviewOutFile -Raw }
    $verdictLine = ($reviewOut -split "`r?`n" | Where-Object { $_ -match '^\s*REVIEW:' } | Select-Object -Last 1)
    if ($verdictLine -and $verdictLine -match 'REVIEW:\s*PASS') { return @{ Pass = $true; Reason = "" } }
    $reason = "REVIEW 行が出力に無い（安全側で BLOCK 扱い）"
    if ($verdictLine) { $reason = $verdictLine.Trim() }
    return @{ Pass = $false; Reason = $reason }
}

# --- SDD: if a spec contract exists, the loop enforces it (spec.md = source of truth)
if (-not $SpecFile) { $SpecFile = Join-Path $WorkDir "spec.md" }
$specClause = ""
if (Test-Path $SpecFile) {
    $specName = Split-Path $SpecFile -Leaf
    $specClause = "`n## 仕様契約 (SDD)`n作業フォルダの $specName が仕様契約であり真実の源泉。修正は受け入れ基準(AC)を満たす方向のみ。Out of Scope に踏み込まない。仕様が曖昧で判断できない場合は推測実装せず、最終行に `NEEDS-HUMAN: <理由>` を出力して終了する。`n"
}

# --- Skills layer: VISION / ARCHITECTURE / RULES auto-injection (記事の3層を WorkDir 規約に固定)
function Read-WorkDirFile([string]$name) {
    $p = Join-Path $WorkDir $name
    if (Test-Path $p) { return (Get-Content $p -Raw) }
    return ""
}
$visionText = Read-WorkDirFile "VISION.md"
$archText   = Read-WorkDirFile "ARCHITECTURE.md"
$rulesText  = Read-WorkDirFile "RULES.md"
$skillsClause = ""
if ($visionText) { $skillsClause += "`n## VISION (なぜ・成功の北極星)`n$visionText`n" }
if ($archText)   { $skillsClause += "`n## ARCHITECTURE (拡張方針・再利用すべき既存資産)`n$archText`n" }
if ($rulesText)  { $skillsClause += "`n## RULES (このループで守る不変条件・チェック可能)`n$rulesText`n" }

# --- Loop memory: fail -> investigate -> verify -> distill -> consult (Fable 5 progression)
$memoryPath = Join-Path $WorkDir "loop-memory.md"
if (-not (Test-Path $memoryPath)) {
    $memoryTemplate = @"
# Loop Memory（イテレーション間の蒸留メモリ・120 行以内に保つ）

## 一般規則（distill 済み — まずここを読む）
（なし）

## 検証済み事実（investigate → verify 済み）
（なし）

## 反証された仮説（再試行禁止）
（なし）

## 未検証の疑い（推測のまま — 昇格には検証が必要）
（なし）

## 仮説履歴（直近のみ: イテレーション / [scalar|structural] / 結果）
（なし）
"@
    Write-Utf8 $memoryPath $memoryTemplate
}
# rank6: 複数ラン横断のグローバルメモリ (read-only consult)
$globalMemPath = Join-Path $env:USERPROFILE ".claude\loop-memory-global.md"
$globalMemText = ""
if (Test-Path $globalMemPath) { $globalMemText = Get-Content $globalMemPath -Raw -Encoding UTF8 }
$globalMemSection = ""
if ($globalMemText) {
    $globalMemSection = "`n### グローバルメモリ (複数ラン横断・読み取り専用 — まず consult)`n$globalMemText`n（上は過去ランで昇格した一般規則。再導出せず前提として使う。）`n"
}

$memoryClause = @"

## ループメモリ — 必須手順
$globalMemSection
1. **consult**: 作業を始める前に必ず loop-memory.md と上のグローバルメモリを読む。
   「反証された仮説」を再試行しない。「一般規則」を前提として使い、再導出しない。
2. **仮説ラベル**: 今回の仮説に [scalar]（定数・閾値の調整）か [structural]（アーキテクチャ・
   アルゴリズム・構造の変更）のラベルを付けて明示する。仮説履歴で直近 2 回の [scalar] が
   連続で失敗している場合、今回は [structural] な仮説を立てること（局所最適からの脱出）。
3. **distill**: 終了前に loop-memory.md を更新する。失敗したら原因を調査し（investigate）、
   確認できたものは「検証済み事実」へ、複数の事実に共通する教訓は「一般規則」へ蒸留する。
   推測のままの項目は「未検証の疑い」に残し、事実と混ぜない。全体を 120 行以内に剪定する。
   **このリポジトリ非依存で他ランにも効く一般規則には行頭に [GLOBAL] タグを付ける**
   （ラン終了時に loop-memory-global.md へ昇格される）。
"@

Write-Log "# Loop Run $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
Write-Log "- WorkDir: $WorkDir"
Write-Log "- Verify : $VerifyCommand"
if ($specClause -ne "") { Write-Log "- Spec   : $SpecFile" }
Write-Log "- Memory : $memoryPath"
$modeLabel = "per-iteration claude -p"
if ($UseGoal) { $modeLabel = "/goal inner loop (max $GoalMaxTurns turns/invocation)" }
Write-Log "- Mode   : $modeLabel"
Write-Log "- Models : worker=$Model fallback=$FallbackModel grader=$GraderModel"
if ($RubricFile) { Write-Log "- Rubric : $RubricFile" }
Write-Log "- Budget : $MaxIterations iterations / $TimeoutMinutes min each"
Write-Log ""

# --- Iteration 0: check whether the goal is already met (RED check)
$graderFeedback = ""
$verify = Invoke-Verify
if ($verify.ExitCode -eq 0) {
    $grade = Invoke-Grader 0
    if ($grade.Pass) {
        $reviewResult = Invoke-Reviewer 0
        if (-not $reviewResult.Pass) {
            Write-Host "Already green but REVIEW BLOCK -> needs-human (exit 2)." -ForegroundColor Magenta
            Complete-Loop 'needs-human' 2 "review BLOCK: $($reviewResult.Reason)" 0
        }
        Write-Host "VERIFY (and rubric/review) already pass. Nothing to do." -ForegroundColor Green
        Complete-Loop 'green' 0 'already green (verify + rubric + review)' 0
    }
    $graderFeedback = $grade.Reason
    Write-Log "## Iteration 0: verify green but GRADER FAIL: $graderFeedback"
}

for ($i = 1; $i -le $MaxIterations; $i++) {
    Write-Host "=== Iteration $i / $MaxIterations ===" -ForegroundColor Cyan
    Write-Log "## Iteration $i"
    Write-Log "### OBSERVE (verify output, last 60 lines)"
    $tail = ($verify.Output -split "`r?`n" | Select-Object -Last 60) -join "`n"
    Write-Log ('```' + "`n" + $tail + "`n" + '```')

    $observeSection = @"
## 現在の検証結果 (exit code $($verify.ExitCode))
検証コマンド: $VerifyCommand
出力末尾:
$tail
"@
    if ($verify.ExitCode -eq 0 -and $graderFeedback) {
        $observeSection = @"
## 現在の状態
検証コマンド「$VerifyCommand」は green。ただし独立採点者 (grader) が以下の理由で FAIL 判定:
$graderFeedback
テストを壊さずに、この指摘を解消すること。
"@
    } elseif ($graderFeedback) {
        $observeSection += "`n## 前回の grader 指摘（テスト green 後に再判定される）`n$graderFeedback`n"
    }

    $iterPrompt = @"
$Prompt
$skillsClause
$specClause
$memoryClause
$observeSection

## 指示
1. CONSULT: loop-memory.md を読む
2. OBSERVE: 上の失敗出力・指摘を観察する
3. HYPOTHESIZE: 原因の仮説を 1 つ立て、[scalar] か [structural] のラベル付きで明示する
4. ACT: 仮説に基づく最小の修正を行う(要求外のリファクタ禁止)
5. 修正後に検証コマンドを自分で実行して結果を報告する
6. DISTILL: loop-memory.md を更新する。今回の修正で red→green を分けた根本原因がバグ修正なら、
   それを再現する最小の回帰テストを tests/regression/ に追加する(spec 駆動なら spec に Regression AC を 1 行追記)。
7. ESCALATE: 仕様が曖昧で判断できない／破壊的変更の承認が要る／構造的に人間の設計判断が必要な場合は、
   推測で進めず最終行に `NEEDS-HUMAN: <理由>` を出力して終了する(無人ループはここで人間に引き戻す)。
これはイテレーション $i / $MaxIterations。修正は surgical に。
"@

    # Pass the (multi-line, Japanese) prompt via file to avoid command-line quoting issues
    $promptFile = Join-Path $WorkDir "loop-prompt.md"
    Write-Utf8 $promptFile $iterPrompt

    $outFile = Join-Path $WorkDir "loop-iter$i.out.txt"
    if ($UseGoal) {
        # Inner self-correction loop: one invocation runs /goal to completion (or turn bound).
        # Evaluator = configured small fast model (default Haiku) in an independent context.
        # NOTE: requires the workspace trust dialog accepted and hooks enabled.
        $vcSafe = $VerifyCommand -replace '"', "'"
        $launchPrompt = "/goal カレントディレクトリの loop-prompt.md を読んでその指示と制約に従う。完了条件: 検証コマンド「$vcSafe」を実行して exit code 0 となり、その実行結果がこの会話に示されている。or stop after $GoalMaxTurns turns"
    } else {
        $launchPrompt = "Read the file loop-prompt.md in the current directory and follow its instructions exactly."
    }

    $finished = Invoke-Claude $launchPrompt $outFile $SettingsFile $Model $true $TimeoutMinutes $script:CostTracking
    if (-not $finished) {
        Write-Log "### RESULT: TIMEOUT after $TimeoutMinutes min (process killed)"
        Write-Host "Iteration $i timed out." -ForegroundColor Yellow
    }

    # rank8: accumulate cost; stop if the per-run USD cap is exceeded (MaxIterations != cost cap)
    if ($script:CostTracking) {
        $script:RunCostUsd += $script:LastCostUsd
        Write-Utf8 (Join-Path $WorkDir "loop-cost.json") ([ordered]@{ run_usd = $script:RunCostUsd; last_iter_usd = $script:LastCostUsd; iteration = $i; max_run_usd = $MaxRunUsd } | ConvertTo-Json)
        Write-Log "### COST: iter=$([math]::Round($script:LastCostUsd,4)) run_total=$([math]::Round($script:RunCostUsd,4)) USD"
        if ($MaxRunUsd -gt 0 -and $script:RunCostUsd -gt $MaxRunUsd) {
            Write-Host "Iteration $i : cost cap $MaxRunUsd USD exceeded (run $([math]::Round($script:RunCostUsd,2)))." -ForegroundColor Yellow
            Complete-Loop 'budget' 1 "cost cap exceeded: $([math]::Round($script:RunCostUsd,2)) > $MaxRunUsd USD" $i
        }
    }

    # Escalation signals: the worker may self-declare NEEDS-HUMAN, or hit a usage limit.
    $signal = Get-LoopSignal $outFile
    if ($signal.NeedsHuman) {
        Write-Log "### NEEDS-HUMAN at iteration ${i}: $($signal.Reason)"
        Write-Host "Iteration $i : needs human decision -> escalating (exit 2)." -ForegroundColor Magenta
        Complete-Loop 'needs-human' 2 $signal.Reason $i
    }

    # VERIFY gate (objective, outside the agent — authoritative even with /goal)
    $verify = Invoke-Verify
    Write-Log "### VERIFY: exit code $($verify.ExitCode)"
    if ($signal.LimitHit -and $verify.ExitCode -ne 0) {
        Write-Log "### LIMIT-PAUSED at iteration $i (usage limit; resumable later)"
        Write-Host "Iteration $i : usage limit -> pausing for auto-resume (exit 3)." -ForegroundColor Yellow
        Complete-Loop 'limit-paused' 3 'usage limit reached (resumable)' $i
    }
    if ($verify.ExitCode -eq 0) {
        # Quality gate: independent rubric grader (only after objective gate is green)
        $grade = Invoke-Grader $i
        if ($grade.Pass) {
            $reviewResult = Invoke-Reviewer $i
            if (-not $reviewResult.Pass) {
                Write-Host "Iteration $i : verify+rubric green but REVIEW BLOCK -> needs-human (exit 2)." -ForegroundColor Magenta
                Complete-Loop 'needs-human' 2 "review BLOCK at iteration ${i}: $($reviewResult.Reason)" $i
            }
            Write-Host "SUCCESS: verify (and rubric/review) passed at iteration $i" -ForegroundColor Green
            Complete-Loop 'green' 0 "green at iteration $i (verify + rubric + review)" $i
        }
        $graderFeedback = $grade.Reason
        Write-Log "### GRADER: FAIL — $graderFeedback"
        Write-Host "Iteration $i : verify green, grader FAIL" -ForegroundColor Yellow
    } else {
        Write-Host "Iteration $i : still failing (exit $($verify.ExitCode))" -ForegroundColor Yellow
    }

    # v4.1 no-progress: baseline からの累積 diff が連続同一 = 同じ変更で同じ結果 = 空回り。
    # 予算を MaxIterations まで空費せず needs-human へエスカレ (再投入では自己解決しないため)。
    if ($script:ProgressEnabled) {
        $curHash = Get-TextHash (Get-DiffContent)
        $st = Update-StallState $script:PrevDiffHash $curHash $script:StallCount $NoProgressLimit
        $script:PrevDiffHash = $curHash
        $script:StallCount = $st.StallCount
        if ($st.Stalled) {
            Write-Log "### NO-PROGRESS: identical net diff for $($st.StallCount) consecutive iterations (spinning)"
            Write-Host "Iteration $i : no progress (identical diff x$($st.StallCount)) -> needs-human (exit 2)." -ForegroundColor Magenta
            Complete-Loop 'needs-human' 2 "no progress: identical net diff for $($st.StallCount) consecutive iterations" $i
        }
    }
}

Write-Host "STOPPED: max iterations reached, verify still failing. See $logPath" -ForegroundColor Red
Complete-Loop 'budget' 1 "budget exhausted ($MaxIterations iterations, still red)" $MaxIterations
