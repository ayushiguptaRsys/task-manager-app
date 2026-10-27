<#
.SYNOPSIS
  Runs branch-sync.ps1 and, if it dies unexpectedly (crash, kill, error), runs it again with -Resume
  so it continues where it stopped. Nobody has to notice and restart it by hand.

.DESCRIPTION
  What is retried:   an abnormal end (crash, hard kill, unexpected error, network failure at start-up).
  What is NOT retried (a person needs to look, retrying cannot help):
    exit 0   finished OK (or the plan was declined / sync paused)
    exit 7   finished, but one or more branches failed (conflict skipped, tests failed, push rejected)
    exit 3   another branch-sync run is already active
    Ctrl+C   a person stopped it on purpose
  Retries wait RetryDelaySec, then 2x, 3x ... that long. After MaxAttempts it stops and says so; the
  saved progress stays, so a later "run branch-sync" still offers to resume.
  Whenever it stops on a failure, the repo is switched back to the branch the run started from and the
  stashed uncommitted changes are re-applied (branch-sync.ps1 -RestoreOnly).

  Approvals are never skipped: the push confirmation is still asked on every attempt unless it was
  already approved for the exact same commit (see reuseApprovalOnResume in the config).

  The injected-failure test hooks BRANCH_SYNC_CRASH_AT / BRANCH_SYNC_THROW_AT are cleared before a
  retry, so a test can crash the first attempt only.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$AssumeYes,
    # Applies to the first attempt only ("-Resume" skips the resume question, "-Fresh" discards old progress).
    [switch]$Resume,
    [switch]$Fresh,
    [int]$MaxAttempts = 3,
    [int]$RetryDelaySec = 30
)

$ErrorActionPreference = 'Stop'
$sourceScript = Join-Path $PSScriptRoot 'branch-sync.ps1'
if (-not (Test-Path -LiteralPath $sourceScript)) { throw "branch-sync.ps1 not found next to this script: $sourceScript" }
if ($MaxAttempts -lt 1) { $MaxAttempts = 1 }
if ($RetryDelaySec -lt 0) { $RetryDelaySec = 0 }

# --- run from a private copy that lives OUTSIDE the repository --------------------------------------
# A run stashes the developer's uncommitted files and switches branches, so the agent's own files can
# disappear from the folder mid-run. A restart would then find no script to start. The copy below is
# made before anything is touched and is what every attempt runs.
$sourceRoot = Split-Path $PSScriptRoot -Parent                       # .opencode\branch-sync (or an earlier copy)
$originFile = Join-Path $sourceRoot 'origin.txt'
if (-not [string]::IsNullOrWhiteSpace($env:BRANCH_SYNC_HOME)) { $homeRoot = $env:BRANCH_SYNC_HOME }
elseif (Test-Path -LiteralPath $originFile) { $homeRoot = (Get-Content -LiteralPath $originFile -Raw).Trim() }
else { $homeRoot = $sourceRoot }
$runtimeRoot = Join-Path $env:LOCALAPPDATA 'branch-sync-runtime'
$snapshot = Join-Path $runtimeRoot ([guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path (Join-Path $snapshot 'scripts'), (Join-Path $snapshot 'config') | Out-Null
Copy-Item -Path (Join-Path $PSScriptRoot '*') -Destination (Join-Path $snapshot 'scripts') -Force
$cfgSource = Join-Path $sourceRoot 'config'
if (Test-Path -LiteralPath $cfgSource) { Copy-Item -Path (Join-Path $cfgSource '*') -Destination (Join-Path $snapshot 'config') -Force }
Set-Content -LiteralPath (Join-Path $snapshot 'origin.txt') -Value $homeRoot -Encoding ascii
$workDirAtStart = (Get-Location).Path
# one stable command a person can run if everything else is gone (see "after a total failure" in the docs)
$resumeCmd = Join-Path $runtimeRoot 'resume-branch-sync.cmd'
Set-Content -LiteralPath $resumeCmd -Encoding ascii -Value @(
    '@echo off',
    ('cd /d "{0}"' -f $workDirAtStart),
    ('powershell -NoProfile -STA -File "{0}" -Resume' -f (Join-Path $snapshot 'scripts\branch-sync-supervised.ps1'))
)
# keep only the newest few copies
Get-ChildItem -LiteralPath $runtimeRoot -Directory -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -Skip 3 |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
$syncScript = Join-Path $snapshot 'scripts\branch-sync.ps1'
[Environment]::SetEnvironmentVariable('BRANCH_SYNC_HOME', $homeRoot, 'Process')

$CtrlCExit = -1073741510   # 0xC000013A: the console process was stopped with Ctrl+C / Ctrl+Break

function Write-Supervisor {
    param([string]$Text)
    Write-Host "branch-sync-supervisor: $Text"
}

function Get-PhaseText {
    # Keep in sync with the same map in branch-sync.ps1.
    param([string]$Phase)
    switch ($Phase) {
        'started'          { return 'started, not finished (will be redone)' }
        'merged'           { return 'merged, tests not run yet' }
        'tested'           { return 'merged and tests passed, not pushed yet' }
        'approved'         { return 'push approved, not pushed yet' }
        'pushed'           { return 'DONE - pushed' }
        'up-to-date'       { return 'DONE - already up to date' }
        'push-declined'    { return 'not pushed (you clicked No)' }
        'push-failed'      { return 'push failed' }
        'test-failed'      { return 'tests failed, not pushed' }
        'conflict'         { return 'merge conflict, waiting for you' }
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
    $lines.Add("BRANCH SYNC STOPPED: $why")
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
    $childArgs = @('-NoProfile', '-STA', '-File', ('"{0}"' -f $syncScript))
    if ($DryRun) { $childArgs += '-DryRun' }
    if ($AssumeYes) { $childArgs += '-AssumeYes' }
    if ($attempt -eq 1) {
        if ($Resume) { $childArgs += '-Resume' }
        if ($Fresh) { $childArgs += '-Fresh' }
    }
    else {
        $childArgs += '-Resume'      # a retry always continues the interrupted run, never discards it
    }
    Write-Supervisor "attempt $attempt of $MaxAttempts (running the private copy $snapshot)"
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $childArgs -NoNewWindow -PassThru
    [void]$p.Handle
    $p.WaitForExit()
    $exitCode = [int]$p.ExitCode
    Write-Supervisor "attempt $attempt ended with exit code $exitCode"

    if ($exitCode -eq 0) { break }
    if ($exitCode -eq 7) {
        Write-Supervisor 'finished, but some branches failed (see the report). Not retrying: run again after fixing them.'
        break
    }
    if ($exitCode -eq 3) {
        Write-Supervisor 'another branch-sync run is active. Not retrying.'
        break
    }
    if ($exitCode -eq $CtrlCExit) {
        Write-StopSummary -Code $exitCode -Next 'not retrying, because you stopped it on purpose. Your branch and changes are given back. Run branch-sync again with -Resume to continue.'
        Write-Supervisor 'stopped with Ctrl+C. Not retrying. Run branch-sync again to resume.'
        break
    }
    if ($attempt -ge $MaxAttempts) {
        Write-StopSummary -Code $exitCode -Next "gave up after $attempt attempts. Your branch and changes are being given back now. Progress is saved: run branch-sync again with -Resume to continue, or -Fresh to start over."
        Write-Supervisor "gave up after $attempt attempts. Progress is saved: run branch-sync again to resume, or -Fresh to start over."
        break
    }
    $delay = $RetryDelaySec * $attempt
    Write-StopSummary -Code $exitCode -Next ("restarting automatically in {0} s (attempt {1} of {2}). Finished merges and passed tests are reused; nothing is pushed that you have not approved." -f $delay, ($attempt + 1), $MaxAttempts)
    Write-Supervisor "interrupted unexpectedly; resuming in $delay s"
    foreach ($hook in 'BRANCH_SYNC_CRASH_AT', 'BRANCH_SYNC_THROW_AT') {
        [Environment]::SetEnvironmentVariable($hook, $null, 'Process')
    }
    if ($delay -gt 0) { Start-Sleep -Seconds $delay }
}

# A hard-killed attempt cannot restore the workspace itself, so once no more attempts will run, put the
# person back on the branch they started from (with their stashed changes). Saved progress is kept,
# so a later run still resumes. Exit 3 is excluded: the recovery marker belongs to the other active run.
$recoveryFile = Join-Path $homeRoot 'state\recovery.json'
if ($exitCode -ne 0 -and $exitCode -ne 3 -and (Test-Path -LiteralPath $recoveryFile)) {
    Write-Supervisor 'restoring your original branch and uncommitted changes'
    $p = Start-Process -FilePath 'powershell.exe' -NoNewWindow -PassThru -ArgumentList @(
        '-NoProfile', '-STA', '-File', ('"{0}"' -f $syncScript), '-RestoreOnly')
    [void]$p.Handle
    $p.WaitForExit()
    if ($p.ExitCode -ne 0 -or (Test-Path -LiteralPath $recoveryFile)) {
        Write-Supervisor "could not restore automatically; it will be retried at the start of the next run (details: $recoveryFile)"
    }
}

exit $exitCode
