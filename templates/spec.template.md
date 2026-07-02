# spec.md — 仕様契約(Specification Contract)

> SDD 原則: 仕様が真実の源泉(Specifications don't serve code—code serves specifications)。
> WHAT と WHY を書く。HOW(技術選択・実装方針)は design.md に書く。
> 曖昧な箇所は推測で埋めず `[NEEDS CLARIFICATION: 質問]` を残し、実装前にユーザーに確認する。

## 1. ユーザーストーリー(WHAT / WHY)

- As a <誰が>, I want <何を>, so that <なぜ>.

## 2. 入出力契約(型)

| 項目 | 型 / 形式 | 制約・不変条件 |
|---|---|---|
| 入力 | 例: `list[dict]` / CSV(列: id,text) | 例: 空リスト許容、text は UTF-8 |
| 出力 | 例: `dict[str, float]` / JSON | 例: スコアは 0.0〜1.0、キー欠損なし |

- 不変条件(常に成り立つこと):
- エラー時の振る舞い(例外型 / 戻り値 / メッセージ):

## 3. 受け入れ基準(Acceptance Criteria — 全て検証可能な形で)

<!-- 各基準は「テストに翻訳できる文」で書く。形容詞(速い・きれい)禁止、数値と具体例で -->

- [ ] AC-1: <入力 X を与えたとき出力 Y になる>
- [ ] AC-2: <境界値 Z でエラー E が送出される>
- [ ] AC-3: <性能: N 件を T 秒以内>(該当する場合のみ)

## 4. 検証方法(Verify — ループの終了条件)

```
VerifyCommand: uv run pytest tests/ -q
```

<!-- これがそのまま loop-run.ps1 の -VerifyCommand になる。
     ノートブック/ドキュメント等テスト不能な成果物は、代替検証(実行手順+期待出力+チェックリスト)をここに書く -->

## 5. Out of Scope(やらないこと)

- <誘惑される拡張をここに明記>

## 6. 未確定事項

- [NEEDS CLARIFICATION: ]

---
*Constitution(統治原則)は ~/.claude/CLAUDE.md + rules/ が兼ねる(Test-First, 最小実装, Surgical edit, ハードコード禁止)。本ファイルで再掲しない。*
