# loop-queue.tests.ps1 - 状態機械のユニットテスト (PS5.1 自前ハーネス, TDD)
# 期待: 全 PASS で exit 0。失敗数を exit code に返す。
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'loop-queue.psm1') -Force

$script:fail = 0
function Assert([bool]$cond, [string]$name) {
    if ($cond) { Write-Host "PASS: $name" -ForegroundColor Green }
    else { Write-Host "FAIL: $name" -ForegroundColor Red; $script:fail++ }
}
$now = [datetime]'2026-06-17T01:00:00'
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ("lqtest_" + (Get-Random))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null

# --- save/load round-trip + idempotent add
$q = New-LoopQueue
Assert ((Add-LoopTask -Queue $q -Id 'a' -TaskDir 'C:\t\a' -Now $now) -eq $true) 'add new returns true'
Assert ((Add-LoopTask -Queue $q -Id 'a' -TaskDir 'C:\t\a' -Now $now) -eq $false) 'add dup returns false (idempotent)'
$qfile = Join-Path $tmpRoot 'q.json'
Save-LoopQueue -Queue $q -Path $qfile
$q2 = Get-LoopQueue -Path $qfile
Assert ($q2.tasks.Count -eq 1) 'roundtrip 1 task'
Assert ($q2.tasks[0].status -eq 'queued') 'new task is queued'

# --- next pending / looping not pending / can-start cap
$t = Get-NextPendingTask -Queue $q2 -Now $now
Assert ($t -and $t.id -eq 'a') 'next returns queued task'
Set-TaskStatus -Queue $q2 -Id 'a' -Status 'looping' -Now $now | Out-Null
Assert ($null -eq (Get-NextPendingTask -Queue $q2 -Now $now)) 'looping is not pending'
Assert ((Get-RunningCount -Queue $q2) -eq 1) 'running count = 1'
Assert ((Test-CanStart -Queue $q2 -MaxConcurrent 1) -eq $false) 'cannot start at concurrency cap'
Assert ((Test-CanStart -Queue $q2 -MaxConcurrent 2) -eq $true) 'can start under cap'

# --- invalid status throws
$threw = $false
try { Set-TaskStatus -Queue $q2 -Id 'a' -Status 'bogus' -Now $now } catch { $threw = $true }
Assert $threw 'invalid status throws'

# --- exit 0 -> done
Update-StatusByExit -Queue $q2 -Id 'a' -ExitCode 0 -Now $now | Out-Null
Assert ((Get-QueueTask -Queue $q2 -Id 'a').status -eq 'done') 'exit 0 -> done'

# --- exit 1: retry until max then failed (MaxRetries=2)
$q3 = New-LoopQueue; Add-LoopTask -Queue $q3 -Id 'b' -TaskDir 'C:\t\b' -Now $now | Out-Null
Set-TaskStatus -Queue $q3 -Id 'b' -Status 'looping' -Now $now | Out-Null
Update-StatusByExit -Queue $q3 -Id 'b' -ExitCode 1 -MaxRetries 2 -Now $now | Out-Null
$tb = Get-QueueTask -Queue $q3 -Id 'b'
Assert ($tb.status -eq 'queued' -and $tb.retries -eq 1) 'exit 1 under retry -> queued, retries=1'
Set-TaskStatus -Queue $q3 -Id 'b' -Status 'looping' -Now $now | Out-Null
Update-StatusByExit -Queue $q3 -Id 'b' -ExitCode 1 -MaxRetries 2 -Now $now | Out-Null  # retries=2 queued
Set-TaskStatus -Queue $q3 -Id 'b' -Status 'looping' -Now $now | Out-Null
Update-StatusByExit -Queue $q3 -Id 'b' -ExitCode 1 -MaxRetries 2 -Now $now | Out-Null  # retries already 2 >= max -> failed
Assert ((Get-QueueTask -Queue $q3 -Id 'b').status -eq 'failed') 'exit 1 over retry cap -> failed'

# --- exit 2 -> needs-human (terminal)
$q3b = New-LoopQueue; Add-LoopTask -Queue $q3b -Id 'h' -TaskDir 'C:\t\h' -Now $now | Out-Null
Update-StatusByExit -Queue $q3b -Id 'h' -ExitCode 2 -Now $now | Out-Null
Assert ((Get-QueueTask -Queue $q3b -Id 'h').status -eq 'needs-human') 'exit 2 -> needs-human'

# --- exit 3 -> limit-paused, gated by resume_at
$q4 = New-LoopQueue; Add-LoopTask -Queue $q4 -Id 'c' -TaskDir 'C:\t\c' -Now $now | Out-Null
Update-StatusByExit -Queue $q4 -Id 'c' -ExitCode 3 -ResumeAfterMinutes 60 -Now $now | Out-Null
Assert ((Get-QueueTask -Queue $q4 -Id 'c').status -eq 'limit-paused') 'exit 3 -> limit-paused'
Assert ($null -eq (Get-NextPendingTask -Queue $q4 -Now $now)) 'limit-paused not runnable before resume_at'
$np = Get-NextPendingTask -Queue $q4 -Now ($now.AddMinutes(61))
Assert ($np -and $np.id -eq 'c') 'limit-paused runnable after resume_at'

# --- RUNNABLE_ORDER: limit-paused preferred over queued
$q5 = New-LoopQueue
Add-LoopTask -Queue $q5 -Id 'q1' -TaskDir 'x' -Now $now | Out-Null
Add-LoopTask -Queue $q5 -Id 'lp' -TaskDir 'y' -Now $now | Out-Null
Set-TaskStatus -Queue $q5 -Id 'lp' -Status 'limit-paused' -Now $now -ResumeAt ($now.AddMinutes(-5)) | Out-Null
Assert ((Get-NextPendingTask -Queue $q5 -Now $now).id -eq 'lp') 'limit-paused preferred over queued'

# --- archive removes terminal, persists file
$q6 = New-LoopQueue
Add-LoopTask -Queue $q6 -Id 'd1' -TaskDir 'x' -Now $now | Out-Null
Add-LoopTask -Queue $q6 -Id 'd2' -TaskDir 'y' -Now $now | Out-Null
Set-TaskStatus -Queue $q6 -Id 'd1' -Status 'done' -Now $now | Out-Null
$arch = Join-Path $tmpRoot 'arch.json'
$moved = Move-FinishedTasks -Queue $q6 -ArchivePath $arch
Assert ($moved -eq 1) 'archive moved 1 terminal task'
Assert ($q6.tasks.Count -eq 1 -and $q6.tasks[0].id -eq 'd2') 'terminal removed from live queue'
Assert (Test-Path $arch) 'archive file written'

Write-Host ("RESULT: {0} failure(s)" -f $script:fail) -ForegroundColor Cyan
exit $script:fail
