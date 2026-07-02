---
name: Bug report
about: Something broke or behaved unexpectedly
labels: bug
---

**Environment**
- Windows version:
- PowerShell version (`$PSVersionTable.PSVersion`):
- Claude Code CLI version (`claude --version`):
- git available in the WorkDir? (yes/no):

**Which script / stage**
(e.g. loop-run.ps1 iteration, grader, dispatcher, fleet SETUP/RUN/AGGREGATE, digest)

**What happened**
Exact command line (redact paths/prompts as needed), observed behavior, and the relevant tail of `loop-log.md` / `loop-result.json`. Please redact anything sensitive — note that worker logs are already secret-redacted at write time, but your prompt text is not.

**What you expected**

**Exit code observed** (0 green / 1 budget / 2 needs-human / 3 limit-paused / other)
