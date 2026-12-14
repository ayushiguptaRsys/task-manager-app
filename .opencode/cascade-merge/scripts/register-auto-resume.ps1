<#
.SYNOPSIS
  Registers (or removes) the Task Scheduler entry that resumes an unfinished cascade-merge run.

.DESCRIPTION
  Every IntervalMinutes, while the current user is logged on, the task runs
  cascade-merge-supervised.ps1 -IfUnfinished. That starts a resume only when a saved run is
  unfinished and no run is active; otherwise it exits at once.

.EXAMPLE
  .\register-auto-resume.ps1           # register (or update) the task
  .\register-auto-resume.ps1 -Remove   # delete the task
#>
[CmdletBinding()]
param(
    [switch]$Remove,
    [string]$TaskName = 'cascade-merge-auto-resume',
    [int]$IntervalMinutes = 10
)

$ErrorActionPreference = 'Stop'

if ($Remove) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "removed scheduled task '$TaskName'"
    }
    else {
        Write-Host "no scheduled task '$TaskName' to remove"
    }
    exit 0
}

$supervisor = Join-Path $PSScriptRoot 'cascade-merge-supervised.ps1'
if (-not (Test-Path -LiteralPath $supervisor)) { throw "supervisor not found: $supervisor" }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -IfUnfinished' -f $supervisor)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
Write-Host "registered scheduled task '$TaskName' (every $IntervalMinutes min, while you are logged on)"
