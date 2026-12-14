<#
.SYNOPSIS
  Runs cascade-merge.ps1 and, if it dies unexpectedly (crash, kill, error), runs it again in resume mode
  so it continues where it stopped. Nobody has to notice and restart it by hand.

.DESCRIPTION
  What is retried:   any run that did not finish, including crashes, hard kills, unexpected errors,
                     network failures at start-up, a run already active elsewhere, and a run stopped by a
                     test/merge timeout (exit 3, waits and retries; the state is kept so the retry resumes).
  What is NOT retried (a person needs to look, retrying cannot help):
    exit 0   finished OK (job done)
    exit 7   finished, but one or more branches failed (conflict skipped, tests failed, push rejected)
    exit 8   this computer is missing software or a GitHub login
    Ctrl+C   a person stopped it on purpose
  Crash retries (exit 1) are capped at MaxCrashAttempts (default 3 attempts total). Exit 3 keeps retrying
  while another run is active. Retry waits are RetryDelaySec x attempt, capped at MaxDelaySec.
  Progress is saved, so a later "run cascade-merge" also continues it.
  The person's checkout is never switched or stashed. Only a recovery.json left by an older version
  is undone when a run stops on a failure (cascade-merge.ps1 -RestoreOnly).

  The injected-failure test hooks CASCADE_MERGE_CRASH_AT / CASCADE_MERGE_THROW_AT are cleared before a
  retry, so a test can crash the first attempt only.
#>
[CmdletBinding()]
param(
    # Applies to the first attempt only ("-Fresh" discards old progress; otherwise saved progress is continued).
    [switch]$Resume,
    [switch]$Fresh,
    # Scheduled mode (used by the Task Scheduler entry): start only when a saved run is unfinished and no
    # run is active. Otherwise exit 0 at once, so a finished run is never started again from scratch.
    [switch]$IfUnfinished,
    [int]$RetryDelaySec = 30,
    [int]$MaxDelaySec = 600,
    [int]$MaxCrashAttempts = 3
)

$ErrorActionPreference = 'Stop'
$sourceScript = Join-Path $PSScriptRoot 'cascade-merge.ps1'
if (-not (Test-Path -LiteralPath $sourceScript)) { throw "cascade-merge.ps1 not found next to this script: $sourceScript" }
if ($RetryDelaySec -lt 0) { $RetryDelaySec = 0 }
if ($MaxDelaySec -lt $RetryDelaySec) { $MaxDelaySec = $RetryDelaySec }
if ($MaxCrashAttempts -lt 1) { $MaxCrashAttempts = 1 }

# --- run from a private copy that lives OUTSIDE the repository --------------------------------------
# A run stashes the developer's uncommitted files and switches branches, so the agent's own files can
# disappear from the folder mid-run. A restart would then find no script to start. The copy below is
# made before anything is touched and is what every attempt runs.
$sourceRoot = Split-Path $PSScriptRoot -Parent                       # .opencode\cascade-merge (or an earlier copy)
$originFile = Join-Path $sourceRoot 'origin.txt'
if (-not [string]::IsNullOrWhiteSpace($env:CASCADE_MERGE_HOME)) { $homeRoot = $env:CASCADE_MERGE_HOME }
elseif (Test-Path -LiteralPath $originFile) { $homeRoot = (Get-Content -LiteralPath $originFile -Raw).Trim() }
else { $homeRoot = $sourceRoot }

if ($IfUnfinished) {
    $stateFile = Join-Path $homeRoot 'state\run-state.json'
    $lockFile = Join-Path $homeRoot 'state\run.lock'
    $unfinished = $false
    if (Test-Path -LiteralPath $stateFile) {
        try { $unfinished = ((Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).status -ne 'complete') } catch { $unfinished = $false }
    }
    if (-not $unfinished) { Write-Host 'cascade-merge-supervisor: no unfinished run to resume; nothing to do'; exit 0 }
    if (Test-Path -LiteralPath $lockFile) {
        try {
            $ownerPid = [int]((Get-Content -LiteralPath $lockFile -Raw | ConvertFrom-Json).pid)
            if (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue) { Write-Host 'cascade-merge-supervisor: a run is already active; nothing to do'; exit 0 }
        }
        catch { }
    }
    # A supervisor that is between attempts holds no run lock, so the lock alone can miss it.
    $supervisorFile = Join-Path $homeRoot 'state\supervisor.pid'
    if (Test-Path -LiteralPath $supervisorFile) {
        try {
            $supPid = [int](Get-Content -LiteralPath $supervisorFile -Raw)
            if (Get-Process -Id $supPid -ErrorAction SilentlyContinue) { Write-Host 'cascade-merge-supervisor: a supervisor is already running; nothing to do'; exit 0 }
        }
        catch { }
    }
    $Resume = [switch]$true
}

# Marks this supervisor as active for the whole run, so a scheduled check does not start a second one.
$supervisorFile = Join-Path $homeRoot 'state\supervisor.pid'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $supervisorFile) | Out-Null
Set-Content -LiteralPath $supervisorFile -Value $PID -Encoding ascii
$runtimeRoot = Join-Path $env:LOCALAPPDATA 'cascade-merge-runtime'
$snapshot = Join-Path $runtimeRoot ([guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path (Join-Path $snapshot 'scripts'), (Join-Path $snapshot 'config') | Out-Null
Copy-Item -Path (Join-Path $PSScriptRoot '*') -Destination (Join-Path $snapshot 'scripts') -Force
$cfgSource = Join-Path $sourceRoot 'config'
if (Test-Path -LiteralPath $cfgSource) { Copy-Item -Path (Join-Path $cfgSource '*') -Destination (Join-Path $snapshot 'config') -Force }
Set-Content -LiteralPath (Join-Path $snapshot 'origin.txt') -Value $homeRoot -Encoding ascii
$workDirAtStart = (Get-Location).Path
# one stable command a person can run if everything else is gone (see "after a total failure" in the docs)
$resumeCmd = Join-Path $runtimeRoot 'resume-cascade-merge.cmd'
Set-Content -LiteralPath $resumeCmd -Encoding ascii -Value @(
    '@echo off',
    ('cd /d "{0}"' -f $workDirAtStart),
    ('powershell -NoProfile -ExecutionPolicy Bypass -STA -File "{0}" -Resume' -f (Join-Path $snapshot 'scripts\cascade-merge-supervised.ps1'))
)
# keep only the newest few copies
Get-ChildItem -LiteralPath $runtimeRoot -Directory -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip 3 |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
$syncScript = Join-Path $snapshot 'scripts\cascade-merge.ps1'
[Environment]::SetEnvironmentVariable('CASCADE_MERGE_HOME', $homeRoot, 'Process')

$CtrlCExit = -1073741510   # 0xC000013A: the console process was stopped with Ctrl+C / Ctrl+Break

function Write-Supervisor {
    param([string]$Text)
    Write-Host "cascade-merge-supervisor: $Text"
}

function Get-PhaseText {
    # Keep in sync with the same map in cascade-merge.ps1.
    param([string]$Phase)
    switch ($Phase) {
        'started'          { return 'started, not finished (will be redone)' }
        'merged'           { return 'merged, tests not run yet' }
        'tested'           { return 'merged and tests passed, not pushed yet' }
        'pushed'           { return 'DONE - pushed' }
        'up-to-date'       { return 'DONE - already up to date' }
        'push-failed'      { return 'push failed' }
        'test-failed'      { return 'tests failed, not pushed' }
        'conflict'         { return 'merge conflict, not finished' }
        'conflict-skipped' { return 'merge conflict, skipped' }
        'error'            { return 'error, skipped' }
        default            { return $Phase }
    }
}

function Write-StopSummary {
    # Printed when the sync ends abnormally: what happened, what was finished, what happens next.
    param([int]$Code, [string]$Next)
    $why = switch ($Code) {
        $CtrlCExit { 'you pressed Ctrl+C' }
        137        { 'it was killed (test crash point)' }
        1          { 'it hit an unexpected error (see the error message above)' }
        default    { "it was killed or crashed (exit code $Code)" }
    }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("CASCADE MERGE STOPPED: $why")
    $lines.Add('')
    $lines.Add('Progress so far:')
    $statePath = Join-Path $homeRoot 'state\run-state.json'
    $nodes = @()
    try {
        if (Test-Path -LiteralPath $statePath) {
            $st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            if ($st -and $st.nodes) { $nodes = @($st.nodes.PSObject.Properties | Sort-Object Name) }
        }
    }
    catch { $nodes = @() }
    if ($nodes.Count -eq 0) { $lines.Add('  (no branch was started yet)') }
    foreach ($n in $nodes) {
        $from = if ($n.Value.source) { " (from $($n.Value.source))" } else { '' }
        $lines.Add(("  - {0}{1}: {2}" -f $n.Name, $from, (Get-PhaseText ([string]$n.Value.phase))))
    }
    if ($nodes.Count -gt 0) { $lines.Add('Branches not listed have not started yet.') }
    $lines.Add('')
    $lines.Add("What happens next: $Next")
    Write-Host ''
    Write-Host '  ============================================================'
    foreach ($l in $lines) { Write-Host "  $l" }
    Write-Host '  ============================================================'
    Write-Host ''
}

$attempt = 0
$exitCode = 1
while ($true) {
    $attempt++
    $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"{0}"' -f $syncScript))
    if ($attempt -eq 1) {
        if ($Resume) { $childArgs += '-Resume' }
        if ($Fresh) { $childArgs += '-Fresh' }
    }
    else {
        $childArgs += '-Resume'      # a retry always continues the interrupted run, never discards it
    }
    Write-Supervisor "attempt $attempt (running the private copy $snapshot)"
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $childArgs -NoNewWindow -PassThru
    [void]$p.Handle
    $p.WaitForExit()
    $exitCode = [int]$p.ExitCode
    Write-Supervisor "attempt $attempt ended with exit code $exitCode"

    if ($exitCode -eq 0) { Write-Supervisor 'job done.'; break }
    if ($exitCode -eq 7) {
        Write-Supervisor 'finished, but some branches failed (see the report). Not retrying: run again after fixing them.'
        break
    }
    if ($exitCode -eq 3) {
        Write-Supervisor 'another cascade-merge run is active. Waiting, then retrying.'
    }
    if ($exitCode -eq 8) {
        Write-Supervisor 'this computer is missing something the tool needs (see the errors above). Not retrying.'
        break
    }
    if ($exitCode -eq $CtrlCExit) {
        Write-StopSummary -Code $exitCode -Next 'not retrying, because you stopped it on purpose. Your branch and files were not touched. Run "resume cascade-merge" to continue.'
        Write-Supervisor 'stopped with Ctrl+C. Not retrying. Run cascade-merge again to resume.'
        break
    }
    if ($exitCode -eq 1 -and $attempt -ge $MaxCrashAttempts) {
        Write-StopSummary -Code $exitCode -Next ("not retrying after {0} crash attempt(s). Fix the error shown above, then run `"resume cascade-merge`"." -f $attempt)
        Write-Supervisor ("gave up after {0} crash attempt(s). Fix the error and run resume cascade-merge." -f $attempt)
        break
    }
    $delay = [Math]::Min($RetryDelaySec * $attempt, $MaxDelaySec)
    Write-StopSummary -Code $exitCode -Next ("restarting automatically in {0} s (attempt {1}). Finished merges and passed tests are reused; nothing is pushed unless its tests pass." -f $delay, ($attempt + 1))
    Write-Supervisor "interrupted unexpectedly; resuming in $delay s"
    foreach ($hook in 'CASCADE_MERGE_CRASH_AT', 'CASCADE_MERGE_THROW_AT') {
        [Environment]::SetEnvironmentVariable($hook, $null, 'Process')
    }
    if ($delay -gt 0) { Start-Sleep -Seconds $delay }
}

# A hard-killed attempt cannot restore the workspace itself, so once no more attempts will run, put the
# person back on the branch they started from (with their stashed changes). Saved progress is kept,
# so a later run still resumes. Exit 3 is excluded: the recovery marker belongs to the other active run.
$recoveryFile = Join-Path $homeRoot 'state\recovery.json'
if ($exitCode -ne 0 -and $exitCode -ne 3 -and (Test-Path -LiteralPath $recoveryFile)) {
    Write-Supervisor 'undoing a branch switch left by an older version of the tool'
    $p = Start-Process -FilePath 'powershell.exe' -NoNewWindow -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"{0}"' -f $syncScript), '-RestoreOnly')
    [void]$p.Handle
    $p.WaitForExit()
    if ($p.ExitCode -ne 0 -or (Test-Path -LiteralPath $recoveryFile)) {
        Write-Supervisor "could not restore automatically; it will be retried at the start of the next run (details: $recoveryFile)"
    }
}

Remove-Item -LiteralPath $supervisorFile -Force -ErrorAction SilentlyContinue
exit $exitCode
