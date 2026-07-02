# rubric — grader 用の品質基準 (loop-run.ps1 -RubricFile が使う)

> VerifyCommand が green になった後に、独立 read-only grader (haiku) がこの基準で判定する。
> **チェック可能**な基準で書く。FAIL 理由は次イテレーションへ注入される。

## チェック基準
- [ ] ベースライン (修正前) の検証結果が loop-log.md に記録されている
- [ ] 全ての修正が spec の AC にトレースでき、Out of Scope のファイル変更が無い
- [ ] 今回修正した不具合に対応する回帰テストが tests/regression/ にある (flywheel: 失敗を客観ゲートに固定)
- [ ] 1 イテレーション 1 仮説 1 修正で、要求外のリファクタが混ざっていない
- [ ] loop-memory.md が distill されている (汎用規則は [GLOBAL] タグ付き)

## 出力 (厳守)
各基準の判定を箇条書きした後、最終行を必ず次のどちらかにする:
VERDICT: PASS
VERDICT: FAIL — <満たされていない基準と理由を 1 行で>
