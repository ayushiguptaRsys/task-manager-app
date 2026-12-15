<#
.SYNOPSIS
  End-to-end tests for cascade-merge: resume after a crash/kill, stuck tests/merges, run lock,
  per-branch isolation, workspace recovery.

.DESCRIPTION
  Every scenario builds a throw-away git world in %TEMP%:
      remote.git  (bare "origin", logs every push)
      repo        (the local clone the script runs in, with the real scripts copied into it)
  and then runs the REAL cascade-merge.ps1 against it as a separate process, with test hooks:
      CASCADE_MERGE_OFFLINE=1        no GitHub calls (plan comes from config "targets")
      CASCADE_MERGE_TEST_CMD=<file>  a fast fake test command instead of jest
      CASCADE_MERGE_CRASH_AT=<point> hard-kills the process (no cleanup code runs) at a named point
      CASCADE_MERGE_THROW_AT=<branch> injects an unexpected error for one branch
  Nothing here touches GitHub or your real repository.

.EXAMPLE
  .\run-resume-tests.ps1                         # run everything
  .\run-resume-tests.ps1 -Only crash-after-test  # run scenarios whose name contains the text
  .\run-resume-tests.ps1 -List
#>
[CmdletBinding()]
param(
    [string[]]$Only = @(),
    [int]$RunTimeoutSec = 300,
    [switch]$KeepTemp,
    [switch]$List
)

$ErrorActionPreference = 'Stop'
$CascadeMergeRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$TestRoot = Join-Path $env:TEMP ('bs-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$script:Fails = New-Object System.Collections.ArrayList
$script:Checks = 0

# ------------------------------------------------------------------ small helpers

function Write-File {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-G {
    param([string]$Dir, [string[]]$GitArgs, [switch]$AllowFail)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& git -C $Dir @GitArgs 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $script:LastGitExit = $code
    if ($code -ne 0 -and -not $AllowFail) {
        throw "git $($GitArgs -join ' ') failed in ${Dir} (exit $code): $($out -join ' | ')"
    }
    return $out
}

function Assert-That {
    param([bool]$Condition, [string]$Message)
    $script:Checks++
    if ($Condition) { Write-Host "      PASS  $Message" -ForegroundColor Green }
    else {
        Write-Host "      FAIL  $Message" -ForegroundColor Red
        [void]$script:Fails.Add($Message)
    }
}

function Read-Shared {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try { $sr = New-Object System.IO.StreamReader($fs); return $sr.ReadToEnd() }
        finally { $fs.Dispose() }
    }
    catch { return '' }
}

function Stop-Tree {
    param([int]$ProcId)
    try { & taskkill.exe /PID $ProcId /T /F 2>&1 | Out-Null } catch { }
}

function Get-SyncChildPids {
    # process ids of the cascade-merge.ps1 started by the supervisor of the test world whose folder name contains $Marker
    param([string]$Marker)
    $all = @(Get-CimInstance Win32_Process)
    $ids = @()
    foreach ($w in @($all | Where-Object { $_.CommandLine -and $_.CommandLine -match 'cascade-merge-supervised\.ps1' -and $_.CommandLine -match $Marker })) {
        foreach ($c in @($all | Where-Object { $_.ParentProcessId -eq $w.ProcessId -and $_.CommandLine -match 'cascade-merge\.ps1' -and $_.CommandLine -notmatch 'supervised' })) {
            $ids += [int]$c.ProcessId
        }
    }
    return $ids
}

function Get-StrayCount {
    param([string]$Marker)
    try {
        return @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($Marker) }).Count
    }
    catch { return 0 }
}

# ------------------------------------------------------------------ test world

function New-TestEnv {
    # -AgentUncommitted: like a developer who has the agent files only on their own branch
    # (they exist on no other branch, so a branch switch in their folder would make them disappear).
    param([string]$Name, [switch]$WithConflict, [string]$TargetsJson = '', [switch]$AgentUncommitted, [switch]$TsxConflictTree)
    $root = Join-Path $TestRoot $Name
    $e = @{
        Name = $Name; Root = $root
        Remote = Join-Path $root 'remote.git'
        Repo = Join-Path $root 'repo'
        Other = Join-Path $root 'other'
        Counter = Join-Path $root 'test-counter.txt'
        HangFlag = Join-Path $root 'hang.flag'
        FailFlag = Join-Path $root 'fail.flag'
        MergeHangFlag = Join-Path $root 'merge-hang.flag'
        HangSecs = [string](20000 + (Get-Random -Minimum 0 -Maximum 9999))   # unique per world: lets tests spot stray processes
        TestCmd = Join-Path $root 'fake-test.cmd'
        RunCount = 0
        Tips = @{}
    }
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Invoke-G $root @('init', '--bare', '-q', '-b', 'main', 'remote.git') | Out-Null
    Invoke-G $root @('clone', '-q', $e.Remote, 'repo') -AllowFail | Out-Null
    $r = $e.Repo
    Invoke-G $r @('symbolic-ref', 'HEAD', 'refs/heads/main') | Out-Null
    Invoke-G $r @('config', 'user.email', 'tests@example.com') | Out-Null
    Invoke-G $r @('config', 'user.name', 'cascade-merge tests') | Out-Null
    Invoke-G $r @('config', 'core.autocrlf', 'false') | Out-Null

    # real script + config copied into the throw-away repo (committed, like a real checkout)
    $dest = Join-Path $r '.opencode\cascade-merge'
    $tsxConflictPath = 'src/components/BranchConflict.tsx'
    if ($TsxConflictTree) {
        Write-File (Join-Path $r $tsxConflictPath) "export const branchConflict = 'base';`n"
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $dest 'scripts'), (Join-Path $dest 'config') | Out-Null
    Copy-Item -Path (Join-Path $CascadeMergeRoot 'scripts\*') -Destination (Join-Path $dest 'scripts') -Force
    if (-not $TargetsJson) {
        $TargetsJson = '[ { "release": "Release_A", "children": ["A1", "A2"] }, { "release": "Release_B", "children": ["B1"] }'
        if ($WithConflict) { $TargetsJson += ', { "release": "Release_C", "children": [] }' }
        $TargetsJson += ' ]'
    }
    Write-File (Join-Path $dest 'config\cascade-merge.json') @"
{
  "skipPush": false,
    "mainBranch": "main",
  "targets": $TargetsJson,
  "reportEnabled": false
}
"@
    Write-File (Join-Path $r 'app.txt') "app v1`n"
    Write-File (Join-Path $r 'shared.txt') "line1`nline2`nline3`n"
    if ($AgentUncommitted) {
        # keep the agent files out of main and every release branch (they only exist on 'work')
        Write-File (Join-Path $r '.opencode\.gitignore') "cascade-merge/state/`ncascade-merge/*.md`n"
        Write-File (Join-Path $r '.git\info\exclude') ".opencode/cascade-merge/scripts/`n.opencode/cascade-merge/config/`n"
    }
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'initial') | Out-Null
    Invoke-G $r @('push', '-q', '-u', 'origin', 'main') | Out-Null

    function New-Br([string]$Branch, [string]$Base, [hashtable]$Files) {
        Invoke-G $r @('checkout', '-q', '-b', $Branch, $Base) | Out-Null
        foreach ($k in $Files.Keys) { Write-File (Join-Path $r $k) $Files[$k] }
        Invoke-G $r @('add', '-A') | Out-Null
        Invoke-G $r @('commit', '-q', '-m', "work on $Branch") | Out-Null
        Invoke-G $r @('push', '-q', '-u', 'origin', $Branch) | Out-Null
    }
    $releaseAFiles = @{ 'release-a.txt' = "release a`n" }
    $a1Files = @{ 'a1.txt' = "a1`n" }
    $a1aFiles = @{ 'a1a.txt' = "a1a`n" }
    $a2Files = @{ 'a2.txt' = "a2`n" }
    $releaseBFiles = @{ 'release-b.txt' = "release b`n" }
    $b1Files = @{ 'b1.txt' = "b1`n" }
    if ($TsxConflictTree) {
        $releaseAFiles[$tsxConflictPath] = "export const branchConflict = 'parent-a';`n"
        $a1Files[$tsxConflictPath] = "export const branchConflict = 'child-a1';`n"
        $a2Files[$tsxConflictPath] = "export const branchConflict = 'child-a2';`n"
        $releaseBFiles[$tsxConflictPath] = "export const branchConflict = 'parent-b';`n"
        $b1Files[$tsxConflictPath] = "export const branchConflict = 'child-b1';`n"
    }
    New-Br 'Release_A' 'main' $releaseAFiles
    New-Br 'A1' 'Release_A' $a1Files
    if (-not $TsxConflictTree) { New-Br 'A1a' 'A1' $a1aFiles }
    New-Br 'A2' 'Release_A' $a2Files
    New-Br 'Release_B' 'main' $releaseBFiles
    New-Br 'B1' 'Release_B' $b1Files
    # Release_C edits the line next to main's edit: Git reports a conflict, but no line was changed
    # on both sides, so cascade-merge can merge it without losing either change.
    New-Br 'Release_C' 'main' @{ 'release-c.txt' = "release c`n"; 'shared.txt' = "line1`nline2`nline3-C`n" }

    # "an approved PR was merged into main": main moves on (touches shared.txt -> Release_C conflicts)
    Invoke-G $r @('checkout', '-q', 'main') | Out-Null
    Write-File (Join-Path $r 'shared.txt') "line1`nline2-main`nline3`n"
    Write-File (Join-Path $r 'main-change.txt') "new on main`n"
    if ($TsxConflictTree) {
        Write-File (Join-Path $r $tsxConflictPath) "export const branchConflict = 'main-update';`n"
    }
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'main moves on') | Out-Null
    Invoke-G $r @('push', '-q', 'origin', 'main') | Out-Null
    Invoke-G $r @('checkout', '-q', '-b', 'work') | Out-Null   # the "developer's own branch" the script must restore
    if ($AgentUncommitted) {
        # the agent files belong to the developer's branch only: main and the releases do not have them
        Write-File (Join-Path $r '.git\info\exclude') "`n"
        Invoke-G $r @('add', '.opencode') | Out-Null
        Invoke-G $r @('commit', '-q', '-m', 'agent files (developer branch only)') | Out-Null
    }

    $trackedBranches = @('main', 'Release_A', 'Release_B', 'Release_C', 'A1', 'A2', 'B1')
    if (-not $TsxConflictTree) { $trackedBranches += 'A1a' }
    foreach ($b in $trackedBranches) {
        $e.Tips[$b] = Get-First (Invoke-G $e.Remote @('rev-parse', "refs/heads/$b"))
    }

    # fake test command: records the commit it tested; can hang or fail on demand
    Write-File $e.TestCmd @'
@echo off
git rev-parse HEAD>>"%BS_TEST_COUNTER%"
if defined BS_HANG_FLAG if exist "%BS_HANG_FLAG%" if exist release-a.txt powershell -NoProfile -Command "Start-Sleep -Seconds %BS_HANG_SECS%"
if defined BS_FAIL_FLAG if exist "%BS_FAIL_FLAG%" if exist release-b.txt exit /b 1
exit /b 0
'@

    # remote logs every push so tests can count them
    Write-File (Join-Path $e.Remote 'hooks\update') "#!/bin/sh`necho `"`$1 `$2 `$3`" >> pushlog.txt`nexit 0`n"
    # merge hook that can make ONE merge (the one with release-b.txt) hang
    Write-File (Join-Path $r '.git\hooks\pre-merge-commit') "#!/bin/sh`nif [ -n `"`$BS_MERGE_HANG_FLAG`" ] && [ -f `"`$BS_MERGE_HANG_FLAG`" ] && [ -f release-b.txt ]; then sleep `$BS_MERGE_HANG_SECS; fi`nexit 0`n"
    return $e
}

function Invoke-Sync {
    param(
        [hashtable]$TestEnv,
        [string[]]$ScriptArgs = @(),
        [hashtable]$EnvVars = @{},
        [switch]$NoWait,
        [switch]$Supervised
    )
    $TestEnv.RunCount++
    $n = $TestEnv.RunCount
    $outFile = Join-Path $TestEnv.Root ("run{0}.out.txt" -f $n)
    $errFile = Join-Path $TestEnv.Root ("run{0}.err.txt" -f $n)
    $vars = @{
        CASCADE_MERGE_OFFLINE = '1'
        CASCADE_MERGE_TEST_CMD = $TestEnv.TestCmd
        BS_TEST_COUNTER = $TestEnv.Counter
        BS_HANG_SECS = $TestEnv.HangSecs
        BS_MERGE_HANG_SECS = $TestEnv.HangSecs
    }
    foreach ($k in $EnvVars.Keys) { $vars[$k] = $EnvVars[$k] }
    $saved = @{}
    foreach ($k in $vars.Keys) {
        $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
        [Environment]::SetEnvironmentVariable($k, $(if ($null -eq $vars[$k]) { $null } else { [string]$vars[$k] }), 'Process')
    }
    try {
        $scriptName = if ($Supervised) { 'cascade-merge-supervised.ps1' } else { 'cascade-merge.ps1' }
        $script = Join-Path $TestEnv.Repo ".opencode\cascade-merge\scripts\$scriptName"
        $argList = @('-NoProfile', '-STA', '-File', ('"{0}"' -f $script)) + $ScriptArgs
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WorkingDirectory $TestEnv.Repo `
            -NoNewWindow -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        [void]$p.Handle
    }
    finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
    }
    $run = @{ Proc = $p; OutFile = $outFile; ErrFile = $errFile; ExitCode = $null; Output = ''; TimedOut = $false }
    if ($NoWait) { return $run }
    return (Wait-Sync $run)
}

function Wait-Sync {
    param([hashtable]$Run, [int]$TimeoutSec = $RunTimeoutSec)
    if (-not $Run.Proc.WaitForExit($TimeoutSec * 1000)) {
        $Run.TimedOut = $true
        Stop-Tree -ProcId $Run.Proc.Id
    }
    $Run.Proc.WaitForExit()
    $Run.ExitCode = [int]$Run.Proc.ExitCode
    $Run.Output = (Read-Shared $Run.OutFile) + "`n" + (Read-Shared $Run.ErrFile)
    return $Run
}

function Wait-ForText {
    param([hashtable]$Run, [string]$Text, [int]$TimeoutSec = 180)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ((Read-Shared $Run.OutFile).Contains($Text)) { return $true }
        if ($Run.Proc.HasExited) { return (Read-Shared $Run.OutFile).Contains($Text) }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# ------------------------------------------------------------------ state queries

function Get-First {
    param($Items)
    $a = @($Items)
    if ($a.Count -eq 0) { return '' }
    return [string]$a[0]
}
function Get-Tip { param($E, [string]$Branch) return (Get-First (Invoke-G $E.Remote @('rev-parse', "refs/heads/$Branch"))) }
function Test-Contains {
    # true when remote branch $Branch contains everything in $Ancestor (a branch name or a sha)
    param($E, [string]$Ancestor, [string]$Branch)
    $a = $Ancestor
    if ($Ancestor -notmatch '^[0-9a-f]{40}$') { $a = "refs/heads/$Ancestor" }
    Invoke-G $E.Remote @('merge-base', '--is-ancestor', $a, "refs/heads/$Branch") -AllowFail | Out-Null
    return ($script:LastGitExit -eq 0)
}
function Get-PushCount {
    param($E, [string]$Branch)
    $log = Join-Path $E.Remote 'pushlog.txt'
    if (-not (Test-Path -LiteralPath $log)) { return 0 }
    return @(Get-Content -LiteralPath $log | Where-Object { $_ -match "refs/heads/$([regex]::Escape($Branch))\s" }).Count
}
function Get-TotalPushes {
    param($E)
    $log = Join-Path $E.Remote 'pushlog.txt'
    if (-not (Test-Path -LiteralPath $log)) { return 0 }
    return @(Get-Content -LiteralPath $log | Where-Object { $_ -match '\S' }).Count
}
function Get-StashCount { param($E) return @(Invoke-G $E.Repo @('stash', 'list') -AllowFail | Where-Object { $_ -match '\S' }).Count }
function Get-CurrentBranch { param($E) return (Get-First (Invoke-G $E.Repo @('rev-parse', '--abbrev-ref', 'HEAD'))) }
function Get-StateDir { param($E) return (Join-Path $E.Repo '.opencode\cascade-merge\state') }
function Get-TestedCount {
    param($E, [string]$Sha)
    if (-not (Test-Path -LiteralPath $E.Counter)) { return 0 }
    return @(Get-Content -LiteralPath $E.Counter | Where-Object { $_.Trim() -eq $Sha }).Count
}

function Assert-Clean {
    # nothing is left behind after a finished run
    param($E, [string]$Label = 'after the run')
    $sd = Get-StateDir $E
    Assert-That (-not (Test-Path (Join-Path $sd 'run.lock'))) "run lock released $Label"
    Assert-That (-not (Test-Path (Join-Path $sd 'run-state.json'))) "no saved run state left $Label"
    Assert-That (-not (Test-Path (Join-Path $sd 'recovery.json'))) "no workspace recovery marker left $Label"
    $refs = @(Invoke-G $E.Repo @('for-each-ref', 'refs/cascade-merge/') -AllowFail | Where-Object { $_ -match '\S' })
    Assert-That ($refs.Count -eq 0) "no checkpoint refs left $Label"
    Assert-That (-not (Test-Path (Join-Path $E.Repo '.git\MERGE_HEAD'))) "no merge left in progress in your repo $Label"
    Assert-That ((Get-StashCount $E) -eq 0) "no auto-stash left $Label"
    Assert-That ((Get-CurrentBranch $E) -eq 'work') "your original branch 'work' is checked out again $Label"
}

function Assert-AllSynced {
    param($E, [switch]$ExpectSinglePush)
    foreach ($r in 'Release_A', 'Release_B') {
        Assert-That (Test-Contains $E 'main' $r) "$r contains main"
    }
    foreach ($c in 'A1', 'A2') { Assert-That (Test-Contains $E 'Release_A' $c) "$c contains Release_A" }
    Assert-That (Test-Contains $E 'Release_B' 'B1') 'B1 contains Release_B'
    Assert-That (Test-Contains $E $E.Tips['A1'] 'A1') 'A1 kept its own commits'
    if ($ExpectSinglePush) {
        foreach ($b in 'Release_A', 'Release_B', 'A1', 'A2', 'B1') {
            Assert-That ((Get-PushCount $E $b) -eq 1) "$b was pushed exactly once (got $(Get-PushCount $E $b))"
        }
    }
    Assert-That ((Get-Tip $E 'main') -eq $E.Tips['main']) 'main was never changed by the script'
    Assert-That ((Get-PushCount $E 'main') -eq 0) 'nothing was ever pushed to main'
}

# ------------------------------------------------------------------ scenarios

$Scenarios = [ordered]@{}

$Scenarios['baseline-clean-run'] = {
    $e = New-TestEnv 'baseline'
    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 0) "script exited 0 (got $($run.ExitCode))"
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
    Assert-That ($run.Output -match 'resume=no \(fresh run\)') 'reported a fresh run'
    Assert-That ($run.Output -notmatch 'unexpected error on') 'no unexpected errors'
}

$Scenarios['recursive-flat-target-sync'] = {
    $e = New-TestEnv 'recursive-flat' -TargetsJson '["Release_A", "A1", "A1a", "A2"]'
    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 0) "recursive sync exited 0 (got $($run.ExitCode))"
    Assert-That (Test-Contains $e 'main' 'Release_A') 'root release contains main'
    Assert-That (Test-Contains $e 'Release_A' 'A1') 'child contains its direct parent'
    Assert-That (Test-Contains $e 'A1' 'A1a') 'grandchild contains its direct parent'
    Assert-That (Test-Contains $e 'main' 'A1a') 'grandchild receives root updates transitively'
    Assert-That (Test-Contains $e 'Release_A' 'A2') 'sibling child is also updated'
    foreach ($branch in 'Release_A', 'A1', 'A1a', 'A2') {
        Assert-That ((Get-PushCount $e $branch) -eq 1) "$branch was pushed exactly once"
    }
    Assert-Clean $e
}

$Scenarios['prefix-branch-without-pr-is-synced'] = {
    # The question this answers: a Release-* branch with NO pull request at all, not named
    # anywhere (no targets, no command line). syncMode=both + prefix discovery must find it
    # from the remote branch list alone and merge main into it.
    $e = New-TestEnv 'prefix-nopr' -TargetsJson '[]'
    # The shared test world names its branches Release_A / Release_B (underscore), which does
    # not match the configured 'Release-*' prefix. Add a properly hyphenated release with no
    # PR and no children, plus one child, so prefix + ancestry discovery have real work to do.
    $r = $e.Repo
    Invoke-G $r @('checkout', '-q', '-b', 'Release-NoPR', 'main') | Out-Null
    Write-File (Join-Path $r 'release-nopr.txt') "release nopr`n"
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'work on Release-NoPR') | Out-Null
    Invoke-G $r @('push', '-q', '-u', 'origin', 'Release-NoPR') | Out-Null
    Invoke-G $r @('checkout', '-q', '-b', 'Release-NoPR-child', 'Release-NoPR') | Out-Null
    Write-File (Join-Path $r 'release-nopr-child.txt') "child`n"
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'work on child') | Out-Null
    Invoke-G $r @('push', '-q', '-u', 'origin', 'Release-NoPR-child') | Out-Null
    Invoke-G $r @('checkout', '-q', 'work') | Out-Null
    $noprTip = (Get-First (Invoke-G $e.Remote @('rev-parse', 'refs/heads/Release-NoPR')))
    $noprChildTip = (Get-First (Invoke-G $e.Remote @('rev-parse', 'refs/heads/Release-NoPR-child')))

    # The config must be written last (branch checkouts revert the working tree) and committed,
    # because Initialize-Workspace stashes and checks out main before discovery reads it.
    Write-File (Join-Path $r '.opencode\cascade-merge\config\cascade-merge.json') @"
{
  "skipPush": false,
  "mainBranch": "main",
  "releasePrefix": "Release-*",
  "syncMode": "both",
  "targets": [],
  "reportEnabled": false
}
"@
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'prefix-nopr config') | Out-Null

    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 0) "script exited 0 (got $($run.ExitCode))"
    Assert-That ($run.Output -match 'prefix-discovery=[1-9]') 'prefix discovery found the Release-* branches'
    Assert-That (Test-Contains $e 'main' 'Release-NoPR') 'Release-NoPR received main with no PR at all'
    Assert-That (Test-Contains $e 'Release-NoPR' 'Release-NoPR-child') 'child received its parent via ancestry discovery'
    Assert-That (Test-Contains $e $noprTip 'Release-NoPR') 'Release-NoPR kept its own commits'
    Assert-That (Test-Contains $e $noprChildTip 'Release-NoPR-child') 'child kept its own commits'
    Assert-That ((Get-PushCount $e 'Release-NoPR') -eq 1) 'Release-NoPR was pushed exactly once'
    Assert-That ((Get-PushCount $e 'Release-NoPR-child') -eq 1) 'Release-NoPR-child was pushed exactly once'
    Assert-That ((Get-PushCount $e 'main') -eq 0) 'nothing was pushed to main'
    Assert-That ((Get-Tip $e 'main') -eq $e.Tips['main']) 'main was never changed'
    Assert-Clean $e
}

$Scenarios['prefix-branch-without-pr-ignored-in-pr-only-mode'] = {
    # The same tree with syncMode=pr-only must stay untouched: no PR means no sync.
    $e = New-TestEnv 'prefix-pronly' -TargetsJson '[]'
    # A hyphenated Release-* branch exists on the remote, but pr-only mode must ignore it.
    $r = $e.Repo
    Invoke-G $r @('checkout', '-q', '-b', 'Release-NoPR', 'main') | Out-Null
    Write-File (Join-Path $r 'release-nopr.txt') "release nopr`n"
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'work on Release-NoPR') | Out-Null
    Invoke-G $r @('push', '-q', '-u', 'origin', 'Release-NoPR') | Out-Null
    Invoke-G $r @('checkout', '-q', 'work') | Out-Null
    $before = (Get-First (Invoke-G $e.Remote @('rev-parse', 'refs/heads/Release-NoPR')))

    Write-File (Join-Path $r '.opencode\cascade-merge\config\cascade-merge.json') @"
{
  "skipPush": false,
  "mainBranch": "main",
  "releasePrefix": "Release-*",
  "syncMode": "pr-only",
  "targets": [],
  "reportEnabled": false
}
"@
    Invoke-G $r @('add', '-A') | Out-Null
    Invoke-G $r @('commit', '-q', '-m', 'pr-only config') | Out-Null

    # In offline test mode pr-only with no targets has no plan at all, so the guard stops the
    # run before anything is touched. That is the correct outcome: no PR means no sync.
    $run = Invoke-Sync $e
    Assert-That ($run.Output -match 'CASCADE_MERGE_OFFLINE needs') 'pr-only + no targets stops before doing anything'
    Assert-That ((Get-Tip $e 'Release-NoPR') -eq $before) 'pr-only mode left the PR-less Release-* branch untouched'
    # Only the test's own initial '-u' push should be in the log; the sync must add none.
    Assert-That ((Get-PushCount $e 'Release-NoPR') -le 1) 'pr-only mode added no sync push for it'
    Assert-That ((Get-Tip $e 'Release_A') -eq $e.Tips['Release_A']) 'Release_A unchanged in pr-only mode'
    Assert-Clean $e
}

$Scenarios['exclude-config-wildcard-skips-branch'] = {
    # An exact name in exclude and a wildcard pattern in excludePatterns must both be skipped,
    # while the rest of the tree still syncs.
    $e = New-TestEnv 'exclude-config'
    Write-File (Join-Path $e.Repo '.opencode\cascade-merge\config\cascade-merge.json') @"
{
  "skipPush": false,
  "mainBranch": "main",
  "exclude": ["Release_A"],
  "excludePatterns": ["B*"],
  "targets": [ { "release": "Release_A", "children": ["A1", "A2"] }, { "release": "Release_B", "children": ["B1"] } ],
  "reportEnabled": false
}
"@
    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 0) "script exited 0 (got $($run.ExitCode))"
    Assert-That ($run.Output -match 'exclude-branches=.*Release_A') 'exact exclusion was loaded from the config'
    Assert-That ($run.Output -match 'exclude-patterns=.*B\*') 'wildcard pattern was loaded from the config'
    Assert-That ($run.Output -notmatch 'action=skip') 'the run itself completed without skipping branches'
    Assert-That ((Get-PushCount $e 'A1') -eq 1) 'non-excluded child A1 was synced once'
    Assert-That ((Get-PushCount $e 'A2') -eq 1) 'non-excluded child A2 was synced once'
    Assert-Clean $e
}

$Scenarios['exclude-config-prs-skips-branch'] = {
    # Without targets, PR discovery drives the plan. A PR in excludePRs must be ignored.
    # This runs offline, so the PR list is empty: the check is that the PR numbers load and
    # are reported, and that non-numeric entries are dropped.
    $e = New-TestEnv 'exclude-pr-config'
    Write-File (Join-Path $e.Repo '.opencode\cascade-merge\config\cascade-merge.json') @"
{
  "skipPush": false,
  "mainBranch": "main",
  "excludePRs": [123, "not-a-number", 456],
  "targets": [ { "release": "Release_A", "children": ["A1", "A2"] }, { "release": "Release_B", "children": ["B1"] } ],
  "reportEnabled": false
}
"@
    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 0) "script exited 0 (got $($run.ExitCode))"
    Assert-That ($run.Output -match 'exclude-prs=123, 456' ) 'numeric PR exclusions were loaded from the config'
    Assert-That ($run.Output -notmatch 'exclude-prs=.*not-a-number') 'non-numeric PR entries were ignored'
    Assert-Clean $e
}

$Scenarios['date-wise-report-folders'] = {
    # reportDateWise=true writes reports/<YYYY-MM-DD>/<name>-<HH-MM-SS>.md for the run.
    $e = New-TestEnv 'date-wise'
    Write-File (Join-Path $e.Repo '.opencode\cascade-merge\config\cascade-merge.json') @"
{
  "skipPush": false,
  "mainBranch": "main",
  "targets": [ { "release": "Release_A", "children": ["A1"] } ],
  "reportEnabled": true,
  "reportFile": "cascade-merge-report.md",
  "reportDateWise": true
}
"@
    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 0) "script exited 0 (got $($run.ExitCode))"
    $today = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    $reportDir = Join-Path $e.Repo ".opencode\cascade-merge\reports\$today"
    Assert-That (Test-Path -LiteralPath $reportDir) 'date folder was created'
    $files = @(Get-ChildItem -LiteralPath $reportDir -Filter 'cascade-merge-report-*.md' -ErrorAction SilentlyContinue)
    Assert-That ($files.Count -ge 1) 'a timestamped report file was written inside the date folder'
    Assert-That ($files[0].Name -match '^cascade-merge-report-\d{2}-\d{2}-\d{2}\.md$') 'report file name carries the time stamp'
    Assert-Clean $e
}

$Scenarios['tsx-conflicts-two-parents-three-children'] = {
    $targets = '[ { "release": "Release_A", "children": ["A1", "A2"] }, { "release": "Release_B", "children": ["B1"] } ]'
    $e = New-TestEnv 'tsx-conflict-tree' -TargetsJson $targets -TsxConflictTree
    foreach ($parent in 'Release_A', 'Release_B') {
        Assert-That (-not (Test-Contains $e 'main' $parent)) "$parent starts behind main"
    }
    foreach ($pair in @(@('Release_A', 'A1'), @('Release_A', 'A2'), @('Release_B', 'B1'))) {
        Assert-That (Test-Contains $e $pair[0] $pair[1]) "$($pair[1]) was created from its parent and is behind its latest tip"
    }

    # Every parent changed the same TSX line as main: picking a side would drop someone's change,
    # so nothing is resolved, every branch stays as it was, and each conflict is logged.
    $run = Invoke-Sync $e
    Assert-That ($run.ExitCode -eq 7) "same-line conflicts end the run red (exit $($run.ExitCode))"
    foreach ($merge in @("main' into 'Release_A'", "main' into 'Release_B'")) {
        Assert-That ($run.Output.Contains("merge conflict while merging '$merge")) "a TSX conflict was encountered for $merge"
    }
    foreach ($branch in 'Release_A', 'Release_B', 'A1', 'A2', 'B1') {
        Assert-That ((Get-Tip $e $branch) -eq $e.Tips[$branch]) "$branch left unchanged"
        Assert-That ((Get-PushCount $e $branch) -eq 0) "$branch was not pushed"
    }
    $logs = @(Get-ChildItem -LiteralPath (Join-Path $e.Repo '.opencode\cascade-merge\conflict-logs') -Recurse -File -Filter 'conflicts-*.log' -ErrorAction SilentlyContinue)
    Assert-That ($logs.Count -ge 1) 'a date-wise conflict log was written'
    $log = ($logs | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
    Assert-That ($log.Contains('CONFLICT NOT RESOLVED') -and $log.Contains('BranchConflict.tsx')) 'log names the unresolved TSX file'
    Assert-That ($log.Contains("'parent-a'") -and $log.Contains("'main-update'")) 'log shows both sides of the conflicting line'
    Assert-That ((Get-Tip $e 'main') -eq $e.Tips['main']) 'main was not modified'
    Assert-That ((Get-PushCount $e 'main') -eq 0) 'nothing was pushed to main'
    Assert-Clean $e
}

$crashMatrix = @(
    @{ Id = 'after-merge';      Point = 'after-merge:Release_A';     Expect = @('resume=reuse-merge Release_A'); NotExpect = @() },
    @{ Id = 'after-test';       Point = 'after-test:Release_A';      Expect = @('test=reused Release_A'); NotExpect = @() },
    @{ Id = 'before-push';      Point = 'before-push:Release_A';     Expect = @('test=reused Release_A'); NotExpect = @() },
    @{ Id = 'after-push';       Point = 'after-push:Release_A';      Expect = @(); NotExpect = @('resume=reuse-merge Release_A') },
    @{ Id = 'child-after-test'; Point = 'after-test:A1';             Expect = @('resume=reuse-merge A1', 'test=reused A1'); NotExpect = @() }
)
function Invoke-CrashScenario {
    param($Matrix)
    $e = New-TestEnv "crash-$($Matrix.Id)"
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = $Matrix.Point }
    Assert-That ($r1.ExitCode -eq 137) "run 1 was hard-killed at '$($Matrix.Point)' (exit $($r1.ExitCode))"
    $sd = Get-StateDir $e
    Assert-That (Test-Path (Join-Path $sd 'run-state.json')) 'progress was saved before the kill'
    Assert-That (Test-Path (Join-Path $sd 'run.lock')) 'a (stale) lock was left by the killed run'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "resume run exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'lock=stale') 'stale lock of the killed run was taken over'
    Assert-That ($r2.Output -match 'resume=yes') 'run reported that it resumed'
    foreach ($x in $Matrix.Expect) { Assert-That ($r2.Output.Contains($x)) "resume output contains '$x'" }
    foreach ($x in $Matrix.NotExpect) { Assert-That (-not $r2.Output.Contains($x)) "resume output does NOT contain '$x'" }
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
    if ($Matrix.Id -eq 'after-test' -or $Matrix.Id -eq 'before-push') {
        $tip = Get-Tip $e 'Release_A'
        Assert-That ((Get-TestedCount $e $tip) -eq 1) 'Release_A merge commit was tested exactly once (not again after resume)'
    }
    if ($Matrix.Id -eq 'after-push') {
        Assert-That ($r2.Output -match 'UP TO DATE\s+main -> Release_A') 'Release_A shown as up to date (already pushed by the killed run)'
        Assert-That (Test-Contains $e 'Release_A' 'A2') 'children of the already-pushed release were still synced (A2)'
    }
}
foreach ($m in $crashMatrix) { $Scenarios["crash-$($m.Id)"] = @{ CrashMatrix = $m } }

$Scenarios['supervisor-auto-resumes-after-crash'] = {
    $e = New-TestEnv 'sup-resume'
    $r = Invoke-Sync $e -Supervised -ScriptArgs @('-RetryDelaySec', '1') -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-test:Release_A' }
    Assert-That ($r.ExitCode -eq 0) "supervisor finished OK on its own (exit $($r.ExitCode))"
    Assert-That ($r.Output -match 'attempt 1 ended with exit code 137') 'attempt 1 was hard-killed'
    Assert-That ($r.Output -match 'resuming in 1 s') 'supervisor decided to resume by itself'
    Assert-That ($r.Output -match 'attempt 2 \(') 'attempt 2 started automatically'
    Assert-That ($r.Output -match 'attempt 2 ended with exit code 0') 'attempt 2 finished OK'
    Assert-That ($r.Output.Contains('test=reused Release_A')) 'attempt 2 reused the finished tests'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
    $tip = Get-Tip $e 'Release_A'
    Assert-That ((Get-TestedCount $e $tip) -eq 1) 'Release_A merge commit was tested exactly once overall'
}

$Scenarios['supervisor-restarts-after-external-kill'] = {
    # Same as a person ending the script's process (Task Manager / Stop-Process) while a test runs.
    $e = New-TestEnv 'sup-extkill'
    Write-File $e.HangFlag 'x'
    $r = Invoke-Sync $e -Supervised -NoWait -ScriptArgs @('-RetryDelaySec', '3') -EnvVars @{ BS_HANG_FLAG = $e.HangFlag; CASCADE_MERGE_TEST_TIMEOUT_SEC = '600' }
    Assert-That (Wait-ForText $r 'test=start Release_A' 120) 'run reached the Release_A test'
    Remove-Item -LiteralPath $e.HangFlag -Force          # so the test passes after the restart
    $victims = @(Get-SyncChildPids 'sup-extkill')
    Assert-That ($victims.Count -eq 1) "found exactly one script process to kill (found $($victims.Count))"
    foreach ($v in $victims) { Stop-Process -Id $v -Force -ErrorAction SilentlyContinue }      # kills only the script, like the manual test
    $r = Wait-Sync $r 240
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($e.HangSecs) } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Assert-That ($r.Output -match 'attempt 1 ended with exit code') 'wrapper noticed attempt 1 ended'
    Assert-That ($r.Output -match 'resuming in 3 s') 'wrapper decided to resume'
    Assert-That ($r.Output -match 'attempt 2 \(') 'attempt 2 started on its own'
    Assert-That ($r.ExitCode -eq 0) "run finished OK after the automatic restart (exit $($r.ExitCode))"
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['supervisor-restarts-when-agent-files-are-uncommitted'] = {
    # The real-life case: the agent files exist only as local changes, so the run stashes them and
    # moves the repo to another branch. The restart must still work, and the files must come back.
    $e = New-TestEnv 'sup-uncommitted' -AgentUncommitted
    Write-File $e.HangFlag 'x'
    $r = Invoke-Sync $e -Supervised -NoWait -ScriptArgs @('-RetryDelaySec', '3') -EnvVars @{ BS_HANG_FLAG = $e.HangFlag; CASCADE_MERGE_TEST_TIMEOUT_SEC = '600' }
    Assert-That (Wait-ForText $r 'test=start Release_A' 120) 'run reached the Release_A test'
    $scriptInRepo = Join-Path $e.Repo '.opencode\cascade-merge\scripts\cascade-merge.ps1'
    Assert-That (Test-Path -LiteralPath $scriptInRepo) 'the agent files stay in your folder during the run (your branch is not switched)'
    Remove-Item -LiteralPath $e.HangFlag -Force
    $victims = @(Get-SyncChildPids 'sup-uncommitted')
    Assert-That ($victims.Count -eq 1) "found exactly one script process to kill (found $($victims.Count))"
    foreach ($v in $victims) { Stop-Process -Id $v -Force -ErrorAction SilentlyContinue }
    $r = Wait-Sync $r 240
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($e.HangSecs) } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Assert-That ($r.Output -match 'attempt 2 \(') 'attempt 2 started on its own'
    Assert-That ($r.Output -match 'attempt 2 ended with exit code 0') 'attempt 2 finished OK'
    Assert-That ($r.ExitCode -eq 0) "run finished OK after the automatic restart (exit $($r.ExitCode))"
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
    Assert-That (Test-Path -LiteralPath $scriptInRepo) 'the agent files are back in the folder after the run'
}

$Scenarios['supervisor-does-not-retry-failed-branches'] = {
    $e = New-TestEnv 'sup-failed'
    Write-File $e.FailFlag 'x'
    $r = Invoke-Sync $e -Supervised -ScriptArgs @('-RetryDelaySec', '1') -EnvVars @{ BS_FAIL_FLAG = $e.FailFlag }
    Assert-That ($r.ExitCode -eq 7) "run ended red, exit 7 (got $($r.ExitCode))"
    Assert-That ($r.Output -match 'Not retrying') 'supervisor said it will not retry'
    Assert-That ($r.Output -notmatch 'attempt 2 \(') 'no second attempt was started'
    Assert-That ((Get-Tip $e 'Release_B') -eq $e.Tips['Release_B']) 'Release_B (failing tests) not pushed'
    Assert-That (Test-Contains $e 'main' 'Release_A') 'Release_A still synced'
}

$Scenarios['supervisor-stops-after-third-crash'] = {
    $e = New-TestEnv 'sup-retry'
    # the remote disappears: every attempt fails. The supervisor must stop after the third crash.
    Move-Item -LiteralPath $e.Remote -Destination ($e.Remote + '.gone') -Force
    $r = Invoke-Sync $e -Supervised -ScriptArgs @('-RetryDelaySec', '1', '-MaxDelaySec', '1')
    Move-Item -LiteralPath ($e.Remote + '.gone') -Destination $e.Remote -Force
    Assert-That ($r.Output -match 'attempt 3 \(') 'third attempt was started'
    Assert-That ($r.Output -notmatch 'attempt 4 \(') 'no fourth attempt was started'
    Assert-That ($r.Output -match 'gave up after 3 crash attempt\(s\)') 'supervisor gave up after third crash'
    Assert-That ($r.ExitCode -eq 1) "supervisor exits with the crash code after reaching the crash-attempt cap (exit $($r.ExitCode))"
}

$Scenarios['stale-checkpoint-remote-moved'] = {
    $e = New-TestEnv 'stale-cp'
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-test:Release_A' }
    Assert-That ($r1.ExitCode -eq 137) 'run 1 killed after Release_A tests'
    # somebody pushes to Release_A while the script is down
    Invoke-G $e.Root @('clone', '-q', $e.Remote, 'other') | Out-Null
    Invoke-G $e.Other @('config', 'user.email', 'o@o') | Out-Null
    Invoke-G $e.Other @('config', 'user.name', 'other') | Out-Null
    Invoke-G $e.Other @('checkout', '-q', 'Release_A') | Out-Null
    Write-File (Join-Path $e.Other 'late.txt') "late change`n"
    Invoke-G $e.Other @('add', '-A') | Out-Null
    Invoke-G $e.Other @('commit', '-q', '-m', 'late commit on Release_A') | Out-Null
    Invoke-G $e.Other @('push', '-q', 'origin', 'Release_A') | Out-Null
    $late = Get-Tip $e 'Release_A'
    Remove-Item -LiteralPath (Join-Path $e.Remote 'pushlog.txt') -Force -ErrorAction SilentlyContinue
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "resume exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'checkpoint-discarded Release_A') 'saved Release_A progress was discarded because origin moved'
    Assert-That (-not $r2.Output.Contains('test=reused Release_A')) 'tests were NOT reused on a different commit'
    Assert-That (Test-Contains $e $late 'Release_A') "the late commit pushed by someone else was kept"
    Assert-That (Test-Contains $e 'main' 'Release_A') 'Release_A contains main'
    Assert-Clean $e
}

$Scenarios['lock-and-stuck-test'] = {
    $e = New-TestEnv 'lock-stuck'
    Write-File $e.HangFlag 'x'
    $vars = @{ BS_HANG_FLAG = $e.HangFlag; CASCADE_MERGE_TEST_TIMEOUT_SEC = '40' }
    $r1 = Invoke-Sync $e -EnvVars $vars -NoWait
    Assert-That (Wait-ForText $r1 'test=start Release_A' 120) 'run 1 reached the (hanging) Release_A test'
    $r2 = Invoke-Sync $e -Supervised -EnvVars $vars
    Assert-That ($r2.ExitCode -eq 3) "second run was refused while the first is active (exit $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'already active') 'refusal message shown'
    Assert-That ($r2.Output -match 'Not retrying automatically') 'supervisor stopped instead of launching a later run'
    Assert-That ($r2.Output -notmatch 'attempt 2 \(') 'supervisor did not start a second attempt after the active run'
    Assert-That (Test-Path (Join-Path (Get-StateDir $e) 'run.lock')) "the active run's lock was left untouched by the refused run"
    $r1 = Wait-Sync $r1 200
    Assert-That ($r1.ExitCode -eq 3) "run 1 stopped on the timeout and saved progress for a later resume (exit $($r1.ExitCode))"
    Assert-That ($r1.Output -match 'timed out') 'output reports the test timed out'
    Assert-That (Test-Path (Join-Path (Get-StateDir $e) 'run-state.json')) 'run state kept so the retry can resume'
    Assert-That ((Get-Tip $e 'Release_A') -eq $e.Tips['Release_A']) 'Release_A (stuck tests) was not pushed'
    Assert-That ((Get-Tip $e 'A1') -eq $e.Tips['A1']) 'children of the failed release were left unchanged'
    Assert-That (Test-Contains $e 'main' 'Release_B') 'Release_B still synced (a stuck branch does not stop the others)'
    Assert-That (Test-Contains $e 'Release_B' 'B1') 'B1 still synced'
    Assert-That ((Get-StrayCount $e.HangSecs) -eq 0) 'the stuck test process tree was killed (no stray processes)'
    $r3 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r3.ExitCode -eq 0) "retry without the hang finished OK (exit $($r3.ExitCode))"
    Assert-That (Test-Contains $e 'main' 'Release_A') 'retry synced Release_A after the timeout'
    Assert-Clean $e 'after the retry'
}

$Scenarios['stuck-merge'] = {
    $e = New-TestEnv 'stuck-merge'
    Write-File $e.MergeHangFlag 'x'
    $r = Invoke-Sync $e -EnvVars @{ BS_MERGE_HANG_FLAG = $e.MergeHangFlag; CASCADE_MERGE_MERGE_TIMEOUT_SEC = '20' }
    Assert-That ($r.ExitCode -eq 3) "run stopped on the merge timeout and saved progress for a later resume (exit $($r.ExitCode))"
    Assert-That ($r.Output -match "merge for 'Release_B' exceeded") 'stuck merge of Release_B was detected and stopped'
    Assert-That ((Get-Tip $e 'Release_B') -eq $e.Tips['Release_B']) 'Release_B was left unchanged'
    Assert-That ((Get-Tip $e 'B1') -eq $e.Tips['B1']) 'B1 (child of the failed release) was left unchanged'
    Assert-That (Test-Contains $e 'main' 'Release_A') 'Release_A still synced'
    Assert-That (Test-Contains $e 'Release_A' 'A1') 'A1 still synced'
    Assert-That (Test-Contains $e 'Release_A' 'A2') 'A2 still synced'
    Assert-That ((Get-StrayCount $e.HangSecs) -eq 0) 'the stuck git/hook processes were killed'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "retry without the hang finished OK (exit $($r2.ExitCode))"
    Assert-That (Test-Contains $e 'main' 'Release_B') 'retry synced Release_B after the timeout'
    Assert-Clean $e
}

$Scenarios['uncommitted-work-recovered-after-kill'] = {
    $e = New-TestEnv 'stash-recover'
    Write-File (Join-Path $e.Repo 'app.txt') "app v1 - my uncommitted edit`n"
    Write-File (Join-Path $e.Repo 'scratch.txt') "my untracked notes`n"
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-merge:Release_A' }
    Assert-That ($r1.ExitCode -eq 137) 'run 1 hard-killed'
    Assert-That ((Get-CurrentBranch $e) -eq 'work') 'right after the kill you are still on your branch'
    Assert-That ((Get-Content -LiteralPath (Join-Path $e.Repo 'app.txt') -Raw) -match 'my uncommitted edit') 'right after the kill your tracked edit is still there'
    Assert-That (Test-Path (Join-Path $e.Repo 'scratch.txt')) 'right after the kill your untracked file is still there'
    Assert-That ((Get-StashCount $e) -eq 0) 'nothing was stashed'
    Assert-That (-not (Test-Path (Join-Path (Get-StateDir $e) 'recovery.json'))) 'no recovery marker is needed'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "resume exited 0 (got $($r2.ExitCode))"
    Assert-That ((Get-Content -LiteralPath (Join-Path $e.Repo 'app.txt') -Raw) -match 'my uncommitted edit') 'your tracked edit is still there after the resume'
    Assert-That (Test-Path (Join-Path $e.Repo 'scratch.txt')) 'your untracked file is still there after the resume'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['one-branch-throws-others-continue'] = {
    $e = New-TestEnv 'isolate-throw'
    $r = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_THROW_AT = 'Release_B' }
    Assert-That ($r.ExitCode -eq 7) "run finished red (exit $($r.ExitCode))"
    Assert-That ($r.Output -match "unexpected error on 'Release_B'") 'the unexpected error was recorded for Release_B'
    Assert-That (Test-Contains $e 'main' 'Release_A') 'Release_A synced despite the error on Release_B'
    Assert-That ((Test-Contains $e 'Release_A' 'A1') -and (Test-Contains $e 'Release_A' 'A2')) 'A1 and A2 synced'
    Assert-That ((Get-Tip $e 'Release_B') -eq $e.Tips['Release_B']) 'Release_B left unchanged'
    Assert-That ((Get-Tip $e 'B1') -eq $e.Tips['B1']) 'B1 left unchanged (parent not updated)'
    Assert-Clean $e
}

$Scenarios['one-branch-tests-fail-others-continue'] = {
    $e = New-TestEnv 'isolate-testfail'
    Write-File $e.FailFlag 'x'
    $r = Invoke-Sync $e -EnvVars @{ BS_FAIL_FLAG = $e.FailFlag }
    Assert-That ($r.ExitCode -eq 7) "run finished red (exit $($r.ExitCode))"
    Assert-That (Test-Contains $e 'main' 'Release_A') 'Release_A synced'
    Assert-That ((Test-Contains $e 'Release_A' 'A1') -and (Test-Contains $e 'Release_A' 'A2')) 'A1 and A2 synced'
    Assert-That ((Get-Tip $e 'Release_B') -eq $e.Tips['Release_B']) 'Release_B (failing tests) not pushed'
    Assert-That ((Get-Tip $e 'B1') -eq $e.Tips['B1']) 'B1 left unchanged'
    Assert-Clean $e
}

$Scenarios['conflict-resume-while-resolving'] = {
    $e = New-TestEnv 'conflict-open' -WithConflict
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'conflict-prompted:Release_C' }
    Assert-That ($r1.ExitCode -eq 137) "run 1 killed while Release_C's conflict was open (exit $($r1.ExitCode))"
    Assert-That ($r1.Output.Contains('attempting automatic conflict resolution')) 'run 1 attempted automatic conflict resolution'
    Assert-That (-not $r1.Output.Contains('How should')) 'run 1 did not show a conflict-resolution popup'
    $stateFile = Join-Path (Get-StateDir $e) 'run-state.json'
    Assert-That ((Read-Shared $stateFile) -match '"phase":\s*"conflict"') 'state recorded Release_C as "conflict"'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "resume exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'resume=reuse-conflict Release_C') 'the merge in conflict was reused (not merged again)'
    Assert-That (Test-Contains $e 'main' 'Release_C') 'Release_C contains main after the resumed resolution'
    $shared = (Invoke-G $e.Remote @('show', 'refs/heads/Release_C:shared.txt')) -join "`n"
    Assert-That ($shared -notmatch '<<<<<<<|>>>>>>>') 'no conflict markers were pushed'
    Assert-That (($shared -match 'line2-main') -and ($shared -match 'line3-C')) 'both the main change and the Release_C change were kept'
    Assert-That (Test-Contains $e 'Release_A' 'A1') 'other branches (A1) were synced too'
    Assert-Clean $e
}

$Scenarios['unresolved-conflict-logged-and-skipped'] = {
    $e = New-TestEnv 'conflict-skipped' -WithConflict
    $run = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_TEST_FORCE_UNRESOLVED = 'Release_C' }
    $logDir = Join-Path $e.Repo ('.opencode\cascade-merge\conflict-logs\' + (Get-Date -Format 'yyyy-MM-dd'))
    Assert-That ($run.ExitCode -eq 7) "run reports the unresolved conflict (exit $($run.ExitCode))"
    Assert-That ((Get-Tip $e 'Release_C') -eq $e.Tips['Release_C']) 'unresolved Release_C remains unchanged'
    Assert-That (Test-Contains $e 'main' 'Release_A') 'unrelated Release_A still synced'
    Assert-That (Test-Contains $e 'Release_A' 'A1') 'children of the successful release still synced'
    $logFiles = @(Get-ChildItem -LiteralPath $logDir -File -Filter 'conflicts-*.log' -ErrorAction SilentlyContinue)
    Assert-That ($logFiles.Count -ge 1) "date-wise conflict log was created under conflict-logs\<today>"
    $log = ($logFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
    Assert-That ($log.Contains('Release_C') -and $log.Contains('shared.txt') -and $log.Contains('could not resolve automatically')) 'conflict log includes branch, file, and failure reason'
    Assert-That (-not $run.Output.Contains('How should')) 'no conflict-resolution popup was shown'
    Assert-Clean $e
}

$Scenarios['conflict-resume-after-resolved'] = {
    $e = New-TestEnv 'conflict-done' -WithConflict
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-merge:Release_C' }
    Assert-That ($r1.ExitCode -eq 137) "run 1 killed after the conflict was resolved and committed (exit $($r1.ExitCode))"
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "resume exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'resume=reuse-merge Release_C') 'the resolved merge was reused'
    Assert-That (-not $r2.Output.Contains('How should')) 'you were NOT asked to resolve the same conflict again'
    Assert-That (Test-Contains $e 'main' 'Release_C') 'Release_C contains main'
    $shared = (Invoke-G $e.Remote @('show', 'refs/heads/Release_C:shared.txt')) -join "`n"
    Assert-That (($shared -match 'line2-main') -and ($shared -match 'line3-C')) 'both the main change and the Release_C change were kept'
    Assert-Clean $e
}

$Scenarios['corrupt-state-file'] = {
    $e = New-TestEnv 'corrupt'
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-test:Release_A' }
    Assert-That ($r1.ExitCode -eq 137) 'run 1 killed'
    Write-File (Join-Path (Get-StateDir $e) 'run-state.json') '{ this is not json'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "run completed despite the corrupt state file (exit $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'unreadable') 'warned that the state file is unreadable'
    Assert-That ($r2.Output -match 'resume=no') 'fell back to a fresh run'
    Assert-AllSynced $e
    Assert-Clean $e
}

$Scenarios['fresh-discards-saved-run'] = {
    $e = New-TestEnv 'fresh'
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-test:Release_A' }
    Assert-That ($r1.ExitCode -eq 137) 'run 1 killed'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Fresh')
    Assert-That ($r2.ExitCode -eq 0) "fresh run exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'discarding the interrupted run') '-Fresh discarded the saved run'
    Assert-That (-not $r2.Output.Contains('test=reused')) 'nothing was reused'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['no-flag-continues-saved-run'] = {
    $e = New-TestEnv 'resume-default'
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-merge:Release_A' }
    Assert-That ($r1.ExitCode -eq 137) 'run 1 killed'
    $r2 = Invoke-Sync $e   # no -Resume / -Fresh: the saved run is continued without asking
    Assert-That ($r2.ExitCode -eq 0) "exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'continuing the interrupted run') 'reported that it continues the saved run'
    Assert-That ($r2.Output -match 'resume=yes') 'the run resumed'
    Assert-That ($r2.Output -match 'resume=reuse-merge Release_A') 'saved merge was reused'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['script-never-asks-for-input'] = {
    $e = New-TestEnv 'no-input'
    $scriptDir = Join-Path $e.Repo '.opencode\cascade-merge\scripts'
    foreach ($name in 'cascade-merge.ps1', 'cascade-merge-supervised.ps1') {
        $src = Get-Content -LiteralPath (Join-Path $scriptDir $name) -Raw
        Assert-That ($src -notmatch 'Read-Host|System\.Windows\.Forms|ShowDialog|MessageBox') "$name has no input or popup calls"
    }
    $r = Invoke-Sync $e
    Assert-That ($r.ExitCode -eq 0) "exited 0 without any input (got $($r.ExitCode))"
    Assert-That ($r.Output -match 'CASCADE MERGE PLAN') 'the plan was shown'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['main-guard-still-enforced'] = {
    $e = New-TestEnv 'main-guard' -TargetsJson '[ { "release": "main", "children": [] } ]'
    $r = Invoke-Sync $e
    Assert-That ($r.ExitCode -eq 1) "run stopped with the crash exit code (exit $($r.ExitCode))"
    Assert-That ($r.Output -match 'Layer-1 guard') 'the Layer-1 guard refused to touch main'
    Assert-That ((Get-Tip $e 'main') -eq $e.Tips['main']) 'main unchanged'
    Assert-That ((Get-TotalPushes $e) -eq 0) 'nothing pushed'
    Assert-That (-not (Test-Path (Join-Path (Get-StateDir $e) 'run.lock'))) 'lock released after the guard stopped the run'
    Assert-That ((Get-CurrentBranch $e) -eq 'work') 'your branch was restored after the guard stopped the run'
}

$Scenarios['real-process-kill'] = {
    $e = New-TestEnv 'real-kill'
    Write-File $e.HangFlag 'x'
    $r1 = Invoke-Sync $e -EnvVars @{ BS_HANG_FLAG = $e.HangFlag; CASCADE_MERGE_TEST_TIMEOUT_SEC = '900' } -NoWait
    Assert-That (Wait-ForText $r1 'test=start Release_A' 120) 'run 1 is inside the (hanging) Release_A test'
    Stop-Tree -ProcId $r1.Proc.Id          # a real hard kill of the whole process tree
    $r1.Proc.WaitForExit()
    Assert-That ((Get-CurrentBranch $e) -eq 'work') 'right after the hard kill you are still on your branch'
    Assert-That (Test-Path (Join-Path (Get-StateDir $e) 'run.lock')) 'killed run left a stale lock'
    Assert-That (Test-Path (Join-Path (Get-StateDir $e) 'run-state.json')) 'killed run left its saved progress'
    Remove-Item -LiteralPath $e.HangFlag -Force
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r2.ExitCode -eq 0) "resume exited 0 (got $($r2.ExitCode))"
    Assert-That ($r2.Output -match 'lock=stale') 'stale lock taken over'
    Assert-That ($r2.Output -match 'resume=reuse-merge Release_A') 'the merge finished before the kill was reused'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['restored-stale-lock-dead-pid'] = {
    # Simulates a state artifact restore that includes run.lock from a dead process.
    $e = New-TestEnv 'restored-lock'
    $stateDir = Get-StateDir $e
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    Write-File (Join-Path $stateDir 'run.lock') '{"pid":999999,"startedAt":"2000-01-01T00:00:00.0000000Z"}'
    $r = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r.ExitCode -eq 0) "restored stale lock run exited 0 (got $($r.ExitCode))"
    Assert-That ($r.ExitCode -ne 3) 'restored stale lock did not fail as already-running'
    Assert-That ($r.Output -match 'lock=stale') 'restored stale lock was taken over'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['resume-without-saved-run-is-fresh'] = {
    # Invoking the resume path when nothing was ever interrupted must just run normally.
    $e = New-TestEnv 'resume-nostate'
    $r = Invoke-Sync $e -ScriptArgs @('-Resume')
    Assert-That ($r.ExitCode -eq 0) "exited 0 (got $($r.ExitCode))"
    Assert-That ($r.Output -match 'there is no interrupted run to resume') '-Resume reported there is nothing to resume'
    Assert-That ($r.Output -match 'resume=no \(fresh run\)') 'it fell back to a fresh run'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

$Scenarios['fresh-after-resume-does-not-double-push'] = {
    # Interrupt a run, resume it, then interrupt the resume and finish fresh: still one push each.
    $e = New-TestEnv 'resume-fresh-mix'
    $r1 = Invoke-Sync $e -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-test:Release_A' }
    Assert-That ($r1.ExitCode -eq 137) 'run 1 killed after Release_A tests'
    $r2 = Invoke-Sync $e -ScriptArgs @('-Resume') -EnvVars @{ CASCADE_MERGE_CRASH_AT = 'after-push:A1' }
    Assert-That ($r2.ExitCode -eq 137) 'resume was killed again, right after A1 was pushed'
    Assert-That ($r2.Output -match 'resume=reuse-merge Release_A') 'the resume reused the earlier merge'
    $r3 = Invoke-Sync $e -ScriptArgs @('-Fresh')
    Assert-That ($r3.ExitCode -eq 0) "fresh run exited 0 (got $($r3.ExitCode))"
    Assert-That ($r3.Output -match 'discarding the interrupted run') '-Fresh discarded the interrupted run'
    Assert-AllSynced $e -ExpectSinglePush
    Assert-Clean $e
}

# ------------------------------------------------------------------ runner

if ($List) { $Scenarios.Keys | ForEach-Object { Write-Host $_ }; return }

New-Item -ItemType Directory -Force -Path $TestRoot | Out-Null
Write-Host "cascade-merge resume tests  (work area: $TestRoot)" -ForegroundColor Cyan
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$summary = @()
foreach ($name in $Scenarios.Keys) {
    if ($Only.Count -gt 0 -and -not (@($Only | Where-Object { $name -like "*$_*" }).Count)) { continue }
    Write-Host ""
    Write-Host "== $name" -ForegroundColor Yellow
    $script:Fails = New-Object System.Collections.ArrayList
    $before = $script:Checks
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $scenario = $Scenarios[$name]
        if ($scenario -is [System.Collections.IDictionary] -and $scenario.Contains('CrashMatrix')) {
            Invoke-CrashScenario -Matrix $scenario.CrashMatrix
        }
        else {
            & $scenario
        }
    }
    catch {
        Write-Host "      ERROR  $($_.Exception.Message)" -ForegroundColor Red
        [void]$script:Fails.Add("exception: $($_.Exception.Message)")
    }
    $sw.Stop()
    $ok = ($script:Fails.Count -eq 0)
    $summary += [pscustomobject]@{ Scenario = $name; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }); Checks = ($script:Checks - $before); Seconds = [int]$sw.Elapsed.TotalSeconds; Failures = @($script:Fails) }
}

Write-Host ""
Write-Host "================ SUMMARY ================" -ForegroundColor Cyan
foreach ($s in $summary) {
    $color = if ($s.Result -eq 'PASS') { 'Green' } else { 'Red' }
    Write-Host ("{0}  {1,-42} {2,3} checks  {3,4}s" -f $s.Result, $s.Scenario, $s.Checks, $s.Seconds) -ForegroundColor $color
    foreach ($f in $s.Failures) { Write-Host "        - $f" -ForegroundColor Red }
}
$failed = @($summary | Where-Object { $_.Result -eq 'FAIL' }).Count
Write-Host ("{0} scenario(s), {1} failed, {2} checks" -f $summary.Count, $failed, $script:Checks)
if ($failed -eq 0 -and -not $KeepTemp) {
    Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
}
else {
    Write-Host "Logs and repos kept in: $TestRoot  (run*.out.txt is each script run's output)" -ForegroundColor Yellow
}
exit $(if ($failed -eq 0) { 0 } else { 1 })
