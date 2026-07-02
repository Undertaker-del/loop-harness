# loop-harness

**Stack:** PowerShell 5.1+ (Windows) | **No build step, no package manager**

## What this repo is

A PowerShell harness for running Claude Code (`claude -p`) in autonomous, unattended loops with objective exit gates (a verify command you control, not the agent's self-report). Core: `scripts/loop-run.ps1`. Around it: independent rubric grading, a queue + dispatcher for hands-off triggering, a git-worktree fleet runner for parallel workers, cost caps, secret redaction, and Discord notifications. Full design rationale: [docs/loop-engineering.md](docs/loop-engineering.md). User-facing quickstart: [README.md](README.md).

## Running the tests

No unified test runner — each file is standalone (hand-rolled PS 5.1 assertion harness, prints `PASS`/`FAIL`, exits with failure count).

```powershell
# one file
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\lib\redact-secrets.tests.ps1

# all of them (fails fast on first non-green suite)
Get-ChildItem -Recurse -Filter *.tests.ps1 scripts | ForEach-Object {
    powershell -NoProfile -ExecutionPolicy Bypass -File $_.FullName
    if ($LASTEXITCODE -ne 0) { throw "$($_.Name) FAILED" }
}
```

Suites: `scripts/lib/loop-queue.tests.ps1`, `scripts/lib/redact-secrets.tests.ps1`, `scripts/lib/loop-progress.tests.ps1`, `scripts/lib/budget-ledger.tests.ps1`, `scripts/lib/promote-loop-memory.tests.ps1`, `scripts/loop-digest.tests.ps1`. All must be green before merging.

## Architecture

```
scripts/
  loop-run.ps1              # core: outer verify loop, grader, reviewer, cost tracking
  loop-dispatch.ps1          # drains ~/.claude/loop-queue.json, launches loop-run.ps1
  fleet-run.ps1               # parallel workers in git worktrees, aggregate verify
  loop-digest.ps1              # summarizes loop-runs.jsonl into a review digest
  notify-run.ps1                # Discord webhook helper (best-effort)
  register-loop-queue.ps1        # registers loop-dispatch.ps1 as a Windows Scheduler task
  promote-loop-memory.ps1         # promotes [GLOBAL]-tagged loop-memory.md lines cross-run
  lib/
    loop-queue.psm1            # queue state machine (queued/looping/done/failed/needs-human/limit-paused)
    redact-secrets.ps1         # Protect-Secret: scrubs known credential shapes at log boundaries
    loop-progress.ps1          # Get-TextHash / Update-StallState: no-progress (spinning) detection
    budget-ledger.ps1          # per-run + cross-run USD cost tracking/caps
docs/loop-engineering.md   # deep operations guide (Japanese) — the source this was extracted from
settings/                  # least-privilege --settings profiles (worker / grader / reviewer)
templates/                 # spec.md, VISION/ARCHITECTURE/RULES.md, loop.json, rubric templates
```

Data flow: `loop-run.ps1` shells out to `claude -p` per iteration (or one `/goal`-driven invocation with `-UseGoal`), runs `-VerifyCommand` outside the agent, optionally grades/reviews with independent `claude -p` sub-agents on separate read-only settings profiles, writes `loop-result.json` + appends to `loop-runs.jsonl`, and best-effort notifies via `notify-run.ps1`. `loop-dispatch.ps1` and `fleet-run.ps1` are thin orchestration layers on top of the same `loop-run.ps1` core.

## Key files

- `scripts/loop-run.ps1` — read this first; everything else calls into or wraps it
- `scripts/lib/loop-queue.psm1` — state machine; `loop-dispatch.ps1` is a thin launcher over it
- `scripts/lib/redact-secrets.ps1` — the only place credential-shaped strings get scrubbed
- `settings/loop-settings.json` — the permission profile every worker runs under
- `docs/loop-engineering.md` — why each mechanism exists, model selection rationale, anti-patterns

## Configuration

See [.env.example](.env.example): `LOOP_WEBHOOK_REVIEW` / `LOOP_WEBHOOK_OPS` (Discord notification webhooks), plus legacy `NIGHT_WEBHOOK_*` fallback aliases. None are required to run a loop. Do **not** set `ANTHROPIC_API_KEY` / `ANTHROPIC_AUTH_TOKEN` / Bedrock / Vertex env vars — `loop-run.ps1` refuses to launch on a metered auth path by design.

## Conventions

- **PowerShell 5.1 compatible** — no PS7-only syntax. This is a hard constraint, not a style preference: the scripts target Windows PowerShell 5.1, and constructs like `? :` / `??` / `??=` will break at parse time for users on 5.1.
- **UTF-8 with BOM** for any file containing Japanese content (most `.ps1`/`.psm1`, `docs/loop-engineering.md`). PS 5.1 misreads BOM-less UTF-8 as ANSI. Write with `[IO.File]::WriteAllText(path, text, (New-Object System.Text.UTF8Encoding($true)))`; read with `Get-Content -Raw -Encoding UTF8` when round-tripping.
- Keep changes surgical — don't loosen `settings/*.json` deny lists as a side effect of an unrelated change.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).
