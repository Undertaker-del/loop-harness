# register-loop-queue.ps1 - loop-dispatch.ps1 を Windows Scheduler に登録 (rank5)
# 人間がループ外に出る最後の配線: Scheduler が定期的に dispatch を叩き、queue を自動ドレインする。
# 注: タスク登録には管理者権限が要る場合がある。-Unregister で解除、-WhatIf で計画のみ表示。
#
#   register-loop-queue.ps1                       # 既定 30 分間隔で登録
#   register-loop-queue.ps1 -IntervalMinutes 60
#   register-loop-queue.ps1 -WhatIf               # 何を登録するか表示のみ
#   register-loop-queue.ps1 -Unregister

param(
    [string]$TaskName = "LoopDispatch",
    [int]$IntervalMinutes = 30,
    [string]$NotifyWebhook = "",
    [switch]$Unregister,
    [switch]$WhatIf
)

$ErrorActionPreference = "Stop"
$dispatch = Join-Path $PSScriptRoot "loop-dispatch.ps1"
if (-not (Test-Path $dispatch)) { throw "loop-dispatch.ps1 not found: $dispatch" }

if ($Unregister) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "unregistered scheduled task '$TaskName'"
    } else { Write-Host "no scheduled task named '$TaskName'" }
    return
}

$argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$dispatch`" -ArchiveOnStart"
if ($NotifyWebhook) { $argLine += " -NotifyWebhook `"$NotifyWebhook`"" }

if ($WhatIf) {
    Write-Host "WOULD register scheduled task:" -ForegroundColor Cyan
    Write-Host "  Name    : $TaskName"
    Write-Host "  Run     : powershell.exe $argLine"
    Write-Host "  Trigger : every $IntervalMinutes minute(s), starting now"
    return
}

$action  = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $argLine
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
    -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
    -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
    -Description "Loop engineering v3 dispatcher: drains ~/.claude/loop-queue.json via loop-run.ps1 (human-on-the-loop)" `
    -Force | Out-Null
Write-Host "registered '$TaskName' (every $IntervalMinutes min). 解除: register-loop-queue.ps1 -Unregister"
