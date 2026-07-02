# review-rubric — green 後の独立レビュー基準 (loop-run.ps1 -Review が使う)

> green (VerifyCommand + grader PASS) の後に、独立した read-only サブエージェントが
> この基準で本番品質をレビューする。BLOCK は needs-human (exit 2) に合流する。
> **チェック可能**な基準で書く (worker の自己申告でなく、ファイル・git diff を読んで判定)。

## CRITICAL (1つでも該当なら BLOCK)
- [ ] ハードコードされた秘密情報 (API キー・パスワード・トークン) が無い
- [ ] ユーザー入力を扱う箇所で injection 対策 (パラメータ化クエリ・サニタイズ) がある
- [ ] 認証・認可のバイパスが無い
- [ ] テストを通すためだけのハードコード・本番コードへのテスト用分岐が無い

## HIGH (該当なら原則 BLOCK・軽微なら理由を添えて PASS)
- [ ] 今回修正した不具合に対応する回帰テストが tests/regression/ (または spec の Regression AC) にある
- [ ] エラーが握り潰されていない (silent failure が無い)
- [ ] 変更が spec の AC にトレースでき、Out of Scope の改変が無い
- [ ] 関数 <50 行・ファイル <800 行・ネスト <4 段 を大きく逸脱していない

## 出力 (厳守)
各基準の判定を箇条書きした後、最終行を必ず次のどちらかにする:
REVIEW: PASS
REVIEW: BLOCK — <該当した CRITICAL/HIGH と理由を 1 行で>
