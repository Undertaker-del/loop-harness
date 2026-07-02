# loop-harness

A battle-tested PowerShell harness for running Claude Code in autonomous, unattended loops — with objective exit gates instead of "trust the agent said it's done."

## What it is

`loop-run.ps1` wraps `claude -p` in an outer verification loop: it runs your prompt, then runs a **verify command you control** (tests, linter, build — anything with an exit code), and only stops when that command is green, a budget is exhausted, or the loop explicitly needs a human. The agent's own "I'm done" claim is never the exit condition — an objective command outside the agent is.

Around that core there's a full unattended-operations layer: a rubric grader for quality (not just correctness), a queue + dispatcher for hands-off triggering, a fleet runner for parallel workers in isolated git worktrees, cost caps, secret redaction at every log boundary, and Discord notifications so you find out about a stuck loop from your phone instead of a terminal you forgot was open.

## Why it exists

Most "let the agent loop" setups fail in one of three ways: they never stop (no objective gate), they stop silently on any failure (so you have to go find out what happened), or they run unattended with the same broad permissions you'd use in an interactive session (which is an open door for prompt injection from search results or a dependency's README). This harness is built around fixing those three failure modes directly:

- **Multi-valued exit contract.** Exit code is not pass/fail. It's `0 green` (verify + rubric passed), `1 budget` (iteration cap reached, still red — safe to auto-retry with a higher cap), `2 needs-human` (the worker self-declared `NEEDS-HUMAN: <reason>`, or a review gate blocked, or the same diff repeated itself — never auto-retried), `3 limit-paused` (usage limit hit — resumable on a timer). Callers that only check `-ne 0` still see all of these as "not green," but the dispatcher and queue state machine act on the distinction.
- **No-progress (spinning) detection.** Each iteration hashes the cumulative `git diff` from the run's baseline commit. N consecutive identical hashes means the worker is repeating itself, and the loop escalates to `needs-human` instead of burning the rest of the iteration budget.
- **Independent grading.** A worker should not be the one to decide its own work is done. After the verify command is green, an independent `claude -p` sub-agent (default: a small, cheap model, read-only settings profile) grades against a rubric and must end its output with `VERDICT: PASS` or `VERDICT: FAIL — <reason>`. A missing verdict line fails closed. An optional second reviewer gate (`-Review`) does the same for production-quality concerns (hardcoded secrets, silent failures, missing regression tests) and BLOCKs escalate to `needs-human` too.
- **Secret redaction at log boundaries.** Worker output and verify-command tail get written to disk unattended (`loop-log.md`, `loop-iter*.out.txt`). If a test or the worker echoes a token, `lib/redact-secrets.ps1` scrubs known credential shapes (PEM keys, `sk-`/`sk-ant-`/`ghp_`/`github_pat_`/`AKIA`/`AIza`/`xox`/JWTs/`key=value`) at the point of write. Signal markers (`NEEDS-HUMAN:`, `VERDICT:`, `REVIEW:`) are never touched, so redaction can't break the loop's own control flow.
- **Cost caps, not just iteration caps.** `-MaxIterations` bounds iteration count, not spend. `-MaxRunUsd` reads `total_cost_usd` out of `claude -p --output-format json` and stops the loop mid-run if a single run gets expensive. A separate cross-run ledger (`lib/budget-ledger.ps1`) backs daily/monthly caps on the dispatcher and fleet runner, so a queue of tasks can't quietly run up a bill overnight.
- **Fleet parallelism via git worktrees.** `fleet-run.ps1` decomposes a goal into workers, gives each one an isolated `git worktree` (so parallel workers can't collide on the same working tree), runs `loop-run.ps1` in each with the safety settings profile hard-coded (every worker inherits the same web-access denial — no exceptions per worker), then merges all-green branches into an integration worktree and runs a final aggregate verify command.

## Quickstart

**Prerequisites:** Windows, PowerShell 5.1+, [Claude Code CLI](https://code.claude.com) (`claude` on PATH and authenticated), and `git` (required for baseline diffing / no-progress detection / fleet worktrees — loops still run without it, but no-progress detection auto-disables outside a git repo).

```powershell
git clone https://github.com/undertaker-del/loop-harness.git
cd loop-harness
```

The scripts default to reading settings from `%USERPROFILE%\.claude\loop-settings.json` unless you pass `-SettingsFile` explicitly. Either copy the profiles there, or always pass the path from the repo:

```powershell
powershell -File scripts\loop-run.ps1 `
  -WorkDir       "C:\path\to\your\repo" `
  -Prompt        "fix the failing tests in src/" `
  -VerifyCommand "your test command, e.g. pytest -q" `
  -SettingsFile  ".\settings\loop-settings.json" `
  -MaxIterations 5
```

Each iteration is logged to `<WorkDir>\loop-log.md`; the terminal state is written to `<WorkDir>\loop-result.json`. Add `-RubricFile .\templates\rubric.template.md` (copy and edit it first) for the independent grader, or `-UseGoal` to run each iteration as an inner `/goal` loop in a single `claude -p` invocation instead of one cold restart per iteration.

For the full option reference (queue/dispatch, fleet, digest, notifications, memory promotion, model selection rationale) see **[docs/loop-engineering.md](docs/loop-engineering.md)** — the deep operations guide this harness was built from.

## Safety

The loop only ever runs with a dedicated, least-privilege permissions profile passed via `--settings`:

| Profile | Used by | Shape |
|---|---|---|
| `settings/loop-settings.json` | worker (`-SettingsFile`) | allow: your test/lint/build tools + local git read/write, no push; deny: `WebSearch`/`WebFetch`/`curl`/`wget`, `git push`, `git reset --hard`/`clean -f`/`checkout .`, reads/writes of `.env`/`credentials.json`/`*.pem`/`*.key`, `env`/`printenv` |
| `settings/loop-grader-settings.json` | rubric grader (`-GraderSettingsFile`) | read-only: `Read`/`Glob`/`Grep`/`git status`/`git diff`/`git log` only; `Write`/`Edit`/`WebSearch`/`WebFetch` all denied |
| `settings/loop-reviewer-settings.json` | production reviewer (`-ReviewSettings`) | same read-only shape as the grader profile |

**Why web access is denied inside loops:** an unattended loop that can read a search result or a dependency's README and also has write/exec access is a prompt-injection path with nobody watching. Denying `WebSearch`/`WebFetch`/`curl`/`wget`/`Invoke-WebRequest` closes that door; anything the loop needs to communicate outward goes through `notify-run.ps1` (a fixed-shape Discord webhook call), never through the agent's own tool calls. `fleet-run.ps1` hard-codes `-SettingsFile` for every worker process so this can't be loosened per-worker.

`loop-run.ps1` also refuses to launch `claude -p` at all if it detects a metered-billing auth path (`ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, Bedrock/Vertex env flags, or an `apiKeyHelper` in the applied settings file) — an unattended loop should only ever run on a flat-rate subscription, never pay-per-token API billing, since a runaway loop on a metered key is an unbounded bill.

## Architecture

```
+----------------------------------------------------------+
| loop-run.ps1 (outer loop, PowerShell)                     |
|                                                            |
|  VERIFY (objective) --red--> claude -p (one iteration)     |
|    ^                            |  +- -UseGoal: inner      |
|    |                            |  |   /goal loop           |
|    |                            |  +- loop-memory.md        |
|    |                            |     consult / distill     |
|    +---- GRADER (independent, --green--+                   |
|          optional rubric)                                  |
|                                                            |
|  green + grader pass -> exit 0    budget exhausted -> exit 1|
|  NEEDS-HUMAN self-declared / stalled diff -> exit 2         |
|  usage limit hit -> exit 3 (resumable)                      |
+----------------------------------------------------------+
        |                                  |
        v                                  v
 loop-result.json (durable)      notify-run.ps1 (Discord, best-effort)
 loop-runs.jsonl (append log)


 loop-dispatch.ps1  --drains-->  loop-queue.psm1 (state machine)
        |                          queued/looping/done/failed/
        +--launches--> loop-run.ps1   needs-human/limit-paused
                        (per queued task_dir + its loop.json)

 fleet-run.ps1  --SETUP(serial)-->  git worktree per worker
                --RUN(parallel)-->  loop-run.ps1 per worktree (settings forced)
                --AGGREGATE(serial)-> merge all-green branches -> fleet_verify_command

 loop-digest.ps1  --summarizes-->  loop-runs.jsonl + budget-ledger.jsonl
                                    (accepted-change rate, cost/accepted change)
```

`scripts/lib/` holds the pure/testable pieces the scripts above dot-source: the queue state machine, secret redaction, no-progress hashing, and the cost ledger — each with a companion `*.tests.ps1`.

## Using with Claude Code

This repo includes a [`CLAUDE.md`](CLAUDE.md) with the context Claude Code needs to work on the harness itself (test commands, PS 5.1 conventions, file layout).

```bash
claude    # reads CLAUDE.md automatically
```

The harness is CLI-agnostic in principle (it just needs something that can run `-p <prompt>` headlessly and return an exit code), but every script currently shells out to `claude` by name — swapping in another CLI means touching the `Invoke-Claude` call sites in `scripts/loop-run.ps1`, `scripts/loop-dispatch.ps1`, and `scripts/fleet-run.ps1`.

## License

MIT — see [LICENSE](LICENSE)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

---

# loop-harness（日本語）

無人で自律的に回す Claude Code ループのための、実運用で鍛えられた PowerShell ハーネス。「エージェントが完了したと言ったから信じる」ではなく、**客観的な終了ゲート**でループを止める。

## これは何か

`loop-run.ps1` は `claude -p` を外側の検証ループで包む。プロンプトを実行し、次に**あなたが指定した検証コマンド**（テスト・リンタ・ビルド — exit code を返すものなら何でもよい）を実行し、それが green になるか、予算が尽きるか、人間の判断が必要と明示的にエスカレーションされるまでしか止まらない。エージェント自身の「完了しました」という自己申告は決して終了条件にならない — 常にエージェントの外側にある客観コマンドが判定する。

その核の周りに、無人運用のための一式が揃っている: 正確さだけでなく品質を見る独立採点者 (grader)、手放しで起動する queue + dispatcher、git worktree で隔離した並列ワーカーを動かす fleet runner、コスト上限、全てのログ書き込み境界での秘密情報レダクション、そして「ターミナルを閉じ忘れて気づかない」ではなく Discord 通知でスタックに気づける仕組み。

## なぜ存在するか

「エージェントにループさせる」構成の多くは 3 通りの失敗をする: 終わらない（客観ゲートが無い）、何かあると無言で止まる（結果を見に行かないと分からない）、対話セッションと同じ広い権限のまま無人で走る（検索結果や依存ライブラリの README 経由のプロンプトインジェクションに対して無防備）。本ハーネスはこの 3 つの失敗モードを直接潰す設計になっている:

- **多値の終了契約** — exit code は成功/失敗の二値ではない。`0 green`（検証+ルーブリック通過）／`1 budget`（イテレーション上限到達、まだ red — 上限を上げて自動再投入してよい）／`2 needs-human`（worker が `NEEDS-HUMAN: <理由>` を自己申告、またはレビューゲートが BLOCK、または同じ diff の繰り返し — 自動再投入しない）／`3 limit-paused`（usage limit — 時間で再開可能）。`-ne 0` としか見ない呼び出し側にも全て「非 green」に見えるが、dispatcher と queue の状態機械はこの区別で動く。
- **no-progress（空回り）検出** — 各イテレーションでベースラインコミットからの累積 `git diff` をハッシュ化し、連続 N 回同一なら worker が同じことを繰り返していると判断して `needs-human` にエスカレーションする（予算を最後まで空費しない）。
- **独立採点** — worker が自分の成果を自分で完了と判定すべきではない。検証コマンドが green になった後、独立した `claude -p` サブエージェント（既定は小型・安価なモデル、read-only 権限プロファイル）がルーブリックに沿って採点し、出力の最終行を必ず `VERDICT: PASS` か `VERDICT: FAIL — <理由>` にする。VERDICT 行が無ければ安全側で FAIL 扱いになる。任意の第二レビューゲート (`-Review`) は本番品質（ハードコードされた秘密情報・silent failure・回帰テスト欠如など）を同様に判定し、BLOCK は同じく `needs-human` に合流する。
- **ログ書き込み境界での秘密情報レダクション** — worker の出力と検証コマンドの出力末尾は無人のままディスクに残る (`loop-log.md`、`loop-iter*.out.txt`)。テストや worker がトークンを echo しても、`lib/redact-secrets.ps1` が既知のトークン形（PEM 鍵・`sk-`/`sk-ant-`/`ghp_`/`github_pat_`/`AKIA`/`AIza`/`xox`/JWT・`key=value`）を書き込み時点で置換する。`NEEDS-HUMAN:`／`VERDICT:`／`REVIEW:` などのシグナルマーカーは温存されるため、レダクションがループ自身の制御フローを壊すことはない。
- **イテレーション上限だけでなくコスト上限** — `-MaxIterations` は回数の上限でありコストの上限ではない。`-MaxRunUsd` は `claude -p --output-format json` の `total_cost_usd` を見て、1 ラン単位で予算超過なら即座に止める。横断的な台帳 (`lib/budget-ledger.ps1`) が dispatcher と fleet runner の日次/月次キャップを支え、キューに積んだタスク群が一晩で気づかぬうちに高額請求になることを防ぐ。
- **git worktree による fleet 並列化** — `fleet-run.ps1` はゴールを worker 群に分解し、各 worker に隔離された `git worktree` を与え（並列 worker が同じ作業ツリーで衝突しない）、安全設定プロファイルを強制した状態で各 worktree に `loop-run.ps1` を起動し（全 worker が同一の Web 遮断を継承し、worker ごとに緩めることはできない）、全 green なら統合 worktree にマージして最終的な集約検証コマンドを実行する。

## クイックスタート

**前提**: Windows・PowerShell 5.1 以降・[Claude Code CLI](https://code.claude.com)（`claude` が PATH 上にあり認証済み）・`git`（ベースライン diff / no-progress 検出 / fleet worktree に必要。無くてもループ自体は動くが no-progress 検出は git 管理下でなければ自動的に無効化される）。

```powershell
git clone https://github.com/undertaker-del/loop-harness.git
cd loop-harness
```

各スクリプトは既定で `%USERPROFILE%\.claude\loop-settings.json` から設定を読む（`-SettingsFile` を明示しない場合）。プロファイルをそこにコピーするか、常にリポジトリ内のパスを明示的に渡すこと:

```powershell
powershell -File scripts\loop-run.ps1 `
  -WorkDir       "C:\path\to\your\repo" `
  -Prompt        "src/ の失敗しているテストを直して" `
  -VerifyCommand "検証コマンド（例: pytest -q）" `
  -SettingsFile  ".\settings\loop-settings.json" `
  -MaxIterations 5
```

各イテレーションは `<WorkDir>\loop-log.md` に記録され、終了状態は `<WorkDir>\loop-result.json` に書かれる。独立採点者を使うには `-RubricFile .\templates\rubric.template.md`（コピーして編集）を、コールド再起動のたびに全文再読込するコストを避けたい場合は `-UseGoal` を追加する（1 回の `claude -p` 起動内で内側 `/goal` ループとして完了まで回す）。

オプションの全リファレンス（queue/dispatch・fleet・digest・通知・メモリ昇格・モデル選定の根拠）は本ハーネスの元になった運用ガイド **[docs/loop-engineering.md](docs/loop-engineering.md)** を参照。

## 安全性

ループは常に `--settings` で渡す専用の最小権限プロファイルの下でのみ動く（英語版の表を参照）。**ループ内で Web アクセスを遮断する理由**: 検索結果や依存ライブラリの README を読める上に書き込み・実行権限も持つ無人ループは、誰も見ていないプロンプトインジェクション経路になる。`WebSearch`/`WebFetch`/`curl`/`wget`/`Invoke-WebRequest` を deny することでこの経路を塞ぎ、ループが外部に伝える必要のあることは全て `notify-run.ps1`（形の決まった Discord webhook 呼び出し）を経由させ、エージェント自身のツール呼び出しには一切通させない。`fleet-run.ps1` は全 worker プロセスに対して `-SettingsFile` をハードコードするため、worker ごとに緩めることはできない。

`loop-run.ps1` は metered-billing な認証経路（`ANTHROPIC_API_KEY`／`ANTHROPIC_AUTH_TOKEN`／Bedrock・Vertex の env フラグ、適用中の settings ファイル内の `apiKeyHelper`）を検出した場合、そもそも `claude -p` を起動しない。無人ループは定額サブスクリプションでのみ動くべきで、従量課金 API キーでは暴走ループが青天井の請求になりうるため。

## ライセンス

MIT — [LICENSE](LICENSE) を参照

## コントリビュート

[CONTRIBUTING.md](CONTRIBUTING.md) を参照。
