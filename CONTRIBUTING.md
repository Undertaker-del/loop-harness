# Contributing

Issues and PRs are welcome.

## Development setup

No build step. Clone the repo and edit the `.ps1`/`.psm1` files directly with any editor. To run a loop against a real workdir while developing, point `-SettingsFile` at `settings/loop-settings.json` in your checkout (see [README.md Quickstart](README.md#quickstart)).

## Running the tests

There is no single test runner script — each library/script has a standalone, self-contained `*.tests.ps1` file (a small hand-rolled PS 5.1 assertion harness, not Pester). Every test file prints `PASS`/`FAIL` per case and exits with the failure count (`0` = all green).

Run one file directly:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\lib\redact-secrets.tests.ps1
```

Run all of them and fail on the first non-zero exit:

```powershell
Get-ChildItem -Recurse -Filter *.tests.ps1 scripts | ForEach-Object {
    Write-Host "== $($_.FullName) ==" -ForegroundColor Cyan
    powershell -NoProfile -ExecutionPolicy Bypass -File $_.FullName
    if ($LASTEXITCODE -ne 0) { throw "$($_.Name) FAILED ($LASTEXITCODE failure(s))" }
}
```

The current suites: `scripts/lib/loop-queue.tests.ps1`, `scripts/lib/redact-secrets.tests.ps1`, `scripts/lib/loop-progress.tests.ps1`, `scripts/lib/budget-ledger.tests.ps1`, `scripts/lib/promote-loop-memory.tests.ps1`, `scripts/loop-digest.tests.ps1`. **All must be green before a PR is merged.**

## Branch / PR workflow

1. Fork, branch off `main`.
2. Keep changes surgical — this harness is deliberately small; avoid adding abstraction or config surface a change doesn't need.
3. Add or update a `*.tests.ps1` case for any behavior change in `scripts/lib/` (TDD: write the failing assertion first).
4. Run the full test loop above before opening the PR.
5. Describe *why* the change is needed, not just what changed — this repo cares about failure-mode reasoning (see the "Why it exists" section of [README.md](README.md)).

## Code style

- **PowerShell 5.1 compatible.** No PowerShell 7-only syntax (e.g. ternary `? :`, `??`). Test with `[System.Management.Automation.Language.Parser]::ParseFile()` if unsure a construct parses under 5.1.
- **UTF-8 with BOM for any file containing Japanese content** (`.ps1`/`.psm1`/`.md` under `docs/`). PS 5.1's default file reads treat BOM-less UTF-8 as ANSI, which corrupts non-ASCII text. `[IO.File]::WriteAllText(path, text, (New-Object System.Text.UTF8Encoding($true)))` is the pattern used throughout — reuse it, don't use `Out-File -Encoding utf8` for anything that will be read back with `Get-Content` (no explicit `-Encoding`).
- No new dependencies without discussion — the harness intentionally shells out to `git`, `claude`, and whatever your `-VerifyCommand` is, and nothing else.
- Do not loosen the `deny` lists in `settings/*.json` as a side effect of an unrelated change. If a PR needs to change loop permissions, say so explicitly in the PR description.

## Reporting issues

Include: the exact command you ran, the PowerShell version (`$PSVersionTable.PSVersion`), the relevant `loop-log.md` / `loop-result.json` excerpt (redact anything sensitive — the loop's own redaction only covers what it recognizes, not everything), and whether the issue reproduces with `-DryRun` (for `loop-dispatch.ps1` / `fleet-run.ps1`).

## Using Claude Code

This repo ships a [`CLAUDE.md`](CLAUDE.md) with the context an agent needs to work on it directly (test commands, conventions above). If you're using Claude Code to prepare a PR, let it run the test loop from this file before you open it.
