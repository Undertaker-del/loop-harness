# Loop Engineering 運用ガイド v4.1

最終更新: 2026-06-28（v4.1: no-progress 検出を追加。v4: comprehension-debt digest + secret 衛生）
（このファイルは rules/ の外に置いてあるため毎セッションのコンテキストを消費しない。
必要時に CLAUDE.md のポインタから参照する運用を想定している。この rules/ 階層自体は
publisher 個人の Claude Code 設定であり [not included in this repository]）

## human-in-the-loop → human-on-the-loop（v3 の核）

ループには 2 つの関与モデルがある:
- **human-in-the-loop**: 人間がループ内にいて毎回確認・修正する。スケールせず、品質が人間の
  レビュー精度に依存し、夜中に動かせない。
- **human-on-the-loop**: 人間はループ外でゴールと設計だけを与え、ループが
  DISCOVER→PLAN→EXECUTE→VERIFY→ITERATE を自走する。**必要時（needs-human）だけ通知で
  引き戻される**。スケールし、無人で回り、人間は非同期にレビューできる。

v3 では汎用ループ層（loop-run.ps1）を human-on-the-loop に寄せる。人間の関与点を
「ゴール/spec を与える」「予算を設定する」「needs-human 通知に応える」の 3 点に絞る。
そのために v2 の自己修正ループへ **多値 exit・成果通知・run 台帳・回帰固定・Skills 三層注入** を足した。

> 出典: 「プロンプトを書くな。ループを書け」(Boris Cherny / Peter Steinberger の loop engineering
> 言説を Rahul がまとめたスレッドの和訳整理。公式 docs 未掲載の概念整理のためサードパーティ参照) —
> https://speakerdeck.com/visional_engineering_and_design/aie2026

## 設計原則

仮説駆動 CoT（OBSERVE → HYPOTHESIZE → PREDICT → VERIFY → UPDATE → ACT）の
1 サイクル = ループの 1 イテレーション。**終了条件は必ずエージェントの外側にある
客観的検証コマンド**（テストグリーン等）で判定する。エージェント自身の
「完了しました」報告を終了条件にしない。

v2 で追加された 3 原則（Fable 5 世代の知見。出典は末尾）:

1. **採点は独立コンテキストで** — self-critique より verifier サブエージェントが優位。
   公式 `/goal` も評価を別の small fast model（独立 Stop hook）で行う設計
2. **メモリは進行モデルで書く** — fail → investigate → verify → distill → consult。
   失敗メモの羅列で止めず、検証済み事実→一般規則まで蒸留し、次イテレーションで必ず consult する
3. **scalar の局所最適に張り付かない** — 定数調整 [scalar] が連敗したら
   構造的変更 [structural] に賭ける。一時的なリグレッションを通り抜ける resilience を許す

```
┌────────────────────────────────────────────────────────┐
│ loop-run.ps1 (外側ループ・PowerShell)                     │
│                                                        │
│  VERIFY(客観) ──red──▶ claude -p (1イテレーション)          │
│    ▲                     │  ├ -UseGoal: 内側 /goal ループ │
│    │                     │  └ loop-memory.md consult/   │
│    │                     │     distill                  │
│    │◀── GRADER(独立採点・任意) ◀── green                   │
│  green+pass → exit 0 / 上限到達 → exit 1                 │
└────────────────────────────────────────────────────────┘
```

## ループ形態の使い分け

| 形態 | 使う場面 | 起動方法 |
|---|---|---|
| **headless 外側ループ** | テストを通す・バグ修正・リファクタ等、検証コマンドが定義できる作業 | `loop-run.ps1`（下記） |
| **headless 外側 + 内側 /goal** | 同上で長丁場（コールド再起動の input 浪費を抑えたい） | `loop-run.ps1 -UseGoal` |
| **対話セッション内 /goal** | 進捗を見つつ、条件達成まで回したい | `/goal <測定可能な完了条件>` |
| **対話セッション内 /loop** | 時間間隔での反復・検証が主観的な作業 | `/loop <prompt>`（自己ペース） |
| **スケジュール実行** | 定期巡回（Wiki ingest・PR babysit 等） | `/schedule` or `/loop 5m /cmd` |

`/goal` の要点（公式 docs）:
- 完了条件は「測定可能な終了状態 + 証明方法 + 制約」で書く（最大 4,000 文字）。
  暴走防止に `or stop after N turns` を条件に含める
- 評価は設定済み small fast model（デフォルト Haiku）が**トランスクリプトのみ**を見て判定。
  コマンド実行や独自のファイル読みはしない → **客観ゲートの代替にはならない**
- headless でも動く: `claude -p "/goal <条件>"` で 1 回の起動内で完了までループ
- 前提: ワークスペースの trust ダイアログ承認済み・hooks 無効化されていないこと

> 出典: Keep Claude working toward a goal — https://code.claude.com/docs/en/goal
> 出典: Run Claude Code programmatically — https://code.claude.com/docs/en/headless.md

## headless ループの使い方

```powershell
powershell -File ~\.claude\scripts\loop-run.ps1 `
  -WorkDir  "C:\path\to\repo" `
  -Prompt   "pytest が全て通るように src/ のバグを修正して" `
  -VerifyCommand "uv run pytest -q" `
  -MaxIterations 5 `
  -Model    "opus" `
  -UseGoal `
  -RubricFile ".\rubric.md"
```

- 各イテレーションの検証出力・結果は `<WorkDir>\loop-log.md` に追記される
- エージェントの生出力は `loop-iter<N>.out.txt`、grader 出力は `loop-grade<N>.out.txt`
- TDD と直結: VerifyCommand のテストがそのままループのゴール定義になる
  （先にテストを書く = ループのゴールを書く）
- **SDD 連携**: WorkDir に `spec.md`（仕様契約）があると自動検出し、各イテレーションに
  「spec が真実の源泉・AC を満たす方向のみ・Out of Scope 禁止」を注入する
  （別パスは `-SpecFile` で指定。テンプレ: `templates/spec.template.md`）

### v2 オプション

| オプション | 効果 |
|---|---|
| `-UseGoal` | 各イテレーションを `claude -p "/goal …"` で起動。1 プロセス内で green まで自己修正（`-GoalMaxTurns`、デフォルト 25 ターンで停止）。`-TimeoutMinutes` は長めに（60 以上推奨） |
| `-RubricFile <path>` | VerifyCommand green **後**に独立 grader がルーブリック判定。FAIL 理由は次イテレーションへ注入 |
| `-GraderModel` | grader のモデル（デフォルト `haiku`） |
| `-FallbackModel` | overload 時のフォールバック（デフォルト `sonnet`）。無人ループの可用性対策 |
| `-Effort` | worker の effort（`medium` でコスト削減。空ならモデルデフォルト = high） |

### ループメモリ（loop-memory.md）

WorkDir に自動生成され、イテレーションをまたいで蒸留知識を継承する。
進行モデル: **fail → investigate → verify → distill → consult**。

- セクション: 一般規則（distill 済み）/ 検証済み事実 / 反証された仮説（再試行禁止）/
  未検証の疑い / 仮説履歴（[scalar|structural] ラベル付き）
- 各イテレーションは consult（最初に読む）と distill（終了時更新）を強制される
- 120 行以内に剪定 → コンテキスト消費を一定に保つ（生ログは loop-log.md 側に残る）
- 記事の知見: 下位モデルは「失敗メモの羅列」(step 1) で止まりがち。
  進行をプロンプトで強制することで distill まで到達させる

### ルーブリック grader（検証サブエージェント）

- 客観ゲート（VerifyCommand）と品質ゲート（rubric）の**二段構え**。
  grader はテスト green 後にのみ起動（費用節約）
- 独立した `claude -p` 起動 = 独立コンテキスト。worker の自己申告を信用せず
  ファイル・git diff を自分で読む。read-only 専用プロファイル
  `~/.claude/loop-grader-settings.json`（Write/Edit/Web 全 deny）
- 出力最終行 `VERDICT: PASS|FAIL — 理由` を解析。VERDICT 欠落は FAIL 扱い（安全側）
- ルーブリックは**チェック可能な基準**で書く（例:「ベースライン実行記録がある」
  「全修正に対応するテストがある」「out-of-scope のファイル変更が無い」）

## 終了契約（多値 exit・v3）

v2 の exit は 0/1 の二値で、無音終了のため人間がログを見に行く必要があった（human-in-the-loop）。
v3 は終了を 4 値に分け、各経路で通知・台帳記録・loop-result.json 出力を行う:

| exit | status | 意味 | 呼び出し側の扱い |
|---|---|---|---|
| 0 | green | VerifyCommand exit0（+ rubric pass） | 完了。静かに次へ |
| 1 | budget | MaxIterations 到達でまだ red | 上限を上げて**自動再投入**しうる |
| 2 | needs-human | worker が `NEEDS-HUMAN: <理由>` を自己申告（仕様曖昧／破壊的変更の承認／構造的に詰み） | **再投入せず人間にエスカレーション** |
| 3 | limit-paused | usage limit 検出（時間で回復） | 時刻トリガで**自動再開** |

- exit 0/1 は v2 と同一（後方互換）。2/3 は v2 なら exit 1 に潰れていた条件を分離したもの。
  `-ne 0` で失敗判定している既存呼び出し側（night-shift.ps1 等 [not included in this repository]）は 2/3 も従来どおり「失敗」として扱う。
- 判別不能時は**安全側で needs-human (exit 2)** に倒す（人間案件を無限再投入してコスト浪費するより、
  自動回復案件で人間を一度呼ぶ方が安い）。
- worker への注入: 各イテレーションの指示に「仕様が曖昧／破壊的変更の承認が要る／構造的に人間の
  設計判断が必要なら、推測で進めず最終行に `NEEDS-HUMAN: <理由>` を出力して終了」を含める（自動）。

## human-on-the-loop 層（通知・台帳・Skills 三層・v3）

### 成果通知（必要時だけ人間を呼ぶ）
- 全 exit 経路で `~/.claude/scripts/notify-run.ps1`（Discord webhook ラッパー）を best-effort 呼び出し。
  人間はターミナルの赤字を探しに行くのでなく、結果を push で受け取る。
- 起動: `loop-run.ps1 -NotifyWebhook <url>` か、env `LOOP_WEBHOOK_REVIEW`/`LOOP_WEBHOOK_OPS`、
  または Night Shift の `NIGHT_WEBHOOK_REVIEW`/`NIGHT_WEBHOOK_NIGHTSHIFT` を流用。未設定なら静かにスキップ。
- UTF-8 は HttpClient（Invoke-RestMethod は日本語化け）、UA 必須（既定 UA は Cloudflare 403）。
  content は ≤2000 字で分割投稿、204=成功。
- 通知が失敗しても WorkDir の `loop-result.json` が durable に残る（無音終了に逆戻りしない二重化）。

> 出典: Execute Webhook（POST・content・2000字・204）— https://docs.discord.com/developers/resources/webhook
> 出典: Hooks（Notification/Stop/SessionEnd・terminalSequence でデスクトップ通知）— https://code.claude.com/docs/en/hooks
> 出典: Run Claude Code programmatically（--output-format json の total_cost_usd でコスト記録）— https://code.claude.com/docs/en/headless

### run 台帳（非同期バッチレビュー）
- 全ランが `~/.claude/loop-runs.jsonl` に 1 行 JSON で追記される（追記専用・破損耐性・後で集計可能）。
  記録: timestamp/workdir/verify_command/result/iterations/model/spec有無/rubric_verdict/diff_stat。
- 人間は複数 WorkDir を開いて回るのでなく、台帳を朝まとめて非同期レビューできる。
  （digest 整形と毎朝 push は structural ロードマップ側=loop-digest.ps1）

### Skills 三層（VISION / ARCHITECTURE / RULES.md）
- WorkDir に置くと spec.md と並んで各イテレーションに自動注入される。
  ループが「何を(spec)」だけでなく「なぜ(VISION)・どの資産の上に(ARCHITECTURE)・どの掟で(RULES)」を
  毎回参照でき、人間の口頭補正が不要になる。テンプレ: `templates/{VISION,ARCHITECTURE,RULES}.template.md`。
- RULES.md は**チェック可能な箇条書き**で書き grader rubric と連動させる。

### 回帰固定（flywheel を閉じる）
- DISTILL 段で「今回 red→green を分けた根本原因がバグ修正なら、それを再現する最小回帰テストを
  tests/regression/ に追加（spec 駆動なら Regression AC を追記）」を worker に要求。
  失敗が次ランの VerifyCommand（客観ゲート）に自動内包され、trace→diagnose→fix→**回帰固定**→次trace の輪が閉じる。

### 自動トリガ層（dispatch・queue・rank5）
起動の完全手動を解消し DISCOVER を自走化する層。人間はキューに loop.json を積むだけ（=ゴール投入）になり、
起動・反復・失敗対応のトリガから外れる。Night Shift の queue.py を汎用ループ層へ移植したもの。
- **状態機械** `~/.claude/scripts/lib/loop-queue.psm1`: queued/looping/done/failed/needs-human/limit-paused。
  exit code→status（0=done / 1=budget は retry 上限まで自動再投入→超えたら failed / 2=needs-human / 3=limit-paused は resume_at で再開）。
  終端は archive（怠ると計数が詰まる=Night Shift E2E 知見）。RUNNABLE 順は limit-paused 優先→queued。
- **ディスパッチャ** `~/.claude/scripts/loop-dispatch.ps1`: queue を読み can-start→next-pending を loop-run.ps1 で起動、
  exit で status 更新。`-Enqueue <dir>`／`-List`／既定=1巡ドレイン／`-DryRun`（実起動せず計画）／`-Watch -IntervalSeconds`。
  loop-run には `-NotifyWebhook` を委譲（通知は loop-run 側が発火）。
- **宣言** 各 task_dir の `loop.json{prompt,verify_command,max_iterations,model,use_goal,rubric,effort}`。
  テンプレ `templates/loop.template.json`。queue=状態 / loop.json=宣言 と責務分離。
- **trust**: 公式 settings docs に programmatic な trust 事前承認手段は**無い**（2026-06-17 確認）。
  未 trust の WorkDir は起動せず needs-human にして通知（`~/.claude.json` を**読み取りのみ**で確認・書き込まない）。
  `-AssumeTrusted` で明示スキップ可。
- **スケジュール登録** `~/.claude/scripts/register-loop-queue.ps1`（Windows Scheduler に dispatch を N 分間隔で登録、
  `-WhatIf`/`-Unregister`、管理者権限が要る場合あり）。これで Scheduler→dispatch→loop-run の無人サイクルが閉じる。

> 出典: Configure Claude Code（settings に trust の programmatic 承認手段は無いことを確認）— https://code.claude.com/docs/en/settings
> trust 状態の保存場所（`~/.claude.json` の projects.<path>.hasTrustDialogAccepted）は公式 docs 未掲載の観測のため読み取りのみに留める。

### 横断メモリ昇格 (rank6)
- WorkDir ローカルの loop-memory.md で、このリポジトリ非依存の一般規則に行頭 [GLOBAL] タグを付ける（distill 段で自動指示）。
- green 達成時に `promote-loop-memory.ps1` が [GLOBAL] 行を `~/.claude/loop-memory-global.md` へ昇格（dedup・行数上限）。
- 次ランの冒頭で global を read-only consult に注入 → 失敗が WorkDir を越えて次ランの知識に固定され flywheel が閉じる。
- 罠: PS5.1 の Get-Content は BOM 無し UTF-8 を ANSI 誤読 → global は BOM 付き書き込み＋`-Encoding UTF8` 読み（PS5.1 の UTF-8 既知の罠）。

### green 後レビューゲート (rank7)
- `loop-run.ps1 -Review`: VerifyCommand+grader green の後に、独立 read-only サブエージェント（既定 sonnet・
  `~/.claude/loop-reviewer-settings.json`）が本番品質をレビュー。`REVIEW: PASS|BLOCK` をパース。
- BLOCK は **needs-human (exit 2)** に合流（人間にエスカレーション）。worker(作る人) と reviewer(確認する人) を分離。
- 基準は `-ReviewRubric`（既定は組込みの CRITICAL/HIGH: 秘密情報・injection・回帰テスト存在・silent failure 等）。
  テンプレ `templates/review-rubric.template.md`。

### コスト会計・2層キャップ (rank8)
- MaxIterations はイテレーション数の上限でありコスト上限ではない。`claude -p --output-format json` の
  `total_cost_usd` を加算し、`loop-run.ps1 -MaxRunUsd <USD>` 超過でループ即停止（exit 1=budget）。
  cost tracking 時は出力 JSON から本文を取り出して outFile に書き戻すので signal/grader 走査は不変。
- 横断累積: 各ラン終了時に `~/.claude/state/budget-ledger.jsonl` へ追記。`loop-dispatch.ps1 -DailyUsdCap/-MonthlyUsdCap`
  / `fleet-run.ps1 -DailyUsdCap` が起動前に `Assert-BudgetAvailable` で日次/月次キャップを判定し、超過なら新規起動を拒否＋通知。

> 出典: Run Claude Code programmatically（--output-format json の total_cost_usd・per-model cost）— https://code.claude.com/docs/en/headless

### Fleet 並列層 (rank9)
- `fleet-run.ps1 -PlanFile <plan.json>`: ゴールを分解した worker 群を **git worktree で隔離**して並列ループ。
  3 相で共有 .git 競合を避ける:
  - SETUP（直列）: `git worktree add` を順に。各 worktree に loop.json 配置
  - RUN（並列）: 各 worktree で loop-run.ps1 を Start-Process。**全 worker に loop-settings を強制**（-SettingsFile ハードコード＝Web 遮断を全員に継承）
  - AGGREGATE（直列）: 全 green なら統合 worktree に worker ブランチを逐次マージ → `fleet_verify_command` を最終ゲート
- `Stop-Fleet`: 予算超過/timeout/マージ衝突で全 worker を kill（worktree は調査用に保全）。失敗は `~/.claude/state/fleet-regressions.md` に記録。
- Windows のため tmux は使わず Start-Process 並列。既存 JS オーケストレータ（orchestrate-worktrees.js
  [not included in this repository]）にも `enforceLoopSettings` ガード（launcher が --settings+loop-settings
  を含まなければ throw）を追加済み。
- 検証は `-DryRun`（worktree を作らず計画表示）。`plan.json`: `{repo_root, base_branch, fleet_verify_command, workers:[{name,prompt,verify_command,max_iterations}]}`。

## v4: comprehension debt の返済 + secret 衛生（2026-06-27）

ループ工学14ステップ記事（Addy Osmani / Anthropic docs まとめ）と現基盤を突き合わせた結果、
5ビルディングブロック・状態ファイル・MVP・Ralph Wiggum 回避は既に充足〜先行。残るギャップは
記事 Part 3（step11/13/14）に集中していたため v4 で閉じる。

### 非同期レビュー digest（step11 指標 + step13 comprehension debt）
無人ループは `loop-runs.jsonl` に成果を溜めるが、人間がそれを読む導線が無いと
**comprehension debt**（出荷コードと人間の理解の乖離）が複利で増える。`loop-digest.ps1` が
台帳を 1 コマンドで非同期レビュー可能な digest に変換する:
```powershell
powershell -File ~\.claude\scripts\loop-digest.ps1 -Since 7        # 直近7日を要約
powershell -File ~\.claude\scripts\loop-digest.ps1 -Since 1 -NotifyWebhook <url>  # 毎朝 push
powershell -File ~\.claude\scripts\loop-digest.ps1 -Json           # 機械可読（集計オブジェクト）
```
- 算出する**唯一重要な指標**（記事）: **accepted-change rate**（green / 全ラン）と
  **cost per accepted change**（窓内 USD / green 数）。rate < 50% は「ループがレビュー作業を
  生んでいる＝赤字」サインとして WARNING。
- `## needs human`（エスカレ）を先頭に、`## shipped`（green の diff_stat）を列挙 → **差分を spot-check**
  する導線。budget-ledger.jsonl から窓内コストを合算。台帳が空でも落ちない。
- 毎朝の push は `register-loop-queue.ps1` 同様 Scheduler に `loop-digest.ps1 -Since 1 -NotifyWebhook`
  を登録すれば自動化できる。

### secret 衛生（step14: unattended attack surface）
無人ループは worker 生出力（`loop-iter*.out.txt`）と verify 出力 tail（`loop-log.md`）を durable に
残す。worker や test が env/トークンを echo すると、監視されないログに平文の秘密が残る。
`lib/redact-secrets.ps1` の `Protect-Secret` が**ログ書き込みの2境界**（`Write-Log` と out-file 永続化）で
既知のトークン形（PEM秘密鍵 / sk- / ghp_・github_pat_ / AKIA / AIza / xox / JWT / Bearer / `key=value`）を
`[REDACTED:<type>]` に置換する。signal マーカー（NEEDS-HUMAN:/VERDICT:/REVIEW:/usage limit）は温存され
grader/signal 走査は不変。lib 不在でも従来動作（後方互換）。**出荷ロジックには触れない**（ログ境界のみ）。

### 権限の再監査（step14: scope creep）
`loop-settings.json` を最後に編集してから `-ReauditDays`（既定30）日超なら digest が再監査 WARNING を出す。
「テスト時 read-only だった権限に "ついで" の write を足して放置」を機械的に検知する。

### no-progress（空回り）検出（v4.1・記事「knowing when to stop」4つ目のブレーキ）
客観ゲートが red のまま worker が「同じ変更をして同じ結果」を繰り返すと、MaxIterations まで予算を空費する。
`lib/loop-progress.ps1`（`Get-TextHash` / `Update-StallState` 純関数・テスト済み）を loop-run に配線し、
各イテレーション末尾で **baseline コミットからの累積 `git diff` をハッシュ化**、連続同一なら空回りと判定する。
- `loop-run.ps1 -NoProgressLimit <N>`（既定 2、0 で無効）。連続 N+1 回同一 net diff で **needs-human (exit 2)** に
  エスカレ（再投入では自己解決しないため budget でなく human へ）。
- 判定は **git 管理下（baseline あり）のときのみ**有効。非 git は誤検出回避で自動無効。
- 累積 diff（HEAD でなく開始時コミット基準）なので、worker が途中コミットしても・しなくても効く。loop-memory.md 等の
  未追跡アーティファクトは `git diff` に出ないため判定を汚さない。
- 既存の scalar→structural 強制（2 連敗で構造的仮説）と相補的: あちらは「次の一手の質」、こちらは「同一反復の停止」。

### 意図的に作らないもの（記事との差分の正当化）
- **MCP コネクタでループから PR/チケット連携** → Web/push を deny する injection 対策設計を維持。
  「結果を push」は notify-run.ps1 が担う。ループ自身に外向き権限を与えない。
- ~~**community skill のソース監査** → 対象外~~ → **2026-06-28 採用**。NVIDIA SkillSpector を導入し
  `~/.claude/scripts/skill-audit.ps1`（横断スキャン＋ベースライン・ドリフト＋重大度ゲート＋通知）で
  インストール済みスキルを監査（step14b の最後のギャップを充足）。併せて #8 agentsview で全 Claude Code
  セッションのトークン/コストを可観測化（budget-ledger の死角を補完）。（skill-audit / agentsview は別ツールで本リポジトリ非同梱）。

> 出典: Run Claude Code programmatically（--output-format json の total_cost_usd）—
> https://code.claude.com/docs/en/headless
> 「cost per accepted change」「accepted-change rate < 50% は損」「comprehension debt」「security tax」は
> ループ工学記事の概念（Addy Osmani 長文 / Anthropic engineering / AlphaSignal 分析のまとめ。公式 docs
> 未掲載のためサードパーティ参照）。

## モデル割り当て（コンテキスト消費の最適化）

| 役割 | モデル指定 | 実体 / 価格 ($/MTok in/out) | 根拠 |
|---|---|---|---|
| ループ worker（デフォルト） | `opus` | Opus 4.8 / 5 · 25 | 長時間自律ループは最上位 tier（rules/performance.md）。1M ctx・effort 既定 high |
| 数時間級・構造的探索 | `fable` | Fable 5 / 10 · 50 | long-horizon・[structural] な賭け・検証習慣に最も強い。Opus 4.8 の 2 倍額なので「一晩回す」級に限定 |
| /goal evaluator | （自動） | small fast model = Haiku / ほぼ無視できる | 公式: 評価トークンは negligible。変更は `ANTHROPIC_DEFAULT_HAIKU_MODEL` |
| rubric grader | `haiku` | Haiku 4.5 / 1 · 5 | チェック可能基準の判定は小型で十分。独立文脈であることが本質で、モデルサイズではない |
| 可用性フォールバック | `--fallback-model sonnet` | Sonnet 4.6 / 3 · 15 | 無人ループが overload で死なない（そのターンのみ切替） |

**worker を Sonnet に下げない理由**: 記事のベンチでは Sonnet 4.6 はメモリ進行 step 1
（失敗メモ）で止まり、scalar 調整に張り付く傾向 → イテレーション回数が増えて
むしろ高くつく公算。単価ではなく「green までの総トークン」で最適化する。

**Fable 5 を headless で使う際の注意**:
- セーフティ分類器（cybersecurity / biology）に引っかかると、非対話モードでは
  **refusal でターンが終了**する（対話なら Opus 4.8 へ自動フォールバック）。
  セキュリティ系リポジトリのループ worker には `opus` を使う
- CC v2.1.170 以降が必要。エイリアスは `fable`

**コンテキスト消費の設計**:
1. **`-UseGoal` で内側ループ化** — v1 は 1 イテレーション = 1 コールド再起動で、
   毎回コードベース再読込の input トークンを払っていた。内側 /goal なら同一セッションの
   ターン継続になり、プロンプトキャッシュ（自動）が効く
2. **メモリは蒸留して上限管理** — loop-memory.md は 120 行以内。検証出力は末尾 60 行のみ注入
3. **effort で調整** — Opus 4.8 / Fable 5 の既定は `high`。定型的な修正ループは
   `-Effort medium` でトークンを削減（`max` は overthinking 傾向、ループでは使わない）
4. **新トークナイザ** — Fable 5 / Opus 4.7+ は同一テキストで約 +30% トークン。
   単価比較は名目値でなくこの係数込みで行う

> 出典: Models overview（価格・コンテキスト窓・トークナイザ注記）—
> https://platform.claude.com/docs/en/about-claude/models/overview
> 出典: Model configuration（エイリアス・effort・フォールバック・分類器フォールバック）—
> https://code.claude.com/docs/en/model-config
> 出典: プロンプトキャッシュ — https://code.claude.com/docs/en/prompt-caching

## 安全ガード（必須・省略禁止）

1. **専用権限プロファイル** `~/.claude/loop-settings.json` を必ず `--settings` で適用
   - allow: uv / ruff / pytest / ty / git(ローカルのみ) / ls 系のみ
   - deny: WebSearch / WebFetch / curl / git push / .env・credentials 読み書き
   - ループ中の Web アクセス遮断はプロンプトインジェクション対策
     （検索結果や依存 README 経由の指示注入がループでは無人で実行されるため）
   - grader には read-only の `~/.claude/loop-grader-settings.json` を適用
2. **イテレーション上限**（`-MaxIterations`、デフォルト 5）と
   **タイムアウト**（`-TimeoutMinutes`、デフォルト 30。`-UseGoal` 時は 60 以上）を必ず設定。
   `-UseGoal` 時は `-GoalMaxTurns`（条件内の stop 節）も二重の歯止めになる。
   さらに **no-progress 検出**（`-NoProgressLimit`、既定 2）が同一 net diff の連続反復を空回りとして打ち切る（v4.1・上記参照）。
   コスト上限 `-MaxRunUsd` と合わせ、ブレーキは「回数・時間・金額・空回り・客観ゲート」の多層。
3. **`--dangerously-skip-permissions` は使わない**（グローバルルールどおり）
4. ループ対象は **git 管理下のディレクトリのみ**。開始前にコミットしておき、
   失敗時は `git diff` でイテレーションの変更を監査できる状態にする
5. v3 では失敗・要判断は**通知で push される**（exit 1=budget は自動再投入しうる、
   exit 2=needs-human は人間にエスカレーション、exit 3=limit-paused は時刻トリガで自動再開）。
   人間が介入する時は、上限を上げて再実行する前に loop-memory.md の「反証された仮説」から
   systematic な原因を疑う。loop-result.json と loop-runs.jsonl が判断材料。

> 出典: Configure permissions — https://code.claude.com/docs/en/permissions.md
> （--settings によるプロファイル適用、deny は allow より優先）

## アンチパターン

- ❌ 検証コマンド無しのループ（「良くなるまで繰り返して」）→ 終了条件が主観になり暴走
- ❌ `/goal` の evaluator を客観ゲート代わりにする → トランスクリプト判定のみで
  コマンドを実行しない。外側 VERIFY が常に権威
- ❌ worker 自身に採点させる（self-critique）→ 独立コンテキストの grader / evaluator を使う
- ❌ ループ内での依存追加・install の自動許可 → サプライチェーン面が無人化する
- ❌ グローバル settings の緩い allow のままループ → 専用プロファイル必須
- ❌ 1 イテレーションに複数仮説 → 何が効いたか分からなくなる。1 仮説 1 修正
- ❌ scalar 調整の無限連打 → 2 連敗で structural へ（loop-memory.md の仮説履歴で機械的に判断）
- ❌ 失敗メモを書きっぱなし（consult しない・蒸留しない）→ 同じ穴を掘り続ける

## Spec → Test → Loop パイプライン（SDD × TDD × Loop のハイブリッド）

1. **spec.md（契約）**: 入出力型・受け入れ基準(AC)・VerifyCommand・Out of Scope
   — 仕様が真実の源泉。曖昧箇所は `[NEEDS CLARIFICATION]` でユーザーに確認
2. **design.md（設計）**: なぜ・どう・代替案（通常どおり T3 規律）
3. **テストを書く（RED）**: spec の AC を 1 対 1 でテストに翻訳 ← ループのゴール定義
4. **（任意）rubric.md**: テストで表現できない品質基準をチェック可能な形で列挙 ← grader のゴール定義
5. `loop-run.ps1 -VerifyCommand "uv run pytest -q" -UseGoal -RubricFile .\rubric.md` で起動
   （GREEN + PASS まで。spec は自動注入）
6. グリーン後、対話セッションで code-reviewer / security-reviewer にレビューさせる（評価層）
7. 学び（採用仮説・失敗パターン）は loop-memory.md に蒸留済み → メモリ/Vault に還流し、
   spec の AC チェックボックスを締めて完了（記憶層）

git リポジトリでの本格的な機能開発には GitHub 公式の Spec Kit
（`/speckit.specify` → `/speckit.plan` → `/speckit.tasks` → `/speckit.implement`）も併用可。
> 出典: Spec Kit — https://github.com/github/spec-kit（Claude Code 公式対応）

## v4.2: Fable 5 公式プロンプティング知見の差分取り込み(2026-07-02)

公式「Prompting Claude Fable 5」+ 関連調査メモ（非公開）のうち、
既存機構(客観ゲート・grader・no-progress・フォールバック)と**重複しない差分のみ**:

1. **証拠付き進捗報告(worker 注入文言に追加)** — 長時間ランの指示に「報告前に各主張を本セッションの
   ツール結果と突合し、証拠を指せる作業のみ報告せよ」を含める。Anthropic 社内テストで虚偽ステータス
   報告をほぼ根絶。外側 VERIFY と相補(あちらは終了判定、こちらは途中報告の真実性)。
2. **間隔付き自己検証** — 数時間級ランでは「N イテレーションごとに新鮮な文脈のサブエージェントで
   spec に対して検証せよ」を指示に含める(公式: fresh-context verifier は self-critique に優る。
   既存 grader は green 後のみ起動のため、red 継続中の中間検証を補完する)。
3. **過剰整備ガード** — Fable/高 effort worker は要求外のリファクタ・防御的コードを足しがち(この世代の
   新失敗モード)。「タスクが要求する以上の抽象化・エラー処理・将来対応を入れるな」を worker 指示の
   定型に追加し、rubric の out-of-scope 基準と連動させる。
4. **運用状況(2026-07-01 時点)** — Fable 5 は 6/12〜7/1 輸出規制で停止→新分類器付きで再デプロイ。
   一部タスクは Opus 4.8 へ自動フォールバックされるため「fable 指定 = Fable 応答」を前提にしない。

> 出典: Prompting Claude Fable 5 — https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-fable-5
> 出典: Redeploying Claude Fable 5 — https://www.anthropic.com/news/redeploying-fable-5

## v2 の出典まとめ

- Keep Claude working toward a goal (/goal) — https://code.claude.com/docs/en/goal
- Model configuration — https://code.claude.com/docs/en/model-config
- Models overview — https://platform.claude.com/docs/en/about-claude/models/overview
- Run Claude Code programmatically — https://code.claude.com/docs/en/headless.md
- Configure permissions — https://code.claude.com/docs/en/permissions.md
- Lance Martin "Designing loops with Fable 5"（X 投稿。verifier サブエージェント優位・
  メモリ進行モデル・structural vs scalar は本記事に基づく。公式 docs 未掲載の知見のため
  サードパーティ（Anthropic 社員の一次発信）を参照）
