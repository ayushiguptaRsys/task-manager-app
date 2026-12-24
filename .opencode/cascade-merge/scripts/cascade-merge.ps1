[CmdletBinding()]
param(
    # Continue an interrupted run. This is also what happens when neither -Resume nor -Fresh is given.
    [switch]$Resume,
    # Discard any interrupted run and start over.
    [switch]$Fresh,
    # Only put back the branch and stashed changes left by a killed run, then exit (no sync).
    [switch]$RestoreOnly
)

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $pass = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $PSCommandPath)
    if ($Resume) { $pass += '-Resume' }
    if ($Fresh) { $pass += '-Fresh' }
    if ($RestoreOnly) { $pass += '-RestoreOnly' }
    & powershell.exe @pass
    exit $LASTEXITCODE
}

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
try { [Console]::Out.AutoFlush = $true } catch { }

$script:mainBranch    = ''
$script:releasePrefix = ''
# Where state, lock, reports and the live summary live. Normally the .opencode\cascade-merge folder next
# to this script. The supervisor runs a private copy of the script outside the repo (so it survives the
# run switching branches) and points CASCADE_MERGE_HOME back at the real folder.
$script:homeRoot      = if (-not [string]::IsNullOrWhiteSpace($env:CASCADE_MERGE_HOME)) { $env:CASCADE_MERGE_HOME } else { Split-Path $PSScriptRoot -Parent }
# Read the real project config even when the supervisor launches a private runtime copy.
$script:configPath    = Join-Path $script:homeRoot 'config\cascade-merge.json'
$script:buildRoot   = Join-Path $env:TEMP ("cascade-merge-build-" + ([guid]::NewGuid().ToString('N').Substring(0, 8)))
$script:testCmd     = 'node node_modules/jest/node_modules/jest-cli/bin/jest.js --coverage=false --watchAll=false'
$script:useTestCommand = $false
$script:stepSummary   = $env:GITHUB_STEP_SUMMARY
$script:mainSha       = $env:GITHUB_SHA
$script:token         = $null
$script:pauseBetweenBranchesSec = 5
$script:skipPrefixes  = @()
$script:exclude          = @()
$script:excludePatterns  = @()
$script:excludePRs       = @()
$script:targets          = @()
$script:syncMode         = 'pr-only'  # 'pr-only', 'prefix-only', 'both'
# Conflict email (optional). Disabled unless the config enables it and smtpHost/from are set.
$script:emailEnabled          = $false
$script:emailSmtpHost         = ''
$script:emailSmtpPort         = 587
$script:emailUseSsl           = $true
$script:emailFrom             = ''
$script:emailCredentialUser   = ''
$script:emailPasswordEnv      = 'CASCADE_MERGE_SMTP_PASSWORD'
$script:emailDomain           = ''
$script:emailRecipients       = @{}
$script:emailDefaultRecipient = ''
# Extra addresses always copied (CC) on every conflict and run-summary email, in addition to
# the resolved developer/owner. Configured by a person via email.cc (a list, any length).
$script:emailCc               = New-Object System.Collections.Generic.List[string]
$script:emailSubjectPrefix    = '[cascade-merge]'
$script:emailAttachReport     = $true
# Send one run-summary email to the developers involved after the run. Only takes effect when
# email.enabled is true; it never turns email on by itself.
$script:emailSendSummaryReport = $true
$script:summaryRecipients      = New-Object System.Collections.Generic.List[string]
$script:branchAuthors          = @{}
$script:lastReportPath         = $null
$script:emailsSent             = 0
$script:emailsFailed           = 0
$script:lastEmailDeliveryMode  = ''
$script:lastTestOutput   = $null
$script:npmRoot       = Join-Path $env:TEMP 'cascade-merge-npm'
$script:usingLocalRepo = $false
$script:localRepoRoot  = $null
$script:originalHead   = $null
$script:didStash       = $false
$script:autoStashRef   = $null
$script:jestHelper     = $null
$script:FailedExit    = 7
$script:reportEnabled = $true
    $script:reportTitle   = 'Cascade Merge Report'
    $script:reportHistory = 20
    $script:reportFile    = $null
    $script:reportDateWise = $false
$script:liveSummaryFile   = 'cascade-merge-live-summary.md'
$script:conflictLogPath   = $null
$script:liveSummaryStatus = 'in-progress'
$script:liveSummaryNote   = ''

$script:state = @{
    updated            = [System.Collections.ArrayList]@()
    skipped            = [System.Collections.ArrayList]@()
    skippedChildren    = [System.Collections.ArrayList]@()
    conflicts          = [System.Collections.ArrayList]@()
    conflictDetails    = [System.Collections.ArrayList]@()
    testFails          = [System.Collections.ArrayList]@()
    testFailDetails    = [System.Collections.ArrayList]@()
    pushFails          = [System.Collections.ArrayList]@()
    pushFailDetails    = [System.Collections.ArrayList]@()
    errors             = [System.Collections.ArrayList]@()
    errorDetails       = [System.Collections.ArrayList]@()
    reportUpdateFails  = [System.Collections.ArrayList]@()
    results            = [System.Collections.ArrayList]@()
}
$script:abortSync = $false

# --- resume / lock / timeout settings ----
$script:runId            = $null     # id of the current (or resumed) run
$script:runState         = $null     # in-memory copy of state/run-state.json
$script:resuming         = $false    # true when continuing an interrupted run
$script:lockHeld         = $false    # true once this process owns state/run.lock
$script:discardedNodes   = $null     # saved nodes thrown away by -Fresh (cleaned after workspace init)
$script:testTimeoutSec   = 1800      # a test run longer than this is killed and the branch marked failed
$script:testParallel     = 2         # how many branches in one wave run tests at the same time
$script:parallelJestPids = New-Object System.Collections.Generic.List[int]
$script:mergeTimeoutSec  = 600       # a merge longer than this is killed and the branch marked failed
$script:runHadTimeout    = $false    # a test or merge was killed for timeout: the run stays resumable (exit 3)
$script:preserveWt       = [System.Collections.ArrayList]@()   # worktrees with a merge in conflict, kept if interrupted
$script:conflictInFlight = $null     # branch whose conflict is being resolved right now
$script:mergeWtRoot = Join-Path $env:TEMP ("cascade-merge-wt-" + ([guid]::NewGuid().ToString('N').Substring(0, 8)))
$script:liveWorktrees = New-Object System.Collections.ArrayList
$script:syncRepoDir = $null

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "== cascade-merge: $Message =="
}

function Write-Log {
    # Prints a "cascade-merge:<label>=<json>" line (parsed by the agent and the tests); long payloads are truncated.
    param([string]$Label, $Object)
    $json = $null
    try {
        $json = $Object | ConvertTo-Json -Depth 4 -Compress
    }
    catch {
        $json = "$Object"
    }
    if ($json -and $json.Length -gt 1500) {
        $json = $json.Substring(0, 1500) + '...(truncated)'
    }
    Write-Host "cascade-merge:$Label=$json"
    try { [Console]::Out.Flush() } catch { }
}

# --- test hooks (inert unless the environment variables are set) -------------
# CASCADE_MERGE_CRASH_AT="<name>"  hard-kills the process (no finally) at that named point
# CASCADE_MERGE_THROW_AT="<branch>" throws an unexpected error while processing that branch

function Test-CrashPoint {
    param([string]$Name)
    $at = [string]$env:CASCADE_MERGE_CRASH_AT
    if (-not [string]::IsNullOrWhiteSpace($at) -and $at -eq $Name) {
        Write-Host "cascade-merge:TEST-CRASH at $Name"
        try { [Console]::Out.Flush() } catch { }
        [Environment]::Exit(137)
    }
}

function Test-ThrowPoint {
    param([string]$Branch)
    $at = [string]$env:CASCADE_MERGE_THROW_AT
    if (-not [string]::IsNullOrWhiteSpace($at) -and $at -eq $Branch) {
        throw "injected test failure on '$Branch'"
    }
}

function Get-ResultKindLabel {
    # Short upper-case label for a branch result action, used in the summaries.
    param([string]$Action)
    switch ($Action) {
        'updated'            { return 'PUSHED' }
        'conflict'           { return 'CONFLICT' }
        'test-failed'        { return 'TEST-FAIL' }
        'push-failed'        { return 'PUSH-FAIL' }
        'error'              { return 'ERROR' }
        'excluded'           { return 'EXCLUDED' }
        'up-to-date'         { return 'UP-TO-DATE' }
        'detached'           { return 'SKIPPED' }
        default              { return 'SKIPPED' }
    }
}

function Format-SummaryCodeList {
    # Formats items as a comma-separated list of `code` spans, or $Empty when there are none.
    param([string[]]$Items, [string]$Empty = 'none')
    if ($null -eq $Items -or @($Items).Count -eq 0) {
        return $Empty
    }
    $uniq = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($item in @($Items)) {
        $text = [string]$item
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        if (-not $seen.ContainsKey($text)) {
            $seen[$text] = $true
            [void]$uniq.Add($text)
        }
    }
    if ($uniq.Count -eq 0) { return $Empty }
    return (@($uniq) | ForEach-Object { '`' + $_.ToString() + '`' }) -join ', '
}

function Get-ResultBranchesByAction {
    # Returns branch names for matching result actions, preserving insertion order.
    param([string[]]$Actions)
    if ($null -eq $script:state -or $null -eq $script:state.results) { return @() }

    $actionSet = @{}
    foreach ($action in @($Actions)) {
        $actionText = [string]$action
        if ([string]::IsNullOrWhiteSpace($actionText)) { continue }
        $actionSet[$actionText] = $true
    }
    if ($actionSet.Count -eq 0) { return @() }

    $branches = New-Object System.Collections.Generic.List[string]
    foreach ($result in @($script:state.results)) {
        $resultAction = [string]$result.action
        if (-not $actionSet.ContainsKey($resultAction)) { continue }
        $branch = [string]$result.branch
        if ([string]::IsNullOrWhiteSpace($branch)) { continue }
        [void]$branches.Add($branch)
    }
    return @($branches)
}

function Resolve-CascadeMergeFilePath {
    # Resolves a path relative to the cascade-merge home folder; rooted paths are returned unchanged.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return (Join-Path $script:homeRoot $Path)
}

function Get-SyncSummaryMarkdown {
    $upToDateBranches = @(Get-ResultBranchesByAction -Actions @('up-to-date'))
    $skippedBranches = @(Get-ResultBranchesByAction -Actions @('skip', 'detached', 'excluded'))

    $lines = @(
        '## Cascade merge',
        ''
    )
    $status = [string]$script:liveSummaryStatus
    if ($status -eq 'in-progress') {
        $lines += '- **Status:** in progress (updated as each branch finishes)'
        $lines += ''
    }
    elseif ($status -eq 'crashed') {
        $note = $script:liveSummaryNote
        if ([string]::IsNullOrWhiteSpace($note)) { $note = 'unexpected error' }
        $lines += "- **Result:** crashed - $note"
        $lines += ''
    }
    elseif ($status -eq 'complete' -and -not [string]::IsNullOrWhiteSpace($script:liveSummaryNote)) {
        $lines += "- **Result:** $($script:liveSummaryNote)"
        $lines += ''
    }
    if ($script:resuming) {
        $lines += '- **Resumed:** this run continued an interrupted run; work that was already finished was reused.'
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$script:mainSha)) {
        $lines += "- **Default-branch source commit:** ``$($script:mainSha)``"
    }
    $lines += @(
        "- **Merged and pushed:** $(Format-SummaryCodeList @($script:state.updated))",
        "- **Up to date:** $(Format-SummaryCodeList $upToDateBranches)",
        "- **Skipped:** $(Format-SummaryCodeList $skippedBranches)",
        "- **Conflicts:** $(Format-SummaryCodeList @($script:state.conflicts))",
        "- **Tests failed:** $(Format-SummaryCodeList @($script:state.testFails))",
        "- **Push failed:** $(Format-SummaryCodeList @($script:state.pushFails))",
        "- **Unexpected errors (branch skipped, others continued):** $(Format-SummaryCodeList @($script:state.errors))"
    )
    if ($script:abortSync) {
        $lines += '- **Aborted:** user stopped the sync after a merge conflict. Later branches were not updated.'
    }
    if (@($script:state.results).Count -gt 0) {
        $rows = @()
        $excludedGroups = @{}
        $rowEntries = New-Object System.Collections.Generic.List[object]
        foreach ($r in $script:state.results) {
            $kind = Get-ResultKindLabel -Action $r.action
            $why = if ($r.reason) { " - $($r.reason)" } else { '' }
            if ([string]$r.action -eq 'excluded') {
                $sourceText = [string]$r.source
                $reasonText = [string]$r.reason
                $groupKey = "$sourceText|$reasonText"
                if (-not $excludedGroups.ContainsKey($groupKey)) {
                    $excludedGroups[$groupKey] = [pscustomobject]@{
                        source   = $sourceText
                        reason   = $reasonText
                        branches = New-Object System.Collections.Generic.List[string]
                    }
                    [void]$rowEntries.Add([pscustomobject]@{ type = 'excluded'; key = $groupKey })
                }
                $group = $excludedGroups[$groupKey]
                $branchText = [string]$r.branch
                if (-not [string]::IsNullOrWhiteSpace($branchText) -and -not $group.branches.Contains($branchText)) {
                    [void]$group.branches.Add($branchText)
                }
                continue
            }

            $commitDetails = New-Object System.Collections.Generic.List[string]
            $sourceSha = [string]$r.sourceSha
            $mergeSha = [string]$r.mergeSha
            if (-not [string]::IsNullOrWhiteSpace($sourceSha)) {
                if ($sourceSha.Length -gt 12) { $sourceSha = $sourceSha.Substring(0, 12) }
                $commitDetails.Add("source SHA $sourceSha")
            }
            if (-not [string]::IsNullOrWhiteSpace($mergeSha)) {
                if ($mergeSha.Length -gt 12) { $mergeSha = $mergeSha.Substring(0, 12) }
                $commitDetails.Add("merge SHA $mergeSha")
            }
            $commitText = if ($commitDetails.Count -gt 0) { " [$(($commitDetails.ToArray()) -join '; ')]" } else { '' }
            [void]$rowEntries.Add([pscustomobject]@{
                type = 'single'
                row  = "- ``$kind`` `"$($r.source)`" -> `"$($r.branch)`"$why$commitText"
            })
        }

        foreach ($entry in $rowEntries) {
            if ([string]$entry.type -eq 'single') {
                $rows += [string]$entry.row
                continue
            }
            if ([string]$entry.type -eq 'excluded') {
                $group = $excludedGroups[[string]$entry.key]
                if ($null -eq $group) { continue }
                $branchList = @($group.branches | ForEach-Object { "`"$_`"" }) -join ', '
                $groupReason = if ($group.reason) { " - $($group.reason)" } else { '' }
                $rows += "- ``EXCLUDED`` `"$($group.source)`" -> $branchList$groupReason"
            }
        }
        $lines += @('', '## Branch results', '', ($rows -join "`n"))
    }
    else {
        $lines += @('', '## Branch results', '', 'No eligible branches needed an update in this run.')
    }
    $failDetails = @()
    foreach ($c in $script:state.conflictDetails) {
        $failDetails += ("### Conflict: ``{0}`` -> ``{1}``" -f $c.source, $c.branch)
        if (@($c.files).Count -gt 0) {
            $failDetails += 'Conflicting files:'
            foreach ($f in @($c.files)) { $failDetails += ("- ``{0}``" -f $f) }
        }
        $failDetails += ''
    }
    foreach ($t in $script:state.testFailDetails) {
        $failDetails += ('### Tests failed: `{0}` -> `{1}`' -f $t.source, $t.branch)
        $out = @($t.output)
        if ($out.Count -gt 0) {
            $failDetails += '```text'
            $failDetails += $out
            $failDetails += '```'
        }
        $failDetails += ''
    }
    foreach ($p in $script:state.pushFailDetails) {
        $failDetails += ('### Push failed: `{0}` -> `{1}`' -f $p.source, $p.branch)
        $out = @($p.output)
        if ($out.Count -gt 0) {
            $failDetails += '```text'
            $failDetails += $out
            $failDetails += '```'
        }
        $failDetails += ''
    }
    foreach ($e in $script:state.errorDetails) {
        $failDetails += ('### Unexpected error: `{0}` -> `{1}`' -f $e.source, $e.branch)
        $failDetails += '```text'
        $failDetails += [string]$e.message
        $failDetails += '```'
        $failDetails += ''
    }
    if ($failDetails.Count -gt 0) {
        $lines += @('', '## Failure details', '', ($failDetails -join "`n"))
    }
    return ($lines -join "`n")
}

function Write-LiveSyncSummary {
    # Rewrites the live summary file so progress can be followed while the run is going.
    if ([string]::IsNullOrWhiteSpace($script:liveSummaryFile)) { return }
    try {
        $path = Resolve-CascadeMergeFilePath -Path $script:liveSummaryFile
        $dir = Split-Path -Parent $path
        if (-not [string]::IsNullOrWhiteSpace($dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        Set-Content -LiteralPath $path -Value (Get-SyncSummaryMarkdown) -Encoding utf8
        if (@($script:state.results).Count -gt 0) {
            $last = $script:state.results[-1]
            Write-Host ("cascade-merge:live-summary {0} {1} -> {2}" -f (Get-ResultKindLabel -Action $last.action), $last.source, $last.branch)
        }
        else {
            Write-Host "cascade-merge:live-summary-file=$path"
        }
    }
    catch {
        Write-Host "::warning::could not write live summary: $($_.Exception.Message)"
    }
}

function Add-BranchResult {
    # Records the outcome of one branch and refreshes the live summary.
    param(
        [string]$Branch,
        [string]$Source,
        [string]$Action,
        [string]$Reason = '',
        [string]$SourceSha = '',
        [string]$MergeSha = ''
    )
    Upsert-BranchResult -Branch $Branch -Source $Source -Action $Action -Reason $Reason -SourceSha $SourceSha -MergeSha $MergeSha
    Write-LiveSyncSummary
    if ($script:pauseBetweenBranchesSec -gt 0) {
        Write-Host ("cascade-merge:pause={0}s before the next branch" -f $script:pauseBetweenBranchesSec)
        Start-Sleep -Milliseconds ([int]($script:pauseBetweenBranchesSec * 1000))
    }
}

function Upsert-BranchResult {
    param(
        [string]$Branch,
        [string]$Source,
        [string]$Action,
        [string]$Reason = '',
        [string]$SourceSha = '',
        [string]$MergeSha = ''
    )
    $existingIndex = -1
    $existing = $null
    for ($i = 0; $i -lt $script:state.results.Count; $i++) {
        $r = $script:state.results[$i]
        if ([string]$r.branch -eq $Branch -and [string]$r.source -eq $Source) {
            $existingIndex = $i
            $existing = $r
            break
        }
    }
    if ($existing -and [string]$existing.action -eq $Action) {
        if ([string]::IsNullOrWhiteSpace($SourceSha)) { $SourceSha = [string]$existing.sourceSha }
        if ([string]::IsNullOrWhiteSpace($MergeSha)) { $MergeSha = [string]$existing.mergeSha }
    }
    $entry = [pscustomobject]@{
        branch    = $Branch
        source    = $Source
        action    = $Action
        reason    = $Reason
        sourceSha = $SourceSha
        mergeSha  = $MergeSha
    }
    if ($existingIndex -ge 0) { $script:state.results[$existingIndex] = $entry }
    else { [void]$script:state.results.Add($entry) }
}

function Rebuild-OutcomeBucketsFromResults {
    # Rebuilds status buckets from final per-branch results so resumed retries don't keep stale failures.
    $updated = [System.Collections.ArrayList]@()
    $skipped = [System.Collections.ArrayList]@()
    $conflicts = [System.Collections.ArrayList]@()
    $testFails = [System.Collections.ArrayList]@()
    $pushFails = [System.Collections.ArrayList]@()
    $errors = [System.Collections.ArrayList]@()

    foreach ($r in @($script:state.results)) {
        $branch = [string]$r.branch
        $source = [string]$r.source
        $pair = "$source -> $branch"
        switch ([string]$r.action) {
            'updated'    { [void]$updated.Add($branch) }
            'up-to-date' { [void]$skipped.Add($branch) }
            'skip'       { [void]$skipped.Add($branch) }
            'detached'   { [void]$skipped.Add($branch) }
            'conflict'   { [void]$conflicts.Add($pair) }
            'test-failed' { [void]$testFails.Add($pair) }
            'push-failed' { [void]$pushFails.Add($branch) }
            'error'      { [void]$errors.Add($pair) }
            default { }
        }
    }

    $script:state.updated = $updated
    $script:state.skipped = $skipped
    $script:state.conflicts = $conflicts
    $script:state.testFails = $testFails
    $script:state.pushFails = $pushFails
    $script:state.errors = $errors

    $conflictKeys = @{}
    foreach ($pair in @($conflicts)) { $conflictKeys[[string]$pair] = $true }
    $testFailKeys = @{}
    foreach ($pair in @($testFails)) { $testFailKeys[[string]$pair] = $true }
    $errorKeys = @{}
    foreach ($pair in @($errors)) { $errorKeys[[string]$pair] = $true }
    $pushFailKeys = @{}
    foreach ($branch in @($pushFails)) { $pushFailKeys[[string]$branch] = $true }

    $newConflictDetails = [System.Collections.ArrayList]@()
    foreach ($d in @($script:state.conflictDetails)) {
        $k = ("{0} -> {1}" -f [string]$d.source, [string]$d.branch)
        if ($conflictKeys.ContainsKey($k)) { [void]$newConflictDetails.Add($d) }
    }
    $script:state.conflictDetails = $newConflictDetails

    $newTestFailDetails = [System.Collections.ArrayList]@()
    foreach ($d in @($script:state.testFailDetails)) {
        $k = ("{0} -> {1}" -f [string]$d.source, [string]$d.branch)
        if ($testFailKeys.ContainsKey($k)) { [void]$newTestFailDetails.Add($d) }
    }
    $script:state.testFailDetails = $newTestFailDetails

    $newErrorDetails = [System.Collections.ArrayList]@()
    foreach ($d in @($script:state.errorDetails)) {
        $k = ("{0} -> {1}" -f [string]$d.source, [string]$d.branch)
        if ($errorKeys.ContainsKey($k)) { [void]$newErrorDetails.Add($d) }
    }
    $script:state.errorDetails = $newErrorDetails

    $newPushFailDetails = [System.Collections.ArrayList]@()
    foreach ($d in @($script:state.pushFailDetails)) {
        if ($pushFailKeys.ContainsKey([string]$d.branch)) { [void]$newPushFailDetails.Add($d) }
    }
    $script:state.pushFailDetails = $newPushFailDetails
}

function Restore-LiveSummaryStateFromRunState {
    # Rebuilds the in-memory summary state from run-state.json so a resumed run does not restart the live summary from scratch.
    if (-not $script:resuming -or $null -eq $script:runState -or $null -eq $script:runState.nodes) { return }
    $nodeNames = @($script:runState.nodes.Keys | Sort-Object)
    foreach ($branch in $nodeNames) {
        $saved = $script:runState.nodes[$branch]
        if ($null -eq $saved) { continue }
        $source = if ($saved.source) { [string]$saved.source } else { 'unknown' }
        $phase = [string]$saved.phase
        switch ($phase) {
            'pushed' {
                [void]$script:state.updated.Add([string]$branch)
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'updated' -Reason 'merged and pushed to remote'
            }
            'up-to-date' {
                [void]$script:state.skipped.Add([string]$branch)
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'up-to-date' -Reason 'already contains the source changes'
            }
            'conflict' {
                [void]$script:state.conflicts.Add("$source -> $branch")
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'conflict' -Reason 'merge conflict - branch left unchanged'
            }
            'conflict-skipped' {
                [void]$script:state.conflicts.Add("$source -> $branch")
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'conflict' -Reason 'merge conflict - branch left unchanged'
            }
            'test-failed' {
                [void]$script:state.testFails.Add("$source -> $branch")
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'test-failed' -Reason 'tests failed - branch not pushed'
            }
            'push-failed' {
                [void]$script:state.pushFails.Add([string]$branch)
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'push-failed' -Reason 'push rejected (branch protection or remote moved)'
            }
            'error' {
                [void]$script:state.errors.Add("$source -> $branch")
                Upsert-BranchResult -Branch ([string]$branch) -Source $source -Action 'error' -Reason 'unexpected error'
            }
            'tested' { }
            default { }
        }
    }
}

function Invoke-Git {
    # Runs git and returns its combined output. Throws on failure unless -MustSucceed $false (then check $LASTEXITCODE).
    param(
        [string[]]$ArgList,
        [string]$Dir,
        [bool]$MustSucceed = $true
    )
    # Windows PowerShell 5.1: with $ErrorActionPreference='Stop', a native command
    # writing to stderr (e.g. git fetch progress "From <url>") combined with 2>&1
    # raises a terminating RemoteException. Scope the native call under
    # 'Continue' so git stderr is captured as output instead of crashing, then
    # restore the script-level preference.
    $previousEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = if ($Dir) {
            & git -C $Dir @ArgList 2>&1
        }
        else {
            & git @ArgList 2>&1
        }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousEap
    }
    if ($MustSucceed -and $code -ne 0) {
        throw "git $($ArgList -join ' ') failed (exit $code): $($output -join ' | ')"
    }
    return $output
}

function Invoke-GithubApi {
    # Calls the GitHub REST API with the run's token and returns the raw web response.
    param(
        [string]$Method = 'GET',
        [string]$Path,
        [string]$Body = $null
    )
    $uri = "https://api.github.com/$Path"
    $headers = @{
        Authorization = "Bearer $($script:token)"
        Accept        = 'application/vnd.github+json'
        'User-Agent'  = 'sobe-cascade-merge'
    }
    $params = @{
        Uri             = $uri
        Headers         = $headers
        Method          = $Method
        UseBasicParsing = $true
        ErrorAction     = 'Stop'
        TimeoutSec      = 60      # a hung connection must fail, not block the run forever
    }
    if ($Body) {
        $params.Body        = $Body
        $params.ContentType = 'application/json'
    }
    return (Invoke-WebRequest @params)
}

function Invoke-GithubApiJson {
    # Same as Invoke-GithubApi, but returns the parsed JSON body ($null when the body is empty).
    param(
        [string]$Method = 'GET',
        [string]$Path,
        [string]$Body = $null
    )
    $resp = Invoke-GithubApi -Method $Method -Path $Path -Body $Body
    if ([string]::IsNullOrWhiteSpace($resp.Content)) {
        return $null
    }
    return ($resp.Content | ConvertFrom-Json)
}

function Get-AllPages {
    # Fetches every page (100 items each) of a repos/<owner>/<repo>/<Path> list endpoint.
    param([string]$Path)
    $all = @()
    $page = 0
    do {
        $page++
        $base = "repos/$script:repoFullName/$Path"
        $sep  = if ($base -match '\?') { '&' } else { '?' }
        $resp = Invoke-GithubApi -Path "$base$sep`per_page=100&page=$page"
        $items = @($resp.Content | ConvertFrom-Json)
        $all  += $items
    } while (@($items).Count -ge 100)
    return $all
}

function Resolve-RemoteOwnerRepo {
    # Extracts "owner/repo" from an https or ssh GitHub remote URL; $null if it does not match.
    param([string]$Url)
    $u = [string]$Url
    $m = [regex]::Match($u, '^(?:https?://|git@|ssh://git@)[^/:]*[:/]([^/]+)/([^/]+?)(?:\.git)?/?$')
    if ($m.Success) {
        return "$($m.Groups[1].Value)/$($m.Groups[2].Value)"
    }
    return $null
}

function Resolve-RepoFullName {
    # Returns "owner/repo" from GITHUB_REPOSITORY, else from the origin remote URL.
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_REPOSITORY)) {
        return $env:GITHUB_REPOSITORY.Trim()
    }
    try {
        $url = ((& git config --get remote.origin.url) | Select-Object -First 1)
        if ($url) {
            $parsed = Resolve-RemoteOwnerRepo -Url $url
            if ($parsed) { return $parsed }
        }
    }
    catch { }
    return $null
}

function Resolve-DefaultBranch {
    # Prefer the local symbolic ref origin/HEAD (set by a normal clone / checkout).
    $head = Invoke-Git -ArgList @('symbolic-ref', '--quiet', '--short', 'refs/remotes/origin/HEAD') -MustSucceed $false
    if ($LASTEXITCODE -eq 0 -and $head) {
        $name = ((([string]$head | Select-Object -First 1)).Trim() -replace '^origin/', '')
        if ($name) { return $name }
    }
    $remoteUrl = ((& git remote get-url origin 2>$null) | Select-Object -First 1)
    if (-not [string]::IsNullOrWhiteSpace($remoteUrl)) {
        $lines = @(Invoke-Git -ArgList @('ls-remote', '--symref', $remoteUrl, 'HEAD') -MustSucceed $false)
        foreach ($line in $lines) {
            $m = [regex]::Match([string]$line, '^ref:\s+refs/heads/(\S+)\s+HEAD$')
            if ($m.Success) { return $m.Groups[1].Value }
        }
        foreach ($candidate in @('main', 'master', 'develop')) {
            $null = Invoke-Git -ArgList @('ls-remote', '--exit-code', '--heads', $remoteUrl, "refs/heads/$candidate") -MustSucceed $false
            if ($LASTEXITCODE -eq 0) { return $candidate }
        }
    }
    return $null
}

function Get-GitHubToken {
    # Returns GITHUB_TOKEN, else the github.com password stored by git's credential helper.
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        return $env:GITHUB_TOKEN
    }
    $credentialInput = "protocol=https`nhost=github.com`n`n"
    $prevEncoding = $OutputEncoding
    $OutputEncoding = [System.Text.Encoding]::ASCII
    try {
        $credOut = $credentialInput | & git credential fill 2>&1
    }
    finally {
        $OutputEncoding = $prevEncoding
    }
    if (-not $credOut -or $LASTEXITCODE -ne 0) {
        throw 'git credential fill failed for github.com. Run "git pull" once so Git Credential Manager stores your credentials, then retry.'
    }
    $token = ''
    foreach ($line in @($credOut)) {
        if ($line -like 'password=*') {
            $token = $line.Substring(9)
            break
        }
    }
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw 'No GitHub token found in git credentials. Run "git pull" once to store credentials and retry.'
    }
    return $token.Trim()
}

function Get-OpenPrs {
    # Lists the open PRs, oldest first, with the fields the branch plan needs.
    $items = Get-AllPages -Path 'pulls?state=open&sort=created&direction=asc'
    $prs = @()
    foreach ($p in $items) {
        $headRepo = $null
        if ($p.head.PSObject.Properties['repo'] -and $null -ne $p.head.repo) {
            $headRepo = [string]$p.head.repo.full_name
        }
        $authorLogin = ''
        if ($p.PSObject.Properties['user'] -and $null -ne $p.user) {
            $authorLogin = [string]$p.user.login
        }
        $prs += [pscustomobject]@{
            Number            = [int]$p.number
            HeadRefName       = [string]$p.head.ref
            BaseRefName       = [string]$p.base.ref
            AuthorLogin       = $authorLogin
            IsCrossRepository = (-not $headRepo) -or ($headRepo -ne $script:repoFullName)
            CreatedAt         = [string]$p.created_at
        }
    }
    return @($prs | Sort-Object @{
            Expression = { [datetime]$_.CreatedAt }
            Descending = $false
        })
}

function Get-ClosedPrsForHead {
    # Closed (including merged) PRs whose head is $Branch in this repository.
    param([string]$Branch)
    $owner = ([string]$script:repoFullName).Split('/')[0]
    $head = [uri]::EscapeDataString("${owner}:$Branch")
    $items = Get-AllPages -Path "pulls?state=closed&head=$head"
    return @($items | Where-Object { [string]$_.head.ref -eq $Branch } | ForEach-Object {
            [pscustomobject]@{
                Number      = [int]$_.number
                BaseRefName = [string]$_.base.ref
                Merged      = -not [string]::IsNullOrWhiteSpace([string]$_.merged_at)
            }
        })
}

function Test-GitRef {
    # True when origin/<Ref> exists as a remote-tracking branch.
    param(
        [string]$Dir,
        [string]$Ref
    )
    $out = Invoke-Git -ArgList @('show-ref', '--verify', '--quiet', "refs/remotes/origin/$Ref") -Dir $Dir -MustSucceed $false
    return ($LASTEXITCODE -eq 0) -and (-not $out)
}

function Get-ReleasePrefixBase {
    # The configured releasePrefix may be written either as a plain prefix
    # ('Release-') or with a trailing wildcard ('Release-*'). Both must mean the
    # same thing. Previously the value was pasted into "$prefix*", so
    # 'Release-*' became 'Release-**' and matched no real branch at all.
    $p = [string]$script:releasePrefix
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    while ($p.EndsWith('*') -or $p.EndsWith('?')) { $p = $p.Substring(0, $p.Length - 1) }
    return $p
}

function Test-ReleasePrefix {
    param([string]$Name)
    $base = Get-ReleasePrefixBase
    if ([string]::IsNullOrWhiteSpace($base)) { return $false }
    return $Name.StartsWith($base, [System.StringComparison]::Ordinal)
}

function Test-SkipPrefix {
    param([string]$Name)
    foreach ($p in @($script:skipPrefixes)) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and $Name.StartsWith($p, [System.StringComparison]::Ordinal)) {
            return $true
        }
    }
    return $false
}

function Test-BranchExcluded {
    param([string]$BranchName)
    if ([string]::IsNullOrWhiteSpace($BranchName)) { return $false }
    # Check exact match in exclude list
    if (@($script:exclude) -contains $BranchName) {
        return $true
    }
    # Check wildcard patterns in excludePatterns
    foreach ($pattern in @($script:excludePatterns)) {
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }
        if ($BranchName -like $pattern) {
            return $true
        }
    }
    return $false
}

function Get-BranchExcludeReason {
    param([string]$BranchName)
    if ([string]::IsNullOrWhiteSpace($BranchName)) { return $null }
    if (@($script:exclude) -contains $BranchName) {
        return 'excluded by config exclude list'
    }
    foreach ($pattern in @($script:excludePatterns)) {
        if ([string]::IsNullOrWhiteSpace($pattern)) { continue }
        if ($BranchName -like $pattern) {
            return "excluded by config excludePatterns ($pattern)"
        }
    }
    return $null
}

function Test-PRExcluded {
    param([int]$PrNumber)
    if ($PrNumber -le 0) { return $false }
    return (@($script:excludePRs) -contains $PrNumber)
}

function Invoke-GitFetch {
    # Fetches origin, retrying without --prune if pruning fails.
    param([string]$Dir)
    $null = Invoke-Git -ArgList @('fetch', '--prune', 'origin') -Dir $Dir -MustSucceed $false
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'cascade-merge:fetch=retry-without-prune'
        $null = Invoke-Git -ArgList @('fetch', 'origin') -Dir $Dir -MustSucceed $true
    }
}

# --- crash recovery for the user's local workspace ---------------------------
# Older versions stashed the person's uncommitted work and switched their repo to the main
# branch, writing recovery.json so a killed run could be undone. The checkout is no longer
# touched, but a recovery.json left by an older version is still honoured once.

function Get-RecoveryFilePath {
    return (Resolve-CascadeMergeFilePath -Path 'state\recovery.json')
}

function Clear-RecoveryState {
    try {
        $path = Get-RecoveryFilePath
        if ($path -and (Test-Path -LiteralPath $path)) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
    catch { }
}

function Restore-FromPreviousRun {
    # Runs at the start of every run. If a previous run died before restoring the person's
    # workspace, put their branch and uncommitted changes back first.
    $path = Get-RecoveryFilePath
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    $rec = $null
    try { $rec = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json }
    catch {
        Write-Host "::warning::recovery.json is unreadable; ignoring it ($path)"
        Clear-RecoveryState
        return
    }
    if ($null -eq $rec) { Clear-RecoveryState; return }

    # Another cascade-merge run may still be active on this repo: do not touch anything.
    $oldPid = 0
    try { $oldPid = [int]$rec.pid } catch { $oldPid = 0 }
    if ($oldPid -gt 0 -and $oldPid -ne $PID) {
        $proc = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
        if ($proc -and $proc.ProcessName -match 'powershell|pwsh') {
            Write-Host "::warning::another cascade-merge run (pid $oldPid) appears to be active; skipping workspace recovery"
            return
        }
    }

    $dir = [string]$rec.repoRoot
    if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir)) {
        Write-Host "::warning::recovery: repo '$dir' no longer exists; discarding recovery state"
        Clear-RecoveryState
        return
    }

    Write-Host ''
    Write-Host 'cascade-merge: a previous run did not finish cleanly - restoring your workspace first'
    $head = [string]$rec.originalHead
    $stashRef = [string]$rec.stashRef

    $dirty = @(Invoke-Git -ArgList @('status', '--porcelain') -Dir $dir -MustSucceed $false | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($dirty.Count -gt 0) {
        # The working tree has changes made after the crash. Do not switch branches or apply a
        # stash on top of them; tell the person exactly how to recover by hand.
        Write-Host '::warning::recovery: your working tree has uncommitted changes, so nothing was switched or applied automatically.'
        if ($head)     { Write-Host "  original branch/commit: $head   (git checkout $head)" }
        if ($stashRef) { Write-Host "  your stashed work:      git stash apply $stashRef" }
        Clear-RecoveryState
        return
    }

    if (-not [string]::IsNullOrWhiteSpace($head)) {
        Write-Host "cascade-merge:recovery=checkout $head"
        Invoke-Git -ArgList @('checkout', '--quiet', $head) -Dir $dir -MustSucceed $false | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "::warning::recovery: could not check out '$head'. Run: git checkout $head"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($stashRef)) {
        $hashes = @(Invoke-Git -ArgList @('stash', 'list', '--format=%H') -Dir $dir -MustSucceed $false)
        $stashName = $null
        for ($i = 0; $i -lt $hashes.Count; $i++) {
            if (([string]$hashes[$i]).Trim() -eq $stashRef) { $stashName = "stash@{$i}"; break }
        }
        if (-not $stashName) {
            Write-Host 'cascade-merge:recovery=stash not in stash list (already restored); nothing to apply'
        }
        else {
            Write-Host "cascade-merge:recovery=restore local changes from $stashName"
            $applyOut = Invoke-Git -ArgList @('stash', 'apply', $stashRef) -Dir $dir -MustSucceed $false
            if ($LASTEXITCODE -eq 0) {
                Invoke-Git -ArgList @('stash', 'drop', $stashName) -Dir $dir -MustSucceed $false | Out-Null
                Write-Host 'cascade-merge:recovery=done (your uncommitted changes are back)'
            }
            else {
                Write-Host '::warning::recovery: could not apply your stashed changes; they remain in the stash list'
                Write-Host $applyOut
                Write-Host ("  recover with: git stash apply {0}" -f $stashRef)
            }
        }
    }
    Clear-RecoveryState
}

# --- run lock, process helpers and resumable run state ---------------------------
# state/run.lock      : exists while a run is active; holds the owner's pid. A lock whose owner
#                       is gone (killed run) is "stale" and is taken over by the next run.
# state/run-state.json: what the run has finished, per branch (phase + commit ids). A run that
#                       did not finish leaves it behind so the next run can resume it.
# refs/cascade-merge/<runId>/<branch>: git ref that keeps a finished merge commit alive across
#                       restarts, so a resume never has to redo (or re-resolve) that merge.

function Get-RunStatePath { return (Resolve-CascadeMergeFilePath -Path 'state\run-state.json') }
function Get-RunLockPath  { return (Resolve-CascadeMergeFilePath -Path 'state\run.lock') }

function Test-RunnerProcessAlive {
    # True when the pid is still a PowerShell process that started before the lock was written (not a reused pid).
    param([int]$ProcId, [string]$StartedAt)
    if ($ProcId -le 0) { return $false }
    $proc = Get-Process -Id $ProcId -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    if ($proc.ProcessName -notmatch 'powershell|pwsh') { return $false }
    if (-not [string]::IsNullOrWhiteSpace($StartedAt)) {
        try {
            $started = [datetime]::Parse($StartedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            # A process that started AFTER the lock was written is a different process that reused the pid.
            if ($proc.StartTime.ToUniversalTime() -gt $started.AddSeconds(5)) { return $false }
        }
        catch { }
    }
    return $true
}

function Enter-RunLock {
    # Takes the run lock. Returns $false when another live run holds it; a lock left by a dead process is taken over.
    $path = Get-RunLockPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $myStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    $payload = (@{ pid = $PID; startedAt = $myStart } | ConvertTo-Json -Compress)
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $fs = $null
        try {
            # CreateNew is atomic: only one process can create the file.
            $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Dispose()
            $script:lockHeld = $true
            return $true
        }
        catch {
            if ($fs) { $fs.Dispose() }
            if (-not (Test-Path -LiteralPath $path)) { throw }
            $owner = $null
            for ($i = 0; $i -lt 3 -and $null -eq $owner; $i++) {
                try { $owner = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { Start-Sleep -Milliseconds 200 }
            }
            $ownerPid = 0
            if ($owner) { try { $ownerPid = [int]$owner.pid } catch { $ownerPid = 0 } }
            if ($owner -and (Test-RunnerProcessAlive -ProcId $ownerPid -StartedAt ([string]$owner.startedAt))) {
                $script:lockOwnerPid = $ownerPid
                return $false
            }
            Write-Host "cascade-merge:lock=stale (previous owner pid $ownerPid is not running); taking over"
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
    return $false
}

function Exit-RunLock {
    # Releases the run lock if this process owns it.
    if (-not $script:lockHeld) { return }
    try {
        $path = Get-RunLockPath
        if (Test-Path -LiteralPath $path) {
            $o = $null
            try { $o = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { }
            if ($null -eq $o -or [int]$o.pid -eq $PID) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        }
    }
    catch { }
    $script:lockHeld = $false
}

# Windows Job Object helper. A process placed in a job takes every process it later starts with it,
# even if an intermediate parent has exited (git -> hook shell -> sleep), so a hung step can be
# killed completely by closing the job. Closing the handle kills everything still inside.
if (-not ('CascadeMergeJob' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
public static class CascadeMergeJob {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr attrs, string name);
    [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint length);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [StructLayout(LayoutKind.Sequential)] struct BasicLimits {
        public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
        public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)] struct IoCounters {
        public ulong ReadOps; public ulong WriteOps; public ulong OtherOps; public ulong ReadBytes; public ulong WriteBytes; public ulong OtherBytes;
    }
    [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits {
        public BasicLimits Basic; public IoCounters Io; public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed;
    }
    static readonly ConcurrentDictionary<string, IntPtr> Jobs = new ConcurrentDictionary<string, IntPtr>();
    public static bool Assign(string key, IntPtr processHandle) {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) return false;
        ExtendedLimits limits = new ExtendedLimits();
        limits.Basic.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int size = Marshal.SizeOf(typeof(ExtendedLimits));
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try {
            Marshal.StructureToPtr(limits, buffer, false);
            if (!SetInformationJobObject(job, 9, buffer, (uint)size)) { CloseHandle(job); return false; }
        } finally { Marshal.FreeHGlobal(buffer); }
        if (!AssignProcessToJobObject(job, processHandle)) { CloseHandle(job); return false; }
        Jobs[key] = job;
        return true;
    }
    // Closes the job: every process still inside it is killed.
    public static void Release(string key) {
        IntPtr job;
        if (Jobs.TryRemove(key, out job)) CloseHandle(job);
    }
}
"@
}

function Stop-ProcessTree {
    # Kills a process and all of its child processes.
    param([int]$ProcId)
    if ($ProcId -le 0 -or $ProcId -eq $PID) { return }
    try { & taskkill.exe /PID $ProcId /T /F 2>&1 | Out-Null } catch { }
    try { $p = Get-Process -Id $ProcId -ErrorAction SilentlyContinue; if ($p) { $p.Kill() } } catch { }
}

function Stop-ProcessesUsingPath {
    # Kills (with their children) the processes whose command line mentions $Path. Used when a
    # git merge running inside a worktree hangs: its command line contains the worktree path.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    try {
        # One snapshot up front: killing a parent first would re-parent its children and hide them
        # from a later lookup, so collect the whole family before killing anything.
        $all = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        $kill = New-Object 'System.Collections.Generic.HashSet[int]'
        $queue = New-Object System.Collections.Generic.Queue[int]
        foreach ($p in $all) {
            if ($p.ProcessId -ne $PID -and $p.CommandLine -and ($p.CommandLine.IndexOf($Path, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                if ($kill.Add([int]$p.ProcessId)) { $queue.Enqueue([int]$p.ProcessId) }
            }
        }
        while ($queue.Count -gt 0) {
            $parentId = $queue.Dequeue()
            foreach ($c in $all) {
                if ([int]$c.ParentProcessId -eq $parentId -and [int]$c.ProcessId -ne $PID) {
                    if ($kill.Add([int]$c.ProcessId)) { $queue.Enqueue([int]$c.ProcessId) }
                }
            }
        }
        foreach ($id in $kill) { Stop-ProcessTree -ProcId $id }
    }
    catch {
        Write-Host "::warning::could not stop stuck processes under ${Path}: $($_.Exception.Message)"
    }
}

function Invoke-ProcessWithTimeout {
    # Runs a program attached to this console (output streams as usual) and kills its whole
    # process tree if it runs longer than $TimeoutSec. Returns @{ ExitCode; TimedOut }.
    param([string]$FilePath, [string]$Arguments, [string]$WorkingDirectory, [int]$TimeoutSec)
    $startParams = @{ FilePath = $FilePath; NoNewWindow = $true; PassThru = $true; ErrorAction = 'Stop' }
    if (-not [string]::IsNullOrWhiteSpace($Arguments)) { $startParams.ArgumentList = $Arguments }
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) { $startParams.WorkingDirectory = $WorkingDirectory }
    $p = Start-Process @startParams
    [void]$p.Handle    # cache the handle so ExitCode stays readable after the process ends
    $jobKey = "proc:$($p.Id)"
    try { [void][CascadeMergeJob]::Assign($jobKey, $p.Handle) } catch { }
    if ($TimeoutSec -le 0) { $TimeoutSec = 86400 }
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        Write-Host "::error::process '$FilePath' exceeded $TimeoutSec s; killing it"
        try { [CascadeMergeJob]::Release($jobKey) } catch { }
        Stop-ProcessTree -ProcId $p.Id
        try { [void]$p.WaitForExit(5000) } catch { }
        return @{ ExitCode = 124; TimedOut = $true }
    }
    $p.WaitForExit()
    try { [CascadeMergeJob]::Release($jobKey) } catch { }
    return @{ ExitCode = [int]$p.ExitCode; TimedOut = $false }
}

function Get-NowIso { return (Get-Date).ToUniversalTime().ToString('o') }

function Save-RunState {
    # Writes run-state.json.
    if ($null -eq $script:runState) { return }
    try {
        $script:runState.lastActivity = Get-NowIso
        $script:runState.pid = $PID
        $path = Get-RunStatePath
        $dir = Split-Path -Parent $path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $tmp = $path + '.tmp'
        # Temp file + rename: a crash mid-write can never leave a half-written state file.
        Set-Content -LiteralPath $tmp -Value ($script:runState | ConvertTo-Json -Depth 6) -Encoding utf8
        Move-Item -LiteralPath $tmp -Destination $path -Force
    }
    catch {
        Write-Host "::warning::could not save run state: $($_.Exception.Message)"
    }
}

function Get-PhaseText {
    # Keep in sync with the same map in cascade-merge-supervised.ps1.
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

function Format-TimeLocal {
    # Converts an ISO timestamp to local "yyyy-MM-dd HH:mm"; returns the input unchanged if it cannot be parsed.
    param([string]$Iso)
    try { return ([datetime]::Parse($Iso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)).ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
    catch { return $Iso }
}

function Read-RunStateFile {
    # Loads run-state.json as a hashtable; $null when it is missing or unreadable.
    $path = Get-RunStatePath
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $o = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($null -eq $o -or [string]::IsNullOrWhiteSpace([string]$o.runId)) { throw 'missing runId' }
        $nodes = @{}
        if ($o.PSObject.Properties['nodes'] -and $null -ne $o.nodes) {
            foreach ($p in $o.nodes.PSObject.Properties) {
                $h = @{}
                foreach ($q in $p.Value.PSObject.Properties) { $h[$q.Name] = $q.Value }
                $nodes[$p.Name] = $h
            }
        }
        return @{
            version      = 1
            runId        = [string]$o.runId
            status       = [string]$o.status
            mainBranch   = [string]$o.mainBranch
            startedAt    = [string]$o.startedAt
            lastActivity = [string]$o.lastActivity
            pid          = 0
            nodes        = $nodes
        }
    }
    catch {
        Write-Host "::warning::run-state.json is unreadable ($($_.Exception.Message)); ignoring it and starting a fresh run"
        return $null
    }
}

function Get-NodeState {
    param([string]$Branch)
    if ($null -eq $script:runState) { return $null }
    if ($script:runState.nodes.ContainsKey($Branch)) { return $script:runState.nodes[$Branch] }
    return $null
}

function Set-NodeState {
    # Merges $Fields into the saved progress of one branch and writes the state file.
    param([string]$Branch, [hashtable]$Fields)
    if ($null -eq $script:runState) { return }
    if (-not $script:runState.nodes.ContainsKey($Branch)) { $script:runState.nodes[$Branch] = @{} }
    foreach ($k in $Fields.Keys) { $script:runState.nodes[$Branch][$k] = $Fields[$k] }
    $script:runState.nodes[$Branch]['updatedAt'] = Get-NowIso
    Save-RunState
}

function Get-CheckpointRef {
    # Name of the git ref that keeps this branch's merge commit alive for a resume.
    param([string]$Branch)
    $safe = ($Branch -replace '[^A-Za-z0-9._/-]', '_')
    return "refs/cascade-merge/$($script:runId)/$safe"
}

function Save-MergeCheckpoint {
    # Called once a merge (clean, or conflict-resolved) is committed. Keeps the merge commit alive
    # in a git ref and records it, so a resume reuses it instead of merging/resolving again.
    param([hashtable]$Node, [string]$WorkDir)
    if ($null -eq $script:runState) { return }
    $head = [string]((Invoke-Git -ArgList @('rev-parse', 'HEAD') -Dir $WorkDir -MustSucceed $false) | Select-Object -First 1)
    $head = $head.Trim()
    if ([string]::IsNullOrWhiteSpace($head)) { return }
    Invoke-Git -ArgList @('merge-base', '--is-ancestor', "origin/$($Node.Source)", 'HEAD') -Dir $WorkDir -MustSucceed $false | Out-Null
    if ($LASTEXITCODE -ne 0) { return }    # merge not finished: nothing to checkpoint
    Invoke-Git -ArgList @('update-ref', (Get-CheckpointRef -Branch $Node.Branch), $head) -Dir $WorkDir -MustSucceed $false | Out-Null
    Set-NodeState -Branch $Node.Branch -Fields @{ phase = 'merged'; mergeCommit = $head; wtPath = '' }
    Write-Host "cascade-merge:checkpoint=merged $($Node.Branch) $($head.Substring(0, [Math]::Min(7, $head.Length)))"
}

function Clear-NodeCheckpoint {
    # Drops a branch's saved progress: its checkpoint ref, its kept worktree and its state entry.
    param([string]$Branch, [string]$RepoDir)
    if ($null -eq $script:runState) { return }
    $saved = Get-NodeState -Branch $Branch
    if ($RepoDir) {
        Invoke-Git -ArgList @('update-ref', '-d', (Get-CheckpointRef -Branch $Branch)) -Dir $RepoDir -MustSucceed $false | Out-Null
    }
    if ($saved -and $saved.wtPath -and (Test-Path -LiteralPath ([string]$saved.wtPath))) {
        Remove-MergeWorktree -RepoDir $RepoDir -WorkDir ([string]$saved.wtPath)
    }
    [void]$script:runState.nodes.Remove($Branch)
    Save-RunState
}

function Get-ResumableCheckpoint {
    # Returns the saved progress for this node if it is still valid, else $null.
    #   @{ Kind = 'merged';   Commit = <sha> }   a finished merge to continue from (tests/push next)
    #   @{ Kind = 'conflict'; WtPath = <dir> }   a merge still in conflict, kept in its worktree
    param([hashtable]$Node, [string]$RepoDir, [string]$BaseSha, [string]$SourceSha)
    if (-not $script:resuming -or $null -eq $script:runState) { return $null }
    $branch = [string]$Node.Branch
    $saved = Get-NodeState -Branch $branch
    if ($null -eq $saved) { return $null }
    if ([string]$saved.source -ne [string]$Node.Source -or [string]$saved.baseSha -ne $BaseSha -or [string]$saved.sourceSha -ne $SourceSha) {
        Write-Host "cascade-merge:checkpoint-discarded $branch (origin moved since it was saved); redoing this branch from scratch"
        Clear-NodeCheckpoint -Branch $branch -RepoDir $RepoDir
        return $null
    }
    if ($saved.mergeCommit) {
        $refSha = [string]((Invoke-Git -ArgList @('rev-parse', '--verify', '--quiet', (Get-CheckpointRef -Branch $branch)) -Dir $RepoDir -MustSucceed $false) | Select-Object -First 1)
        if ($LASTEXITCODE -eq 0 -and $refSha.Trim() -eq [string]$saved.mergeCommit) {
            return @{ Kind = 'merged'; Commit = [string]$saved.mergeCommit }
        }
        Write-Host "cascade-merge:checkpoint-discarded $branch (saved merge commit is missing); redoing this branch from scratch"
        Clear-NodeCheckpoint -Branch $branch -RepoDir $RepoDir
        return $null
    }
    if ([string]$saved.phase -eq 'conflict') {
        $wt = [string]$saved.wtPath
        if ($wt -and (Test-Path -LiteralPath $wt)) {
            Invoke-Git -ArgList @('rev-parse', '--verify', '--quiet', 'MERGE_HEAD') -Dir $wt -MustSucceed $false | Out-Null
            if ($LASTEXITCODE -eq 0) { return @{ Kind = 'conflict'; WtPath = $wt } }
        }
        Write-Host "cascade-merge:checkpoint-discarded $branch (the merge in conflict is gone); redoing this branch from scratch"
        Clear-NodeCheckpoint -Branch $branch -RepoDir $RepoDir
        return $null
    }
    # Saved progress is only "started" (nothing finished yet): the caller simply starts this branch over.
    return $null
}

function Initialize-RunState {
    # Decides fresh vs resume and prepares $script:runState. Called once the plan is known.
    $loaded = Read-RunStateFile
    # NOTE: must not be named $resume/$Resume - that would shadow the [switch]$Resume parameter
    # (PowerShell is case-insensitive) and make -Resume silently do nothing.
    $doResume = $false
    if ($null -ne $loaded -and $loaded.status -ne 'complete' -and $loaded.mainBranch -eq $script:mainBranch) {
        if ($Fresh) {
            Write-Host 'cascade-merge: -Fresh given; discarding the interrupted run'
        }
        else {
            $resumeLines = New-Object System.Collections.Generic.List[string]
            $resumeLines.Add('A PREVIOUS SYNC DID NOT FINISH')
            $resumeLines.Add('')
            $resumeLines.Add(("Started: {0}    Last activity: {1}" -f (Format-TimeLocal $loaded.startedAt), (Format-TimeLocal $loaded.lastActivity)))
            $resumeLines.Add('')
            $resumeLines.Add('Progress so far:')
            $nodeKeys = @($loaded.nodes.Keys | Sort-Object)
            if ($nodeKeys.Count -eq 0) { $resumeLines.Add('  (no branch was started yet)') }
            foreach ($k in $nodeKeys) {
                $n = $loaded.nodes[$k]
                $from = if ($n.source) { " (from $($n.source))" } else { '' }
                $resumeLines.Add(("  - {0}{1}: {2}" -f $k, $from, (Get-PhaseText ([string]$n.phase))))
            }
            $resumeLines.Add('Branches not listed have not started yet.')
            $resumeLines.Add('')
            $resumeLines.Add("If you continue, origin is checked first: a branch that changed on the remote since then is merged again.")

            Write-Host ''
            foreach ($line in $resumeLines) { Write-Host "  $line" }
            Write-Host ''
            $doResume = $true
            if ($Resume) {
                Write-Host 'cascade-merge: -Resume given; continuing where it stopped'
            }
            else {
                Write-Host 'cascade-merge: run detected unfinished state data in state/run-state.json; resuming from saved progress'
                Write-Host 'cascade-merge: continuing the interrupted run where it stopped (use -Fresh to start over)'
            }
        }
    }
    elseif ($Resume) {
        Write-Host 'cascade-merge: -Resume given but there is no interrupted run to resume; starting a fresh run'
    }
    if ($doResume) {
        $script:runId = $loaded.runId
        $script:runState = $loaded
        $script:runState.status = 'running'
        $script:resuming = $true
        Write-Host "cascade-merge:resume=yes runId=$($script:runId)"
    }
    else {
        if ($null -ne $loaded) { $script:discardedNodes = $loaded.nodes }
        $script:runId = (Get-Date -Format 'yyyyMMddHHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 4))
        $script:runState = @{
            version = 1; runId = $script:runId; status = 'running'; mainBranch = $script:mainBranch
            startedAt = Get-NowIso; lastActivity = Get-NowIso; pid = $PID; nodes = @{}
        }
        Write-Host "cascade-merge:resume=no (fresh run) runId=$($script:runId)"
    }
    Save-RunState
}

function Remove-StaleCheckpoints {
    # After the workspace is ready: delete checkpoint refs of OTHER runs and worktrees left by a
    # discarded run, so nothing accumulates.
    param([string]$RepoDir)
    if ($null -eq $script:runState) { return }
    if ($script:discardedNodes) {
        foreach ($k in @($script:discardedNodes.Keys)) {
            $wt = [string]$script:discardedNodes[$k].wtPath
            if ($wt -and (Test-Path -LiteralPath $wt)) { Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $wt }
        }
        $script:discardedNodes = $null
    }
    $mine = "refs/cascade-merge/$($script:runId)/"
    $refs = @(Invoke-Git -ArgList @('for-each-ref', '--format=%(refname)', 'refs/cascade-merge/') -Dir $RepoDir -MustSucceed $false)
    foreach ($r in $refs) {
        $name = ([string]$r).Trim()
        if ($name -and -not $name.StartsWith($mine)) {
            Invoke-Git -ArgList @('update-ref', '-d', $name) -Dir $RepoDir -MustSucceed $false | Out-Null
        }
    }
}

function Complete-RunState {
    # The run finished normally (whatever the branch outcomes): nothing is left to resume.
    param([string]$RepoDir)
    if ($null -eq $script:runState) { return }
    if ($RepoDir -and $script:runId) {
        $refs = @(Invoke-Git -ArgList @('for-each-ref', '--format=%(refname)', "refs/cascade-merge/$($script:runId)/") -Dir $RepoDir -MustSucceed $false)
        foreach ($r in $refs) {
            $name = ([string]$r).Trim()
            if ($name) { Invoke-Git -ArgList @('update-ref', '-d', $name) -Dir $RepoDir -MustSucceed $false | Out-Null }
        }
    }
    try {
        $p = Get-RunStatePath
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
        # Summary snapshots were only needed while emails for this run were being sent.
        $stateDir = Resolve-CascadeMergeFilePath -Path 'state'
        if (Test-Path -LiteralPath $stateDir) {
            Get-ChildItem -LiteralPath $stateDir -Filter 'email-summary-*.md' -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
    $script:runState = $null
}

function Restore-LocalWorkspace {
    # Removes the merge worktrees, checks out the original branch again and re-applies the auto-stash.
    Remove-AllMergeWorktrees
    if (-not $script:usingLocalRepo -or [string]::IsNullOrWhiteSpace($script:localRepoRoot)) {
        return
    }
    $dir = $script:localRepoRoot
    if (-not [string]::IsNullOrWhiteSpace($script:originalHead)) {
        Write-Host "cascade-merge:workspace=restore $($script:originalHead)"
        Invoke-Git -ArgList @('checkout', '--quiet', $script:originalHead) -Dir $dir -MustSucceed $false | Out-Null
    }
    if ($script:didStash) {
        if ([string]::IsNullOrWhiteSpace($script:autoStashRef)) {
            Write-Host 'cascade-merge: restore local changes (stash ref unknown; popping top of stash list)'
            Invoke-Git -ArgList @('stash', 'pop') -Dir $dir -MustSucceed $false | Out-Null
        }
        else {
            Write-Host "cascade-merge: restore local changes from $script:autoStashRef"
            $applyOut = Invoke-Git -ArgList @('stash', 'apply', $script:autoStashRef) -Dir $dir -MustSucceed $false
            if ($LASTEXITCODE -eq 0) {
                # git stash drop rejects raw SHAs ("... is not a stash reference"), so map
                # the pinned SHA to its stash@{n} position before dropping.
                $stashRef = $null
                $hashes = @(Invoke-Git -ArgList @('stash', 'list', '--format=%H') -Dir $dir -MustSucceed $false)
                for ($i = 0; $i -lt $hashes.Count; $i++) {
                    $h = ([string]$hashes[$i]).Trim()
                    if ($h -eq $script:autoStashRef) { $stashRef = "stash@{$i}"; break }
                }
                if ($stashRef) {
                    $dropOut = Invoke-Git -ArgList @('stash', 'drop', $stashRef) -Dir $dir -MustSucceed $false
                    if ($LASTEXITCODE -ne 0) {
                        Write-Host "::warning::could not drop auto-stash ${stashRef}: $dropOut"
                    }
                }
                else {
                    Write-Host 'cascade-merge: auto-stash applied, but its SHA is not in the stash list; nothing to drop'
                }
            }
            else {
                # Leave the stash in place so nothing is lost; it is reported so it can be
                # recovered by hand with: git stash apply <ref>
                Write-Host 'cascade-merge: could not restore stashed changes; they remain in the stash list'
                Write-Host $applyOut
                Write-Host ("cascade-merge: recover with: git stash apply {0}" -f $script:autoStashRef)
            }
        }
        $script:didStash = $false
    }
    # Everything is back where it was: the recovery marker is no longer needed.
    Clear-RecoveryState
}

function Get-PhysicalNodeModules {
    # Returns the real node_modules folder of a project (following a junction); $null if there is none.
    param([string]$ProjectRoot)
    $link = Join-Path $ProjectRoot 'node_modules'
    if (-not (Test-Path -LiteralPath $link)) {
        return $null
    }
    $item = Get-Item -LiteralPath $link
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $target = $item.Target
        if ($target -is [array]) { $target = $target[0] }
        if (-not [string]::IsNullOrWhiteSpace([string]$target)) {
            return (Get-Item -LiteralPath ([string]$target)).FullName
        }
    }
    return (Get-Item -LiteralPath $link).FullName
}

function Invoke-Jest29 {
    # Runs the tests for one branch in the foreground (test hook, configured testCommand, or Jest 29). $true when they pass.
    param(
        [string]$SourceDir,
        [string]$Branch
    )
    # Test hook: CASCADE_MERGE_TEST_CMD points at a .cmd/.bat file that replaces jest (used by the
    # automated resume tests so they run in seconds without node_modules).
    if (-not [string]::IsNullOrWhiteSpace($env:CASCADE_MERGE_TEST_CMD)) {
        $sec = $script:testTimeoutSec
        Write-Host "cascade-merge:test=start $Branch (test hook command, timeout ${sec}s)"
        $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments ('/c ""{0}""' -f $env:CASCADE_MERGE_TEST_CMD) -WorkingDirectory $SourceDir -TimeoutSec $sec
        if ($r.TimedOut) { $script:lastTestOutput = @("tests timed out after $sec s and were stopped (branch not pushed)"); $script:runHadTimeout = $true }
        return (-not $r.TimedOut -and $r.ExitCode -eq 0)
    }
    if ($script:useTestCommand) {
        $sec = $script:testTimeoutSec
        Write-Host "cascade-merge:test=start $Branch (configured command, timeout ${sec}s)"
        Write-Host "cascade-merge:test=command $($script:testCmd)"
        try { [Console]::Out.Flush() } catch { }
        $r = Invoke-ProcessWithTimeout -FilePath 'cmd.exe' -Arguments ('/d /s /c "{0}"' -f $script:testCmd) -WorkingDirectory $SourceDir -TimeoutSec $sec
        if ($r.TimedOut) { $script:lastTestOutput = @("tests timed out after $sec s and were stopped (branch not pushed)"); $script:runHadTimeout = $true }
        return (-not $r.TimedOut -and $r.ExitCode -eq 0)
    }
    $physicalNm = Get-PhysicalNodeModules -ProjectRoot $SourceDir
    if (-not $physicalNm) {
        Write-Host "::error::node_modules missing for $Branch"
        return $false
    }
    $helper = $script:jestHelper
    if (-not $helper -or -not (Test-Path -LiteralPath $helper)) {
        $helper = Join-Path $PSScriptRoot 'run-jest29.cjs'
    }
    if (-not (Test-Path -LiteralPath $helper)) {
        Write-Host "::error::run-jest29.cjs missing next to cascade-merge.ps1"
        return $false
    }
    $sourceDirFull = (Get-Item -LiteralPath $SourceDir).FullName
    Write-Host "cascade-merge:test=start $Branch"
    Write-Host "cascade-merge:test=cwd $sourceDirFull"
    Write-Host "cascade-merge:test=runner $helper"
    Write-Host "cascade-merge:test=node_modules $physicalNm"
    try { [Console]::Out.Flush() } catch { }
    # Run jest under a timeout: a hung test run is killed (whole process tree) and the branch is
    # reported as failed instead of blocking every other branch forever.
    $sec = $script:testTimeoutSec
    $r = Invoke-ProcessWithTimeout -FilePath 'node' -Arguments ('"{0}" "{1}"' -f $helper, $sourceDirFull) -WorkingDirectory $sourceDirFull -TimeoutSec $sec
    if ($r.TimedOut) {
        $script:lastTestOutput = @("tests timed out after $sec s and were stopped (branch not pushed)")
        $script:runHadTimeout = $true
        return $false
    }
    return ($r.ExitCode -eq 0)
}

function Get-ParallelJestWorkers {
    # Jest --maxWorkers for each run, so that testParallel runs together share the CPU cores.
    $limit = [Math]::Max(1, [int]$script:testParallel)
    $cores = [Environment]::ProcessorCount
    if ($cores -lt 1) { $cores = 1 }
    return [Math]::Max(1, [Math]::Floor($cores / $limit))
}

function Get-JestLogTail {
    param([string]$Path, [int]$Count = 30)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Get-Content -LiteralPath $Path -Tail $Count -ErrorAction SilentlyContinue)
}

function Prepare-MergedBranch {
    # Checkpoints a merged branch and collects what the parallel test queue needs for it.
    param($Item, [string]$RepoDir)
    $node = $Item.Node
    $workDir = [string]$Item.WorkDir
    $branch = [string]$node.Branch
    Save-MergeCheckpoint -Node $node -WorkDir $workDir
    Test-CrashPoint "after-merge:$branch"
    $headSha = [string]((Invoke-Git -ArgList @('rev-parse', 'HEAD') -Dir $workDir -MustSucceed $false) | Select-Object -First 1)
    $headSha = $headSha.Trim()
    $saved = Get-NodeState -Branch $branch
    $null = Connect-SharedNodeModules -WorkDir $workDir -RepoDir $RepoDir
    Sync-GeneratedStyleTypes -WorkDir $workDir
    $reused = ($script:resuming -and $saved -and $headSha -and ([string]$saved.testedSha -eq $headSha))
    $partial = @()
    if ($Item.PartialFiles) { $partial = @($Item.PartialFiles) }
    return @{
        Node             = $node
        WorkDir          = $workDir
        HeadSha          = $headSha
        Reused           = [bool]$reused
        NeedsForeground  = ($script:useTestCommand -or ((-not $reused) -and -not (Get-PhysicalNodeModules -ProjectRoot $workDir)))
        PartialFiles     = $partial
    }
}

function Start-ParallelJest {
    # Starts Jest for one branch in the background, writing its output to a temp log file.
    param($Prepared)
    $branch = [string]$Prepared.Node.Branch
    $sourceDir = (Get-Item -LiteralPath $Prepared.WorkDir).FullName
    $helper = $script:jestHelper
    if (-not $helper -or -not (Test-Path -LiteralPath $helper)) {
        $helper = Join-Path $PSScriptRoot 'run-jest29.cjs'
    }
    if (-not (Test-Path -LiteralPath $helper)) { throw "run-jest29.cjs missing next to cascade-merge.ps1" }
    $safe = ($branch -replace '[^A-Za-z0-9._-]', '_')
    $cache = Join-Path $env:TEMP ("cascade-merge-jestcache-" + $safe)
    New-Item -ItemType Directory -Force -Path $cache | Out-Null
    $log = Join-Path $env:TEMP ("cascade-merge-jest-" + $safe + ".log")
    $err = Join-Path $env:TEMP ("cascade-merge-jest-" + $safe + ".err")
    $workers = Get-ParallelJestWorkers
    $arg = '"{0}" "{1}" "--cacheDirectory={2}" "--maxWorkers={3}"' -f $helper, $sourceDir, $cache, $workers
    Write-Host "cascade-merge:test=start $branch (parallel, maxWorkers=$workers)"
    Write-Host "cascade-merge:test=cwd $sourceDir"
    try { [Console]::Out.Flush() } catch { }
    $p = Start-Process -FilePath 'node' -ArgumentList $arg -WorkingDirectory $sourceDir -RedirectStandardOutput $log -RedirectStandardError $err -PassThru -WindowStyle Hidden -ErrorAction Stop
    [void]$p.Handle
    [void]$script:parallelJestPids.Add([int]$p.Id)
    return @{ Prepared = $Prepared; Process = $p; Log = $log; Err = $err; Started = Get-Date }
}

function Complete-ParallelJest {
    # $null while the process is still inside the timeout. Otherwise $true/$false.
    param($Job)
    $p = $Job.Process
    $remaining = $script:testTimeoutSec - ((Get-Date) - $Job.Started).TotalSeconds
    $timedOut = $false
    if (-not $p.HasExited) {
        if ($remaining -gt 0) { return $null }
        $timedOut = $true
        $script:runHadTimeout = $true
        Stop-ProcessTree -ProcId $p.Id
        try { [void]$p.WaitForExit(5000) } catch { }
    }
    else {
        $p.WaitForExit()
    }
    [void]$script:parallelJestPids.Remove([int]$p.Id)
    $prep = $Job.Prepared
    $branch = [string]$prep.Node.Branch
    Disconnect-WorktreeNodeModules -WorkDir $prep.WorkDir
    $tail = @(Get-JestLogTail -Path $Job.Log) + @(Get-JestLogTail -Path $Job.Err)
    $summary = @($tail | Where-Object { $_ -match '^(Test Suites:|Tests:|Time:)' })
    if ($timedOut -or [int]$p.ExitCode -ne 0) {
        $lines = @($tail | Select-Object -Last 25)
        if ($timedOut) { $lines = @("tests timed out after $($script:testTimeoutSec) s and were stopped (branch not pushed)") + $lines }
        if ($summary.Count -gt 0) { $summary | ForEach-Object { Write-Host $_ } }
        Set-BranchTestFailed -Node $prep.Node -OutputLines $lines
        return $false
    }
    if (-not $prep.Reused) { Set-NodeState -Branch $branch -Fields @{ phase = 'tested'; testedSha = $prep.HeadSha } }
    Write-Log -Label 'tests-passed' -Object @{ branch = $branch }
    Write-Host "cascade-merge:tests-passed $branch (parallel)"
    if ($summary.Count -gt 0) { $summary | ForEach-Object { Write-Host $_ } }
    return $true
}

function Start-WaveTests {
    # Starts queued test runs until testParallel are running. Reused and foreground-only branches are handled inline.
    $limit = [Math]::Max(1, [int]$script:testParallel)
    while ($script:waveRunning.Count -lt $limit -and $script:wavePending.Count -gt 0) {
        $prep = $script:wavePending.Dequeue()
        $branch = [string]$prep.Node.Branch
        if ($prep.Reused) {
            Write-Host "cascade-merge:test=reused $branch (tests already passed on this exact commit before the interruption)"
            $script:wavePassed[$branch] = $prep
            continue
        }
        if ($prep.NeedsForeground) {
            Write-Host "cascade-merge:test=parallel-fallback $branch (no shared node_modules; running this one in the foreground)"
            if (Test-Branch -WorkDir $prep.WorkDir -Branch $branch) {
                Set-NodeState -Branch $branch -Fields @{ phase = 'tested'; testedSha = $prep.HeadSha }
                $script:wavePassed[$branch] = $prep
            }
            else {
                Set-BranchTestFailed -Node $prep.Node -OutputLines $script:lastTestOutput
                $script:waveOk[$branch] = $false
            }
            Disconnect-WorktreeNodeModules -WorkDir $prep.WorkDir
            continue
        }
        try {
            $job = Start-ParallelJest -Prepared $prep
            [void]$script:waveRunning.Add($job)
        }
        catch {
            Register-BranchError -Node $prep.Node -ErrorRecord $_
            $script:waveOk[$branch] = $false
            Disconnect-WorktreeNodeModules -WorkDir $prep.WorkDir
        }
    }
}

function Harvest-WaveTests {
    # Collects the background test runs that have finished or timed out.
    $still = New-Object System.Collections.ArrayList
    foreach ($job in @($script:waveRunning)) {
        $done = Complete-ParallelJest -Job $job
        if ($null -eq $done) { [void]$still.Add($job) }
        elseif ($done) { $script:wavePassed[$job.Prepared.Node.Branch] = $job.Prepared }
        else { $script:waveOk[$job.Prepared.Node.Branch] = $false }
    }
    $script:waveRunning = $still
}

function Pump-WaveTests {
    # Collects finished test runs, then starts queued ones.
    Harvest-WaveTests
    Start-WaveTests
}

function Invoke-FastMergedWave {
    # Tests for a wave run together (testParallel at a time). Conflict questions are asked on
    # this thread while those tests are already running, so the clicks do not sit after every suite.
    param($Clean, $Conflicted, [string]$RepoDir, $OkByBranch)
    $script:waveRunning = New-Object System.Collections.ArrayList
    $script:wavePending = New-Object System.Collections.Queue
    $script:wavePassed = @{}
    $script:waveOk = $OkByBranch
    $ordered = New-Object System.Collections.Generic.List[object]
    Write-Host ("cascade-merge:test=parallel wave clean={0} conflict={1} at-a-time={2}" -f @($Clean).Count, @($Conflicted).Count, $script:testParallel)

    foreach ($item in @($Clean)) {
        try {
            $prep = Prepare-MergedBranch -Item $item -RepoDir $RepoDir
            $ordered.Add($prep)
            $script:wavePending.Enqueue($prep)
        }
        catch {
            Register-BranchError -Node $item.Node -ErrorRecord $_
            $OkByBranch[$item.Node.Branch] = $false
            Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $item.WorkDir
        }
    }
    Pump-WaveTests

    foreach ($item in @($Conflicted)) {
        Pump-WaveTests
        $cb = [string]$item.Node.Branch
        Set-NodeState -Branch $cb -Fields @{ phase = 'conflict'; wtPath = [string]$item.WorkDir }
        if (-not (@($script:preserveWt) -contains $item.WorkDir)) { [void]$script:preserveWt.Add($item.WorkDir) }
        $script:conflictInFlight = $cb
        $resolved = $false
        try {
            $resolved = Resolve-MergeConflictForNode -Node $item.Node -WorkDir $item.WorkDir -RepoDir $RepoDir -ConflictFiles @($item.Files) -DeferPublish
            $script:conflictInFlight = $null
            if ($resolved) {
                $prep = Prepare-MergedBranch -Item $item -RepoDir $RepoDir
                $ordered.Add($prep)
                $script:wavePending.Enqueue($prep)
            }
            else { $OkByBranch[$cb] = $false }
        }
        catch {
            $script:conflictInFlight = $null
            $resolved = $false
            Register-BranchError -Node $item.Node -ErrorRecord $_
            $OkByBranch[$cb] = $false
            try { Undo-InProgressMerge -WorkDir $item.WorkDir -LeaveOnBranch $true } catch { }
        }
        finally {
            if ([string]::IsNullOrEmpty($script:conflictInFlight)) {
                $script:preserveWt.Remove($item.WorkDir)
                if (-not $resolved) {
                    $cs = Get-NodeState -Branch $cb
                    if ($cs -and [string]$cs.phase -eq 'conflict') {
                        Set-NodeState -Branch $cb -Fields @{ phase = 'conflict-skipped'; wtPath = '' }
                    }
                    Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $item.WorkDir
                }
            }
        }
        Pump-WaveTests
    }

    while ($script:waveRunning.Count -gt 0 -or $script:wavePending.Count -gt 0) {
        Pump-WaveTests
        if ($script:waveRunning.Count -gt 0) { Start-Sleep -Seconds 2 }
    }

    foreach ($prep in $ordered) {
        $branch = [string]$prep.Node.Branch
        try {
            if ($script:wavePassed.ContainsKey($branch)) {
                $OkByBranch[$branch] = [bool](Publish-MergedBranch -Node $prep.Node -WorkDir $prep.WorkDir -HeadSha $prep.HeadSha -PartialFiles @($prep.PartialFiles))
            }
            elseif (-not $OkByBranch.ContainsKey($branch)) {
                $OkByBranch[$branch] = $false
            }
        }
        catch {
            Register-BranchError -Node $prep.Node -ErrorRecord $_
            $OkByBranch[$branch] = $false
        }
        finally { Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $prep.WorkDir }
    }
}

function Ensure-LocalReportExcluded {
    param([string]$RepoDir)
    # .gitignore is part of the working tree: `git stash push -u` reverts it, and for the
    # rest of the run the report files are suddenly unignored, so a second
    # Initialize-Workspace call stashes them too. The restore then collides with the
    # report the script just wrote and the whole apply fails. .git/info/exclude is local
    # to .git and is never stashed, so the report files stay ignored throughout.
    $names = @('recovery.json', 'recovery.json.tmp', 'run-state.json', 'run-state.json.tmp', 'run.lock', 'conflict-logs/', 'email-summary-*.md', 'cascade-merge-history.json', 'cascade-merge-history.json.tmp')
    foreach ($p in @($script:reportFile, $script:liveSummaryFile)) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $leaf = [System.IO.Path]::GetFileName($p)
        if (-not [string]::IsNullOrWhiteSpace($leaf) -and $names -notcontains $leaf) { $names += $leaf }
    }
    # Date-wise reports are named <base>-HH-mm-ss<ext>, so the plain report name above does not match them.
    if (-not [string]::IsNullOrWhiteSpace($script:reportFile)) {
        $reportLeaf = [System.IO.Path]::GetFileName($script:reportFile)
        if (-not [string]::IsNullOrWhiteSpace($reportLeaf)) {
            $datedPattern = [System.IO.Path]::GetFileNameWithoutExtension($reportLeaf) + '-*' + [System.IO.Path]::GetExtension($reportLeaf)
            if ($names -notcontains $datedPattern) { $names += $datedPattern }
        }
    }
    if ($names.Count -eq 0) { return }
    $gitItem = Get-Item -LiteralPath (Join-Path $RepoDir '.git') -Force -ErrorAction SilentlyContinue
    if ($null -eq $gitItem -or -not ($gitItem.Attributes -band [System.IO.FileAttributes]::Directory)) { return }
    $excludeFile = Join-Path $gitItem.FullName 'info\exclude'
    $infoDir = Split-Path -Parent $excludeFile
    New-Item -ItemType Directory -Force -Path $infoDir | Out-Null
    $existing = ''
    if (Test-Path -LiteralPath $excludeFile) { $existing = Get-Content -LiteralPath $excludeFile -Raw }
    $missing = @($names | Where-Object { $existing -notmatch [regex]::Escape($_) })
    if ($missing.Count -gt 0) {
        $block = @('', '# cascade-merge local reports (kept out of stash; .gitignore may be stashed)', ($missing -join "`n")) -join "`n"
        Add-Content -LiteralPath $excludeFile -Value $block -Encoding utf8
        Write-Host ("cascade-merge:report-excluded ({0})" -f ($missing -join ', '))
    }
}

function Initialize-Workspace {
    # Outputs the local repo path. The person's checkout (branch, files, stash) is never changed:
    # every merge and test runs in a separate worktree, so stopping a run at any moment
    # leaves them exactly where they started.
    $workDir = (& git rev-parse --show-toplevel 2>$null | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($workDir)) {
        throw 'Could not resolve local git root. Run cascade-merge from inside the git repository.'
    }
    $workDir = $workDir.Trim()
    $script:usingLocalRepo = $true
    $script:localRepoRoot = $workDir
    Ensure-LocalReportExcluded -RepoDir $workDir
    Write-Host "cascade-merge:workspace=local $workDir (your branch and files are not touched)"
    Invoke-GitFetch -Dir $workDir
    $null = Invoke-Git -ArgList @('worktree', 'prune') -Dir $workDir -MustSucceed $false
    $script:syncRepoDir = $workDir
    Write-Output $workDir
}

function Test-IsAncestor {
    param(
        [string]$Dir,
        [string]$Ancestor,
        [string]$Descendant
    )
    $null = Invoke-Git -ArgList @('merge-base', '--is-ancestor', "origin/$Ancestor", "origin/$Descendant") -Dir $Dir -MustSucceed $false
    return ($LASTEXITCODE -eq 0)
}

function Get-AncestryChildMap {
    # Works out parent -> children for a set of branches using git history only.
    # Each branch is attached to its nearest ancestor in the set; top-level branches
    # (no ancestor in the set) get no entry. Returns @{ parent = @(child, ...) }.
    # A branch that descends from two unrelated parents is left unattached, because
    # the relation is ambiguous.
    param([string[]]$Branches)
    $map = @{}
    $names = @($Branches | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
    if ($names.Count -lt 2) { return $map }

    # Discovery runs before the main workspace step, so make sure a repo with
    # up-to-date origin/* refs exists before asking git about ancestry.
    $workDir = $script:syncRepoDir
    if ([string]::IsNullOrWhiteSpace($workDir)) {
        try { $workDir = Initialize-Workspace } catch { return $map }
    }
    if ([string]::IsNullOrWhiteSpace($workDir)) { return $map }

    # Branches at the exact same tip must not become parent/child of each other.
    $tipByName = @{}
    foreach ($n in $names) {
        $sha = @(Invoke-Git -ArgList @('rev-parse', "origin/$n") -Dir $workDir -MustSucceed $false | Select-Object -First 1)
        if ($sha.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$sha[0])) {
            $tipByName[[string]$n] = ([string]$sha[0]).Trim()
        }
    }

    # ancestry matrix, computed once: isAncestor["A|B"] = origin/A is an ancestor of origin/B
    $isAncestor = @{}
    foreach ($a in $names) {
        foreach ($b in $names) {
            if ($a -eq $b) { continue }
            if ($tipByName.ContainsKey($a) -and $tipByName.ContainsKey($b) -and $tipByName[$a] -eq $tipByName[$b]) {
                continue
            }
            if (Test-IsAncestor -Dir $workDir -Ancestor $a -Descendant $b) {
                $isAncestor["$a|$b"] = $true
            }
        }
    }

    foreach ($b in $names) {
        $anc = @($names | Where-Object { $_ -ne $b -and $isAncestor.ContainsKey("$_|$b") })
        if ($anc.Count -eq 0) { continue }
        $nearest = @()
        foreach ($a in $anc) {
            $isNearest = $true
            foreach ($other in $anc) {
                if ($other -eq $a) { continue }
                if ($isAncestor.ContainsKey("$a|$other")) { $isNearest = $false; break }
            }
            if ($isNearest) { $nearest += $a }
        }
        if ($nearest.Count -ne 1) {
            Write-Log -Label 'ancestry-ambiguous' -Object @{ branch = $b; candidates = @($nearest) }
            continue
        }
        $parent = $nearest[0]
        if (-not $map.ContainsKey($parent)) { $map[$parent] = @() }
        $map[$parent] += $b
    }
    return $map
}

function Resolve-FlatTargetPlan {
    param(
        [string[]]$Names,
        [string]$WorkDir
    )
    # Flat-list mode: user supplies plain branch names (no PR, no explicit
    # release/child grouping). The parent-child relationship is inferred from
    # git history: a release is a top-level branch (no listed ancestor); every
    # other branch is a child of its nearest listed ancestor.
    $group       = @{}
    $releaseList = [System.Collections.ArrayList]@()

    $available = @()
    foreach ($n in $Names) {
        $n = [string]$n
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        if ($n -eq $script:mainBranch) {
            Write-Log -Label 'skip' -Object @{ branch = $n; reason = 'flat-target-cannot-be-main' }
            [void]$script:state.skipped.Add($n)
            Add-BranchResult -Branch $n -Source 'config' -Action 'skip' -Reason "target branch cannot be $($script:mainBranch)"
            continue
        }
        if (-not (Test-GitRef -Dir $WorkDir -Ref $n)) {
            Write-Log -Label 'skip' -Object @{ branch = $n; reason = 'branch-not-found-on-remote' }
            [void]$script:state.skipped.Add($n)
            Add-BranchResult -Branch $n -Source 'config' -Action 'skip' -Reason 'branch not found on remote'
            continue
        }
        $available += $n
    }

    # ancestry matrix: isAncestor[A|B] = true when origin/A is an ancestor of origin/B
    $isAncestor = @{}
    foreach ($a in $available) {
        foreach ($b in $available) {
            if ($a -eq $b) { continue }
            if (Test-IsAncestor -Dir $WorkDir -Ancestor $a -Descendant $b) {
                $isAncestor["$a|$b"] = $true
            }
        }
    }

    # top-level branches (no listed ancestor) are releases.
    foreach ($b in $available) {
        $anc = @($available | Where-Object { $_ -ne $b -and $isAncestor.ContainsKey("$_|$b") })
        if ($anc.Count -eq 0) {
            $null = $releaseList.Add($b)
        }
    }
    foreach ($b in $available) { $group[$b] = [System.Collections.ArrayList]@() }

    # Attach each branch to its nearest listed ancestor so descendants remain a tree.
    foreach ($b in $available) {
        $anc = @($available | Where-Object { $_ -ne $b -and $isAncestor.ContainsKey("$_|$b") })
        if ($anc.Count -eq 0) { continue }
        $parent = $null
        $ambiguous = @()
        foreach ($a in $anc) {
            $isNearest = $true
            foreach ($other in $anc) {
                if ($other -eq $a) { continue }
                if ($isAncestor.ContainsKey("$a|$other")) { $isNearest = $false; break }
            }
            if ($isNearest) {
                if ($null -eq $parent) { $parent = $a }
                else { $ambiguous += $a }
            }
        }
        if ($null -eq $parent) {
            Write-Log -Label 'skip' -Object @{ branch = $b; reason = 'no-root-ancestor-found' }
            [void]$script:state.skippedChildren.Add($b)
            Add-BranchResult -Branch $b -Source 'config' -Action 'detached' -Reason 'could not determine a parent release from the flat target list'
            continue
        }
        if ($ambiguous.Count -gt 0) {
            Write-Log -Label 'warn' -Object @{ branch = $b; parent = $parent; ambiguous = $ambiguous }
        }
        $null = $group[$parent].Add(@{ Branch = $b; Number = 0; AuthorLogin = ''; CreatedAt = '' })
    }

    # build plan entries
    $entries = @()
    foreach ($root in $releaseList) {
        $children = @(New-BranchTreeChildren -Parent $root -ChildrenByParent $group)
        $entries += @{
            Release     = $root
            PrNumber    = 0
            AuthorLogin = ''
            CreatedAt   = [datetime]::MinValue
            Children    = $children
        }
    }
    return $entries
}

function New-BranchTreeChildren {
    # Builds the nested child list under $Parent from the parent -> children map; $Path stops cycles.
    param(
        [string]$Parent,
        [hashtable]$ChildrenByParent,
        [string[]]$Path = @()
    )
    if ($Parent -in $Path -or -not $ChildrenByParent.ContainsKey($Parent)) { return @() }
    $children = @()
    foreach ($entry in @($ChildrenByParent[$Parent] | Sort-Object { $_.CreatedAt })) {
        $branch = [string]$entry.Branch
        if ([string]::IsNullOrWhiteSpace($branch)) { continue }
        $children += @{
            Branch      = $branch
            Number      = [int]$entry.Number
            AuthorLogin = [string]$entry.AuthorLogin
            CreatedAt   = $entry.CreatedAt
            Children    = @(New-BranchTreeChildren -Parent $branch -ChildrenByParent $ChildrenByParent -Path (@($Path) + $Parent))
        }
    }
    return $children
}

function Add-PlanChildLines {
    # Adds indented plan lines for the child branches, recursively.
    param(
        [System.Collections.Generic.List[string]]$Lines,
        [object[]]$Children,
        [int]$Depth = 1
    )
    foreach ($entry in @($Children)) {
        $pr = if ($entry.Number -gt 0) { " (PR #$($entry.Number))" } else { '' }
        $prefix = ' ' * (6 + ($Depth * 2))
        if ($entry.Detached) {
            $Lines.Add(("{0}- {1}{2}   SKIPPED: it has open PRs into two parent branches" -f $prefix, $entry.Branch, $pr))
        }
        else {
            $Lines.Add(("{0}- {1}{2}" -f $prefix, $entry.Branch, $pr))
        }
        Add-PlanChildLines -Lines $Lines -Children @($entry.Children) -Depth ($Depth + 1)
    }
}

function Set-BranchTreeMetadata {
    # Marks children that have open PRs into two parents as Detached, and records PR authors for the emails.
    param(
        [object[]]$Children,
        [string]$Parent,
        [hashtable]$ChildrenByParent
    )
    foreach ($entry in @($Children)) {
        if ([string]::IsNullOrWhiteSpace($entry.Branch)) {
            $entry.Detached = $true
        }
        elseif (-not [string]::IsNullOrWhiteSpace([string]$entry.AuthorLogin)) {
            # Keep PR authors so the end-of-run summary email can reach them.
            $script:branchAuthors[[string]$entry.Branch] = [string]$entry.AuthorLogin
        }
        foreach ($otherParent in @($ChildrenByParent.Keys)) {
            if ($otherParent -eq $Parent) { continue }
            if (@($ChildrenByParent[$otherParent] | Where-Object { $_.Branch -eq $entry.Branch }).Count -gt 0) {
                $entry.Detached = $true
                break
            }
        }
        Set-BranchTreeMetadata -Children @($entry.Children) -Parent $entry.Branch -ChildrenByParent $ChildrenByParent
    }
}

function Test-Branch {
    # Installs dependencies (cached by package-lock hash) and runs the tests for a branch. $true when they pass.
    param(
        [string]$WorkDir,
        [string]$Branch
    )
    Write-Step "Testing $Branch"
    $script:lastTestOutput = $null

    $previousEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'

    $projectRoot = $WorkDir
    $localModules = Join-Path $WorkDir 'node_modules'
    $useWorktree = -not (Test-Path -LiteralPath $localModules)
    if (-not [string]::IsNullOrWhiteSpace($env:CASCADE_MERGE_TEST_CMD)) { $useWorktree = $false }   # test hook: run in place
    $buildDir = $WorkDir
    $linkedModules = $false

    try {
        if ($useWorktree) {
            $safe = ($Branch -replace '[^A-Za-z0-9._-]', '_')
            $buildDir = Join-Path $script:buildRoot $safe
            if (Test-Path -LiteralPath $buildDir) {
                Remove-Item -LiteralPath $buildDir -Recurse -Force
            }
            New-Item -ItemType Directory -Force -Path (Split-Path $buildDir) | Out-Null
            $null = Invoke-Git -ArgList @('worktree', 'add', '--detach', $buildDir, 'HEAD') -Dir $WorkDir -MustSucceed $false
            if ($LASTEXITCODE -ne 0) {
                Write-Host "::error::git worktree add failed for $Branch"
                return $false
            }
            $projectRoot = $buildDir
            Write-Host "cascade-merge:test=deps $Branch"
            Push-Location -LiteralPath $buildDir
            try {
            $lockFile = Join-Path $buildDir 'package-lock.json'
            if (Test-Path -LiteralPath $lockFile) {
                $hash = (Get-FileHash -LiteralPath $lockFile -Algorithm SHA256).Hash
                $cacheDir = Join-Path $script:npmRoot $hash
                $cacheModules = Join-Path $cacheDir 'node_modules'
                if (-not (Test-Path -LiteralPath $cacheModules)) {
                    New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
                    Copy-Item -LiteralPath (Join-Path $buildDir 'package.json') -Destination $cacheDir -Force
                    Copy-Item -LiteralPath $lockFile -Destination $cacheDir -Force
                    Push-Location -LiteralPath $cacheDir
                    try {
                        $ciLog = & npm ci --no-audit --no-fund 2>&1
                    }
                    finally {
                        Pop-Location
                    }
                    if ($LASTEXITCODE -ne 0) {
                        Write-Host "::error::npm ci failed for $Branch"
                        $script:lastTestOutput = @($ciLog | Select-Object -Last 25)
                        $ciLog | Select-Object -Last 20 | ForEach-Object { Write-Host $_ }
                        return $false
                    }
                    Write-Host "cascade-merge:test=node-modules-installed"
                }
                else {
                    Write-Host "cascade-merge:test=node-modules-cache-hit"
                }
                $nodeModulesLink = Join-Path $buildDir 'node_modules'
                try {
                    $created = New-Item -ItemType Junction -Path $nodeModulesLink -Target $cacheModules -ErrorAction Stop
                    $linkedModules = $null -ne $created
                }
                catch {
                    $linkedModules = $false
                    Write-Host "::warning::node_modules junction failed for $Branch; installing in place"
                }
            }
            if (-not $linkedModules -and -not (Test-Path -LiteralPath (Join-Path $buildDir 'node_modules'))) {
                $ciLog = & npm ci --no-audit --no-fund 2>&1
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "::error::npm ci failed for $Branch"
                    $script:lastTestOutput = @($ciLog | Select-Object -Last 25)
                    $ciLog | Select-Object -Last 20 | ForEach-Object { Write-Host $_ }
                    return $false
                }
            }
            }
            finally {
                Pop-Location
            }
        }
        else {
            Write-Host "cascade-merge:test=in-place $Branch"
        }

        $ok = Invoke-Jest29 -SourceDir $projectRoot -Branch $Branch
        if (-not $ok) {
            Write-Host "::error::tests failed for $Branch"
            if ($null -eq $script:lastTestOutput) { $script:lastTestOutput = @("jest failed for $Branch") }
            return $false
        }
        Write-Log -Label 'tests-passed' -Object @{ branch = $Branch }
        return $true
    }
    finally {
        $ErrorActionPreference = $previousEap
        if ($useWorktree) {
            $nodeModulesLink = Join-Path $buildDir 'node_modules'
            if ($linkedModules) {
                if ($env:OS -eq 'Windows_NT') {
                    & cmd.exe /c "rmdir `"$nodeModulesLink`"" | Out-Null
                }
                else {
                    Remove-Item -LiteralPath $nodeModulesLink -Force -ErrorAction SilentlyContinue
                }
            }
            Invoke-Git -ArgList @('worktree', 'remove', '--force', $buildDir) -Dir $WorkDir -MustSucceed $false
        }
    }
}

function Get-GitPathLines {
    # Keeps only the file paths from git output, dropping warnings and log lines.
    param($Output)
    $paths = @()
    foreach ($line in @($Output)) {
        $s = ([string]$line).Trim()
        if (-not $s) { continue }
        if ($s -match '^(::|warning:|error:|fatal:|cascade-merge:)') { continue }
        $paths += $s
    }
    return $paths
}

function Get-UnmergedPaths {
    param([string]$WorkDir)
    $out = Invoke-Git -ArgList @('diff', '--name-only', '--diff-filter=U') -Dir $WorkDir -MustSucceed $false
    return @(Get-GitPathLines -Output $out)
}

function Get-StagedMergePaths {
    # Files the merge staged without a conflict (added, copied, modified, renamed or deleted).
    param([string]$WorkDir)
    $out = Invoke-Git -ArgList @('diff', '--name-only', '--cached', '--diff-filter=ACMRD') -Dir $WorkDir -MustSucceed $false
    return @(Get-GitPathLines -Output $out)
}

function Undo-InProgressMerge {
    # Aborts the merge in progress; also switches back to the main branch unless -LeaveOnBranch.
    param(
        [string]$WorkDir,
        [bool]$LeaveOnBranch = $false
    )
    Invoke-Git -ArgList @('merge', '--abort') -Dir $WorkDir -MustSucceed $false | Out-Null
    if (-not $LeaveOnBranch) {
        Invoke-Git -ArgList @('checkout', '--quiet', $script:mainBranch) -Dir $WorkDir -MustSucceed $false | Out-Null
    }
}

function Get-ConflictLogPath {
    # One log per run, in a folder per day: conflict-logs/<YYYY-MM-DD>/conflicts-<HH-mm-ss>.log
    if ([string]::IsNullOrWhiteSpace($script:conflictLogPath)) {
        $now = Get-Date
        $dir = Resolve-CascadeMergeFilePath -Path (Join-Path 'conflict-logs' $now.ToString('yyyy-MM-dd'))
        $script:conflictLogPath = Join-Path $dir ('conflicts-' + $now.ToString('HH-mm-ss') + '.log')
    }
    return $script:conflictLogPath
}

function Write-ConflictLog {
    # Appends one entry to this run's conflict log.
    param([string]$Title, [string]$Source, [string]$Branch, [string[]]$Lines)
    $path = Get-ConflictLogPath
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $entry = @(
        ('=' * 78),
        "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ssK')] $Title",
        "Branch: $Branch",
        "Source: $Source (merged into $Branch)"
    ) + @($Lines) + @('')
    Add-Content -LiteralPath $path -Value ($entry -join [Environment]::NewLine) -Encoding utf8
    Write-Host "cascade-merge:conflict-log=$path"
}

function Get-ConflictStatusCodes {
    # Maps each path to its two-letter 'git status' code (UU, AA, UD, DU, AU, UA, DD) during a merge.
    param([string]$WorkDir)
    $codes = @{}
    $out = Invoke-Git -ArgList @('-c', 'core.quotePath=false', 'status', '--porcelain', '--untracked-files=no') -Dir $WorkDir -MustSucceed $false
    foreach ($line in @($out)) {
        $s = [string]$line
        if ($s.Length -lt 4) { continue }
        $codes[$s.Substring(3).Trim().Trim('"')] = $s.Substring(0, 2)
    }
    return $codes
}

function Get-ConflictKindText {
    # Plain-English description of a two-letter conflict status code.
    param([string]$Code, [string]$Source, [string]$Branch)
    switch ($Code) {
        'UU' { return 'both sides changed this file' }
        'AA' { return 'both sides added this file with different content' }
        'UD' { return "'$Source' deleted this file; '$Branch' changed or renamed it" }
        'DU' { return "'$Branch' deleted this file; '$Source' changed or renamed it" }
        'AU' { return "exists only on '$Branch' after a rename or a file/folder name clash" }
        'UA' { return "exists only on '$Source' after a rename or a file/folder name clash" }
        'DD' { return 'both sides renamed this file, to different names' }
        default { return 'conflict' }
    }
}

function Get-ConflictHunkLines {
    # Lists each conflicting block of a diff3-marked file: line number on the branch, and the
    # branch / source / original text of that block.
    param([string]$Text, [string]$Source, [string]$Branch)
    $out = New-Object System.Collections.Generic.List[string]
    $w = [Math]::Max([Math]::Max($Source.Length, $Branch.Length), 8)
    $lines = @([regex]::Split($Text, "\r\n|\n"))
    $lineNo = 0
    $i = 0
    $shown = 0
    while ($i -lt $lines.Count) {
        $line = [string]$lines[$i]
        if (-not $line.StartsWith('<<<<<<< ')) { $lineNo++; $i++; continue }
        $start = $lineNo + 1
        $parts = @{
            ours   = New-Object System.Collections.Generic.List[string]
            base   = New-Object System.Collections.Generic.List[string]
            theirs = New-Object System.Collections.Generic.List[string]
        }
        $stage = 'ours'
        $i++
        while ($i -lt $lines.Count) {
            $p = [string]$lines[$i]
            if ($stage -eq 'ours' -and $p.StartsWith('||||||| ')) { $stage = 'base'; $i++; continue }
            if (($stage -eq 'ours' -or $stage -eq 'base') -and $p -eq '=======') { $stage = 'theirs'; $i++; continue }
            if ($stage -eq 'theirs' -and $p.StartsWith('>>>>>>> ')) { $i++; break }
            $parts[$stage].Add($p)
            $i++
        }
        $lineNo += $parts['ours'].Count
        $shown++
        if ($shown -gt 10) { continue }
        $out.Add("      conflict at line $start of '$Branch':")
        foreach ($side in @(@($Branch, 'ours'), @($Source, 'theirs'), @('original', 'base'))) {
            $block = $parts[[string]$side[1]]
            $label = ([string]$side[0]).PadRight($w)
            if ($block.Count -eq 0) { $out.Add("        $label | (no lines)"); continue }
            for ($k = 0; $k -lt [Math]::Min(8, $block.Count); $k++) {
                $prefix = if ($k -eq 0) { $label } else { ' ' * $w }
                $out.Add("        $prefix | $($block[$k])")
            }
            if ($block.Count -gt 8) { $out.Add("        $(' ' * $w) | ... ($($block.Count - 8) more line(s))") }
        }
    }
    if ($shown -gt 10) { $out.Add("      ... and $($shown - 10) more conflicting block(s) in this file") }
    return @($out)
}

function Get-ConflictFileDetails {
    # Describes the still-conflicted files for the conflict log. Call before the merge is aborted.
    param([string]$WorkDir, [string[]]$Files, [hashtable]$Codes, [string]$Source, [string]$Branch)
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('Result: NOT resolved - nothing was picked, because that would drop a change. Branch left unchanged.')
    $out.Add('Files:')
    foreach ($file in @($Files)) {
        $code = [string]$Codes[$file]
        $out.Add("  - $file  [$(Get-ConflictKindText -Code $code -Source $Source -Branch $Branch)]")
        $full = Get-WorktreePath -WorkDir $WorkDir -File $file
        if (($code -eq 'UU' -or $code -eq 'AA') -and (Test-Path -LiteralPath $full -PathType Leaf)) {
            $read = Read-WorktreeText -FullPath $full
            if ($read.Binary) { $out.Add('      (binary file - compare both versions by hand)') }
            else { foreach ($l in @(Get-ConflictHunkLines -Text $read.Text -Source $Source -Branch $Branch)) { $out.Add($l) } }
        }
    }
    $out.Add('To fix it by hand:')
    $out.Add("  git fetch origin")
    $out.Add("  git checkout $Branch")
    $out.Add("  git pull")
    $out.Add("  git merge origin/$Source")
    $out.Add("  (resolve the files above, keeping both changes where needed)")
    $out.Add("  git add <files>; git commit; git push")
    return @($out)
}

function Register-MergeConflict {
    # Records an unresolved conflict in the log and summary, then sends a conflict email.
    param(
        [hashtable]$Node,
        [string]$Source,
        [string]$Branch,
        [string[]]$Files,
        [string]$Reason,
        [string[]]$Details = @()
    )
    Write-Log -Label 'merge-conflict' -Object @{ branch = $Branch; source = $Source; files = @($Files); reason = $Reason }
    $logLines = @("Reason: $Reason")
    if (@($Details).Count -gt 0) { $logLines += @($Details) }
    else { $logLines += "Files: $(if (@($Files).Count -gt 0) { @($Files) -join ', ' } else { 'none reported' })" }
    Write-ConflictLog -Title 'CONFLICT NOT RESOLVED' -Source $Source -Branch $Branch -Lines $logLines
    [void]$script:state.conflicts.Add("$Source -> $Branch")
    [void]$script:state.conflictDetails.Add(@{
            source  = $Source
            branch  = $Branch
            files   = @($Files)
            details = @($Details)
            reason  = $Reason
        })
    Write-Host "::warning::$Reason"
    $nodeState = Get-NodeState -Branch $Branch
    $sourceSha = if ($nodeState) { [string]$nodeState.sourceSha } else { '' }
    Add-BranchResult -Branch $Branch -Source $Source -Action 'conflict' -Reason $Reason -SourceSha $sourceSha
    try {
        Send-ConflictEmail -Node $Node -Source $Source -Branch $Branch -Files $Files -Reason $Reason -Details $Details
    }
    catch {
        # Email must never stop the sync. The conflict is already logged.
        Write-Host "::warning::could not send conflict email for $Branch`: $($_.Exception.Message)"
        Write-Log -Label 'email-failed' -Object @{ branch = $Branch; source = $Source; error = $_.Exception.Message }
    }
}

function Test-EmailAddress {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return $Value.Trim() -match '^[^@\s]+@[^@\s]+\.[^@\s]+$'
}

function Test-DeliverableEmailAddress {
    param([string]$Value)
    if (-not (Test-EmailAddress $Value)) { return $false }
    $trimmed = $Value.Trim()
    if ($trimmed -match 'users\.noreply\.github\.com$') { return $false }
    if ($trimmed -match 'github-actions\[bot\]|^actions@') { return $false }
    return $true
}

function Test-AddressInList {
    param([string[]]$List, [string]$Address)
    if (-not (Test-EmailAddress $Address)) { return $false }
    $target = $Address.Trim().ToLowerInvariant()
    foreach ($item in @($List)) {
        $text = [string]$item
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        if ($text.Trim().ToLowerInvariant() -eq $target) { return $true }
    }
    return $false
}

function New-RecipientResolution {
    param([string]$Role, [string]$Login = '')
    return [ordered]@{
        role    = $Role
        login   = [string]$Login
        email   = $null
        source  = ''
        warning = ''
    }
}

function Write-EmailRecipientStatus {
    param(
        [string]$Kind,
        [hashtable]$Info,
        [string]$Status,
        [string]$Reason = ''
    )
    if ($null -eq $Info) { return }
    $obj = [ordered]@{
        kind   = $Kind
        role   = [string]$Info.role
        login  = [string]$Info.login
        email  = [string]$Info.email
        source = [string]$Info.source
        status = $Status
        reason = $Reason
    }
    Write-Log -Label 'email-recipient-status' -Object $obj
    $parts = @(
        "kind=$Kind",
        "role=$([string]$Info.role)",
        "status=$Status"
    )
    if (-not [string]::IsNullOrWhiteSpace([string]$Info.login)) { $parts += "login=$([string]$Info.login)" }
    if (-not [string]::IsNullOrWhiteSpace([string]$Info.email)) { $parts += "email=$([string]$Info.email)" }
    if (-not [string]::IsNullOrWhiteSpace([string]$Info.source)) { $parts += "source=$([string]$Info.source)" }
    if (-not [string]::IsNullOrWhiteSpace($Reason)) { $parts += "reason=$Reason" }
    Write-Host ("cascade-merge:email-recipient=" + ($parts -join ' '))
}

function Get-EmailCcRecipients {
    # Returns the configured email.cc addresses that are valid, de-duplicated (case-insensitive).
    # These are CC'd on every conflict and summary email, in addition to the developer/owner.
    $list = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($addr in @($script:emailCc)) {
        $text = [string]$addr
        if (-not (Test-EmailAddress $text)) { continue }
        $text = $text.Trim()
        $key = $text.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $list.Add($text)
    }
    return @($list)
}

function Get-GitConfiguredEmail {
    # Fallback sender identity for local runs: the repo's configured git user.
    # Bot identities are ignored because they cannot authenticate to SMTP.
    try {
        $root = (& git -C $script:homeRoot rev-parse --show-toplevel 2>$null | Select-Object -First 1)
        $root = ([string]$root).Trim()
        if ([string]::IsNullOrWhiteSpace($root)) { return $null }
        $email = (& git -C $root config user.email 2>$null | Select-Object -First 1)
        $email = ([string]$email).Trim()
        if (-not (Test-EmailAddress $email)) { return $null }
        if ($email -match 'github-actions\[bot\]|users\.noreply\.github\.com|^actions@') { return $null }
        return $email
    }
    catch { return $null }
}

function Get-SmtpHostForDomain {
    # Derive the SMTP submission host from the sender domain's MX record.
    # Unknown providers fall back to the documented "smtp.<domain>" convention.
    param([string]$Domain)
    if ([string]::IsNullOrWhiteSpace($Domain)) { return $null }
    try {
        $records = @(Resolve-DnsName -Name $Domain -Type MX -ErrorAction Stop | Where-Object { $_.NameExchange })
        $hosts = @($records | Sort-Object Preference | ForEach-Object { ([string]$_.NameExchange).TrimEnd('.').ToLowerInvariant() })
        foreach ($h in $hosts) {
            if ($h -match '(^|\.)mail\.protection\.outlook\.com$') { return 'smtp.office365.com' }
            if ($h -match 'google' -or $h -match 'googlemail')       { return 'smtp.gmail.com' }
            if ($h -match 'zoho')                                    { return 'smtp.zoho.com' }
            if ($h -match 'secureserver\.net')                       { return 'smtpout.secureserver.net' }
            if ($h -match 'proton')                                  { return 'smtp.protonmail.ch' }
            if ($h -match 'yandex')                                  { return 'smtp.yandex.com' }
        }
        $first = $hosts | Select-Object -First 1
        if ($first) {
            if ($first -match '^smtp\.') { return $first }
            if ($first -match '^(mail|mx\d*)\.') { return ($first -replace '^(mail|mx\d*)\.', 'smtp.') }
        }
        return "smtp.$Domain"
    }
    catch {
        Write-Log -Label 'email-smtp-lookup-failed' -Object @{ domain = $Domain; error = $_.Exception.Message }
        return $null
    }
}

function Resolve-EmailDynamicSettings {
    # Fills email settings that the person left empty. Nothing is hardcoded and nothing
    # is invented: the sender comes from config, then CASCADE_MERGE_EMAIL_FROM, then the
    # repo's git user.email; the host comes from config, then CASCADE_MERGE_SMTP_HOST,
    # then the sender domain's MX record; the domain comes from the sender address.
    # The password is never derived; it still comes from credentialPasswordEnv.
    if (-not $script:emailEnabled) { return }

    if ([string]::IsNullOrWhiteSpace($script:emailFrom)) {
        $envFrom = [string]$env:CASCADE_MERGE_EMAIL_FROM
        if (Test-EmailAddress $envFrom) {
            $script:emailFrom = $envFrom.Trim()
        }
        elseif (Test-EmailAddress $script:emailCredentialUser) {
            $script:emailFrom = $script:emailCredentialUser.Trim()
        }
        else {
            $gitEmail = Get-GitConfiguredEmail
            if ($gitEmail) { $script:emailFrom = $gitEmail }
        }
    }
    if ([string]::IsNullOrWhiteSpace($script:emailCredentialUser) -and (Test-EmailAddress $script:emailFrom)) {
        $script:emailCredentialUser = $script:emailFrom
    }

    $fromDomain = $null
    if ((Test-EmailAddress $script:emailFrom) -and $script:emailFrom -match '@([^@\s]+)$') {
        $fromDomain = $Matches[1].ToLowerInvariant()
    }
    if ([string]::IsNullOrWhiteSpace($script:emailDomain) -and $fromDomain) {
        $script:emailDomain = $fromDomain
    }
    if ([string]::IsNullOrWhiteSpace($script:emailSmtpHost)) {
        $envHost = [string]$env:CASCADE_MERGE_SMTP_HOST
        if (-not [string]::IsNullOrWhiteSpace($envHost)) {
            $script:emailSmtpHost = $envHost.Trim()
        }
        elseif ($fromDomain) {
            $autoHost = Get-SmtpHostForDomain -Domain $fromDomain
            if ($autoHost) { $script:emailSmtpHost = $autoHost }
        }
    }

    if ($script:emailFrom -or $script:emailSmtpHost) {
        Write-Host ("cascade-merge:email-auto from={0} host={1} domain={2}" -f `
            $(if ($script:emailFrom) { $script:emailFrom } else { '(none)' }), `
            $(if ($script:emailSmtpHost) { $script:emailSmtpHost } else { '(none)' }), `
            $(if ($script:emailDomain) { $script:emailDomain } else { '(none)' }))
    }
}

function Get-RecipientCandidates {
    # Recipient lookup order (PR/branch author first, then fallbacks):
    #   1. email.recipients[<branch>]       (person's explicit override)
    #   2. email.recipients[<github login>] (the PR author / branch owner)
    #   3. earliest commit author unique to origin/<branch> (explicit fallback)
    #   4. last commit author of origin/<branch> (explicit fallback; skips bot/noreply addresses)
    #   5. email.defaultRecipient (guarantees a recipient when configured)
    # GitHub does not record the literal branch creator, so the PR author is the
    # best stable identity; a branch with no PR falls back to the person who made
    # its first unique commit, then to the last commit author.
    param(
        [hashtable]$Node,
        [string]$Branch
    )
    if ($null -eq $Node) { $Node = @{} }
    $candidates = New-Object System.Collections.Generic.List[string]
    $login = [string]$Node.AuthorLogin

    if ($script:emailRecipients -and $script:emailRecipients.Count -gt 0) {
        if (-not [string]::IsNullOrWhiteSpace($Branch) -and $script:emailRecipients.ContainsKey($Branch)) {
            $candidates.Add([string]$script:emailRecipients[$Branch])
        }
        if (-not [string]::IsNullOrWhiteSpace($login) -and $script:emailRecipients.ContainsKey($login)) {
            $candidates.Add([string]$script:emailRecipients[$login])
        }
    }
    $repo = [string]$script:syncRepoDir
    if ($repo -and $Branch) {
        $commitEmail = ''
        try {
            $baseline = if ($script:mainBranch) { "origin/$($script:mainBranch)..origin/$Branch" } else { "origin/$Branch" }
            $raw = @(Invoke-Git -ArgList @('log', '--reverse', '--format=%ae', $baseline) -Dir $repo -MustSucceed $false)
            foreach ($line in $raw) {
                $text = [string]$line
                if ([string]::IsNullOrWhiteSpace($text)) { continue }
                if (Test-DeliverableEmailAddress $text) {
                    $commitEmail = $text.Trim()
                    break
                }
            }
        }
        catch {
            Write-Log -Label 'email-author-lookup-failed' -Object @{ branch = $Branch; error = $_.Exception.Message }
        }
        if (-not $commitEmail) {
            try {
                $raw = @(Invoke-Git -ArgList @('log', '-1', '--format=%ae', "origin/$Branch") -Dir $repo -MustSucceed $false)
                foreach ($line in $raw) {
                    $text = [string]$line
                    if ([string]::IsNullOrWhiteSpace($text)) { continue }
                    if (Test-DeliverableEmailAddress $text) {
                        $commitEmail = $text.Trim()
                        break
                    }
                }
            }
            catch {
                Write-Log -Label 'email-author-lookup-failed' -Object @{ branch = $Branch; error = $_.Exception.Message }
            }
        }
        if ($commitEmail) {
            $candidates.Add($commitEmail)
            Write-Log -Label 'email-recipient-fallback' -Object @{ kind = 'commit-author'; branch = $Branch; login = $login; email = $commitEmail }
        }
    }

    if ($script:emailDefaultRecipient) {
        $candidates.Add([string]$script:emailDefaultRecipient)
    }
    if ($script:emailFrom) {
        $candidates.Add([string]$script:emailFrom)
    }

    return @($candidates)
}

function Get-ConflictRecipient {
    param(
        [hashtable]$Node,
        [string]$Branch
    )
    $candidates = @(Get-RecipientCandidates -Node $Node -Branch $Branch)
    foreach ($candidate in $candidates) {
        if (Test-EmailAddress $candidate) {
            return $candidate.Trim()
        }
    }
    return $null
}

function Resolve-WorkflowRunnerRecipient {
    # Resolves workflow runner recipient; prefers configured mapping.
    $login = ([string]$env:GITHUB_ACTOR).Trim()
    $info = New-RecipientResolution -Role 'workflow-runner' -Login $login
    if ([string]$env:GITHUB_ACTIONS -eq 'true') {
        if ([string]::IsNullOrWhiteSpace($login) -or $login -match '\[bot\]$') {
            $info.warning = 'GITHUB_ACTOR is missing or bot; runner recipient cannot be resolved'
            return $info
        }
        if ($script:emailRecipients -and $script:emailRecipients.ContainsKey($login)) {
            $mapped = [string]$script:emailRecipients[$login]
            if (Test-DeliverableEmailAddress $mapped) {
                $info.email = $mapped.Trim()
                $info.source = 'email.recipients'
                return $info
            }
            $info.warning = "email.recipients['$login'] is missing or not a deliverable address"
            return $info
        }
        $explicitRunner = ([string]$env:CASCADE_MERGE_WORKFLOW_RUNNER_EMAIL).Trim()
        if (Test-DeliverableEmailAddress $explicitRunner) {
            $info.email = $explicitRunner
            $info.source = 'CASCADE_MERGE_WORKFLOW_RUNNER_EMAIL'
            return $info
        }
        if (Test-DeliverableEmailAddress $script:emailDefaultRecipient) {
            $info.email = $script:emailDefaultRecipient.Trim()
            $info.source = 'email.defaultRecipient'
            $info.warning = "email.recipients['$login'] is not configured; using email.defaultRecipient"
            return $info
        }
        if (Test-DeliverableEmailAddress $script:emailFrom) {
            $info.email = $script:emailFrom.Trim()
            $info.source = 'email.from'
            $info.warning = "email.recipients['$login'] is not configured; using email.from"
            return $info
        }
        $info.warning = "No deliverable workflow runner recipient. Missing email.recipients['$login'] and fallback recipients."
        return $info
    }

    $gitEmail = Get-GitConfiguredEmail
    if (Test-DeliverableEmailAddress $gitEmail) {
        $info.email = $gitEmail
        $info.source = 'git.user.email'
        return $info
    }
    if (Test-DeliverableEmailAddress $script:emailFrom) {
        $info.email = $script:emailFrom.Trim()
        $info.source = 'email.from'
        return $info
    }
    $info.warning = 'No deliverable local runner recipient (git user.email / email.from missing)'
    return $info
}

function Resolve-TriggeredPrOwnerRecipient {
    # Resolves PR owner recipient; mapping is primary, commit-author email env is explicit fallback.
    $login = ([string]$env:CASCADE_MERGE_PR_OWNER_LOGIN).Trim()
    $info = New-RecipientResolution -Role 'pr-owner' -Login $login
    if ([string]$env:GITHUB_ACTIONS -ne 'true') {
        $info.warning = 'not a GitHub Actions run'
        return $info
    }
    if ([string]::IsNullOrWhiteSpace($login) -or $login -match '\[bot\]$') {
        $info.warning = 'PR owner login is missing or bot'
        return $info
    }
    if ($script:emailRecipients -and $script:emailRecipients.ContainsKey($login)) {
        $mapped = [string]$script:emailRecipients[$login]
        if (Test-DeliverableEmailAddress $mapped) {
            $info.email = $mapped.Trim()
            $info.source = 'email.recipients'
            return $info
        }
        $info.warning = "email.recipients['$login'] is missing or not a deliverable address"
        return $info
    }
    $explicitEmail = ([string]$env:CASCADE_MERGE_PR_OWNER_EMAIL).Trim()
    if (Test-DeliverableEmailAddress $explicitEmail) {
        $info.email = $explicitEmail
        $info.source = 'commit-author-fallback'
        $info.warning = "email.recipients['$login'] is not configured; using commit-author fallback"
        return $info
    }
    if (-not [string]::IsNullOrWhiteSpace($explicitEmail) -and -not (Test-DeliverableEmailAddress $explicitEmail)) {
        $info.warning = "CASCADE_MERGE_PR_OWNER_EMAIL is present but not a deliverable address for login '$login'"
        return $info
    }
    $info.warning = "No deliverable PR owner recipient. Missing email.recipients['$login'] and commit-author fallback."
    return $info
}

function Get-RunnerEmail {
    $resolved = Resolve-WorkflowRunnerRecipient
    return $resolved.email
}

function Get-TriggeredPrOwnerEmail {
    $resolved = Resolve-TriggeredPrOwnerRecipient
    return $resolved.email
}

function Get-WorkflowRunUrl {
    $explicit = ([string]$env:CASCADE_MERGE_WORKFLOW_RUN_URL).Trim()
    if (-not [string]::IsNullOrWhiteSpace($explicit)) { return $explicit }
    $server = ([string]$env:GITHUB_SERVER_URL).Trim()
    $repo = ([string]$env:GITHUB_REPOSITORY).Trim()
    $runId = ([string]$env:GITHUB_RUN_ID).Trim()
    if (-not [string]::IsNullOrWhiteSpace($server) -and -not [string]::IsNullOrWhiteSpace($repo) -and -not [string]::IsNullOrWhiteSpace($runId)) {
        return "$server/$repo/actions/runs/$runId"
    }
    return $null
}

function Test-OutlookAvailable {
    # No-password delivery path for a workstation with Outlook signed in.
    foreach ($key in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\OUTLOOK.EXE',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths\OUTLOOK.EXE'
    )) {
        try {
            $exe = [string](Get-ItemProperty -LiteralPath $key -ErrorAction Stop).'(default)'
            if (-not [string]::IsNullOrWhiteSpace($exe) -and (Test-Path -LiteralPath $exe)) { return $true }
        }
        catch { }
    }
    return $false
}

function Send-OutlookMail {
    # Uses the signed-in Outlook profile as sender. No SMTP host, user or password.
    # A security prompt in Outlook can still block it; the caller reports that as a warning.
    param(
        [string[]]$To,
        [string]$Subject,
        [string]$Body,
        [string[]]$Attachments = @(),
        [string[]]$Cc = @()
    )
    $outlook = $null
    $mail = $null
    try {
        $outlook = New-Object -ComObject Outlook.Application
        $mail = $outlook.CreateItem(0)
        $mail.To = (@($To) -join ';')
        if (@($Cc).Count -gt 0) { $mail.CC = (@($Cc) -join ';') }
        $mail.Subject = $Subject
        $mail.Body = $Body
        foreach ($attachmentPath in @($Attachments)) {
            if ($attachmentPath -and (Test-Path -LiteralPath $attachmentPath)) {
                [void]$mail.Attachments.Add($attachmentPath)
            }
        }
        $mail.Send()
        return $true
    }
    finally {
        if ($mail) { try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($mail) } catch { } }
        if ($outlook) { try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($outlook) } catch { } }
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
    }
}

function Get-SmtpValidationIssues {
    $issues = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($script:emailSmtpHost)) { $issues.Add('smtpHost is missing') }
    if ([string]::IsNullOrWhiteSpace($script:emailFrom)) { $issues.Add('email.from is missing') }
    if ([int]$script:emailSmtpPort -le 0) { $issues.Add('smtpPort must be greater than 0') }

    $password = ''
    if ($script:emailPasswordEnv) {
        $password = [string][Environment]::GetEnvironmentVariable($script:emailPasswordEnv)
    }
    if (-not [string]::IsNullOrWhiteSpace($script:emailCredentialUser) -and [string]::IsNullOrWhiteSpace($password)) {
        $issues.Add("SMTP password is missing in env '$($script:emailPasswordEnv)'")
    }
    return @($issues)
}

function Send-CascadeMergeMail {
    # Sends every cascade-merge email. Prefers SMTP; when SMTP has no usable credentials
    # (or no host/sender), falls back to the signed-in Outlook profile on this workstation.
    # A failed send throws; callers turn that into a warning so it never stops the sync.
    param(
        [string[]]$To,
        [string]$Subject,
        [string]$Body,
        [string[]]$Attachments = @(),
        [string[]]$Cc = @()
    )
    $validTo = @($To | Where-Object { Test-EmailAddress $_ } | Select-Object -Unique)
    $validCc = @($Cc | Where-Object { Test-EmailAddress $_ } | Select-Object -Unique)
    $script:lastEmailDeliveryMode = ''
    if ($validCc.Count -gt 0) {
        $toSet = @{}
        foreach ($a in $validTo) { $toSet[([string]$a).Trim().ToLowerInvariant()] = $true }
        $validCc = @($validCc | Where-Object { -not $toSet.ContainsKey(([string]$_).Trim().ToLowerInvariant()) })
    }
    if ($validTo.Count -eq 0 -and $validCc.Count -eq 0) { return $false }

    $smtpIssues = @(Get-SmtpValidationIssues)
    $useSmtp = $smtpIssues.Count -eq 0

    if (-not $useSmtp) {
        if ([string]$env:GITHUB_ACTIONS -eq 'true') {
            throw ("SMTP validation failed: " + ($smtpIssues -join '; '))
        }
        if (Test-OutlookAvailable) {
            Write-Host 'cascade-merge:email-delivery=outlook'
            $sent = Send-OutlookMail -To $validTo -Subject $Subject -Body $Body -Attachments $Attachments -Cc $validCc
            if ($sent) { $script:lastEmailDeliveryMode = 'outlook' }
            return $sent
        }
        throw ("SMTP validation failed and Outlook is unavailable: " + ($smtpIssues -join '; '))
    }

    Write-Host 'cascade-merge:email-delivery=smtp'
    $mail = $null
    $client = $null
    try {
        $mail = New-Object -TypeName System.Net.Mail.MailMessage
        $mail.From = New-Object -TypeName System.Net.Mail.MailAddress -ArgumentList $script:emailFrom
        foreach ($address in $validTo) { $mail.To.Add($address) }
        foreach ($address in $validCc) { $mail.CC.Add($address) }
        $mail.Subject = $Subject
        $mail.Body = $Body
        $mail.IsBodyHtml = $false
        $mail.BodyEncoding = [System.Text.Encoding]::UTF8
        foreach ($attachmentPath in @($Attachments)) {
            if ($attachmentPath -and (Test-Path -LiteralPath $attachmentPath)) {
                [void]$mail.Attachments.Add((New-Object -TypeName System.Net.Mail.Attachment -ArgumentList $attachmentPath))
            }
        }

        $client = New-Object -TypeName System.Net.Mail.SmtpClient -ArgumentList $script:emailSmtpHost, ([int]$script:emailSmtpPort)
        $client.EnableSsl = [bool]$script:emailUseSsl
        $client.Timeout = 30000
        $password = ''
        if ($script:emailPasswordEnv) {
            $password = [string][Environment]::GetEnvironmentVariable($script:emailPasswordEnv)
        }
        if ($script:emailCredentialUser -and $password) {
            $client.Credentials = New-Object -TypeName System.Net.NetworkCredential -ArgumentList $script:emailCredentialUser, $password
        }
        $client.Send($mail)
        $script:lastEmailDeliveryMode = 'smtp'
        return $true
    }
    finally {
        if ($mail) { $mail.Dispose() }
        if ($client) { $client.Dispose() }
    }
}

function Test-EmailReady {
    # Config gate shared by conflict and summary mail. Logs why an email was skipped.
    param([string]$Kind, [string]$Branch, [string]$Source)
    if ([string]$env:CASCADE_MERGE_GITHUB_NOTIFICATIONS_ONLY -eq 'true') {
        Write-Host 'cascade-merge:email=disabled delivery=github-notifications'
        return $false
    }
    if (-not $script:emailEnabled) { return $false }
    $smtpIssues = @(Get-SmtpValidationIssues)
    if ($smtpIssues.Count -gt 0) {
        $detail = ($smtpIssues -join '; ')
        if ([string]$env:GITHUB_ACTIONS -eq 'true') {
            Write-Host ("::warning::email.enabled is true but SMTP configuration is incomplete: $detail")
            Write-Log -Label 'email-skipped-config' -Object @{ kind = $Kind; branch = $Branch; source = $Source; reason = $detail }
            return $false
        }
        if (Test-OutlookAvailable) {
            Write-Host ("::warning::SMTP configuration is incomplete ($detail); falling back to Outlook delivery.")
            Write-Host 'cascade-merge:email-delivery=outlook'
            return $true
        }
        Write-Host ("::warning::email.enabled is true but SMTP configuration is incomplete and Outlook is unavailable: $detail")
        Write-Log -Label 'email-skipped-config' -Object @{ kind = $Kind; branch = $Branch; source = $Source; reason = $detail }
        return $false
    }
    return $true
}

function Get-SummarySnapshotPath {
    # Writes a stable, per-run copy of the summary so an email always has a report to attach,
    # even before the end-of-run report file exists (date-wise mode writes it at the end).
    param([string]$Suffix = '')
    try {
        $dir = Resolve-CascadeMergeFilePath -Path 'state'
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $safeSuffix = ''
        if (-not [string]::IsNullOrWhiteSpace($Suffix)) {
            $safeSuffix = '-' + ($Suffix -replace '[^A-Za-z0-9._-]', '_')
        }
        $runLabel = if (-not [string]::IsNullOrWhiteSpace([string]$script:runId)) { [string]$script:runId } else { (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss') }
        $path = Join-Path $dir ("email-summary-$runLabel$safeSuffix.md")
        $title = if ($script:reportTitle) { [string]$script:reportTitle } else { 'Cascade Merge Report' }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + ' UTC'
        $text = @("## $title", '', "Run at: $stamp", '', (Get-SyncSummaryMarkdown), '') -join "`n"
        Set-Content -LiteralPath $path -Value $text -Encoding utf8
        return $path
    }
    catch {
        Write-Log -Label 'email-summary-file-failed' -Object @{ error = $_.Exception.Message }
        return $null
    }
}

function Get-SummaryAttachments {
    # Prefer the report this run already wrote; otherwise attach a snapshot of the summary.
    param([string]$Branch = '')
    $list = New-Object System.Collections.Generic.List[string]
    if ($script:lastReportPath -and (Test-Path -LiteralPath $script:lastReportPath)) {
        $list.Add($script:lastReportPath)
    }
    else {
        $snapshot = Get-SummarySnapshotPath -Suffix $Branch
        if ($snapshot) { $list.Add($snapshot) }
    }
    return @($list)
}

function Send-ConflictEmail {
    # Emails all relevant people (workflow runner, PR owners, branch owners) about a conflict,
    # once per source/branch pair.
    param(
        [hashtable]$Node,
        [string]$Source,
        [string]$Branch,
        [string[]]$Files = @(),
        [string]$Reason = '',
        [string[]]$Details = @()
    )
    if (-not (Test-EmailReady -Kind 'conflict' -Branch $Branch -Source $Source)) { return }

    $sentKey = "$Source|$Branch"
    $nodeState = Get-NodeState -Branch $Branch
    if ($nodeState -and [string]$nodeState.emailSentFor -eq $sentKey) {
        Write-Log -Label 'email-already-sent' -Object @{ branch = $Branch; source = $Source }
        return
    }

    $toList = New-Object System.Collections.Generic.List[string]
    $branchesForEmail = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Branch)) { $branchesForEmail.Add($Branch) }
    $sourceLooksLikeBranch = -not [string]::IsNullOrWhiteSpace($Source) -and
        $Source -ne $script:mainBranch -and
        $Source -notin @('config', 'prefix')
    if ($sourceLooksLikeBranch -and @($branchesForEmail | Where-Object { $_ -eq $Source }).Count -eq 0) {
        $branchesForEmail.Add($Source)
    }

    foreach ($emailBranch in @($branchesForEmail)) {
        $authorLogin = ''
        if ($emailBranch -eq $Branch -and $Node -and -not [string]::IsNullOrWhiteSpace([string]$Node.AuthorLogin)) {
            $authorLogin = [string]$Node.AuthorLogin
        }
        elseif ($script:branchAuthors -and $script:branchAuthors.ContainsKey($emailBranch)) {
            $authorLogin = [string]$script:branchAuthors[$emailBranch]
        }

        $candidates = @(Get-RecipientCandidates -Node @{ AuthorLogin = $authorLogin } -Branch $emailBranch)
        foreach ($address in $candidates) {
            if (-not (Test-EmailAddress $address)) { continue }
            $trimmed = $address.Trim()
            if (@($toList | Where-Object { $_ -ieq $trimmed }).Count -eq 0) { $toList.Add($trimmed) }
            if (-not $script:summaryRecipients.Contains($trimmed)) { $script:summaryRecipients.Add($trimmed) }
        }
    }

    $prOwnerInfo = Resolve-TriggeredPrOwnerRecipient
    if ($prOwnerInfo.warning) { Write-Host ("::warning::" + $prOwnerInfo.warning) }
    if (Test-DeliverableEmailAddress $prOwnerInfo.email) {
        $candidate = ([string]$prOwnerInfo.email).Trim()
        if (@($toList | Where-Object { $_ -ieq $candidate }).Count -eq 0) { $toList.Add($candidate) }
        Write-EmailRecipientStatus -Kind 'conflict' -Info $prOwnerInfo -Status 'resolved'
    }
    else {
        Write-EmailRecipientStatus -Kind 'conflict' -Info $prOwnerInfo -Status 'missing' -Reason $(if ($prOwnerInfo.warning) { [string]$prOwnerInfo.warning } else { 'not resolved' })
    }

    $runnerInfo = Resolve-WorkflowRunnerRecipient
    if ($runnerInfo.warning) { Write-Host ("::warning::" + $runnerInfo.warning) }
    if (Test-DeliverableEmailAddress $runnerInfo.email) {
        $candidate = ([string]$runnerInfo.email).Trim()
        if (@($toList | Where-Object { $_ -ieq $candidate }).Count -eq 0) { $toList.Add($candidate) }
        Write-EmailRecipientStatus -Kind 'conflict' -Info $runnerInfo -Status 'resolved'
    }
    else {
        Write-EmailRecipientStatus -Kind 'conflict' -Info $runnerInfo -Status 'missing' -Reason $(if ($runnerInfo.warning) { [string]$runnerInfo.warning } else { 'not resolved' })
    }
    if ($toList.Count -eq 0) {
        Write-Host "::warning::no recipient for conflict email ($Source -> $Branch); set email.recipients or email.defaultRecipient"
        Write-Log -Label 'email-no-recipient' -Object @{ branch = $Branch; source = $Source }
        return
    }
    $to = $toList -join ', '

    $subject = '{0} Conflict: {1} -> {2}' -f $script:emailSubjectPrefix, $Source, $Branch
    $logPath = [string](Get-ConflictLogPath)
    $detailLines = @($Details)
    if ($detailLines.Count -eq 0) {
        $fileText = if (@($Files).Count -gt 0) { @($Files) -join ', ' } else { 'none reported' }
        $detailLines = @("Files: $fileText")
    }

    $lines = @(
        'Hello,',
        '',
        "The cascade-merge automation could not merge '$Source' into '$Branch'.",
        'The branch was left unchanged and nothing was pushed.',
        ''
    )
    if ($Reason) { $lines += @("Reason: $Reason", '') }
    $lines += @(
        'Conflict details:',
        ($detailLines -join "`n"),
        '',
        "Conflict log: $logPath",
        '',
        'Fix it by hand:',
        '  git fetch origin',
        "  git checkout $Branch",
        '  git pull',
        "  git merge origin/$Source",
        '  (resolve the conflicts, keeping both changes where needed)',
        '  git add <files>',
        '  git commit',
        '  git push',
        '',
        'Run summary (a copy of the summary report is attached):',
        '',
        (Get-SyncSummaryMarkdown)
    )
    $runUrl = Get-WorkflowRunUrl
    if (-not [string]::IsNullOrWhiteSpace($runUrl)) {
        $lines += @('', "Workflow run and full report artifacts: $runUrl")
    }
    $body = $lines -join "`n"

    $attachments = New-Object System.Collections.Generic.List[string]
    if ($logPath -and (Test-Path -LiteralPath $logPath)) { $attachments.Add($logPath) }
    if ($script:emailAttachReport) {
        foreach ($summaryAttachment in @(Get-SummaryAttachments -Branch $Branch)) { $attachments.Add($summaryAttachment) }
    }

    $cc = @(Get-EmailCcRecipients)
    try {
        $sent = Send-CascadeMergeMail -To @($toList) -Cc $cc -Subject $subject -Body $body -Attachments @($attachments)
    }
    catch {
        Write-Host "::warning::conflict email failed for $Branch`: $($_.Exception.Message)"
        Write-Log -Label 'email-failed' -Object @{ kind = 'conflict'; branch = $Branch; source = $Source; to = $to; cc = $cc; error = $_.Exception.Message }
        if (Test-AddressInList -List @($toList) -Address $prOwnerInfo.email) { Write-EmailRecipientStatus -Kind 'conflict' -Info $prOwnerInfo -Status 'failed' -Reason $_.Exception.Message }
        if (Test-AddressInList -List @($toList) -Address $runnerInfo.email) { Write-EmailRecipientStatus -Kind 'conflict' -Info $runnerInfo -Status 'failed' -Reason $_.Exception.Message }
        $script:emailsFailed++
        return
    }
    if (-not $sent) {
        Write-Host "::warning::no valid recipient for conflict email ($Source -> $Branch)"
        Write-Log -Label 'email-no-recipient' -Object @{ branch = $Branch; source = $Source }
        return
    }
    $ccText = if (@($cc).Count -gt 0) { " (cc: $(@($cc) -join ', '))" } else { '' }
    if ($script:lastEmailDeliveryMode -eq 'smtp') {
        Write-Host "cascade-merge:email=sent conflict $sentKey -> $to$ccText"
        if (Test-AddressInList -List @($toList) -Address $prOwnerInfo.email) { Write-EmailRecipientStatus -Kind 'conflict' -Info $prOwnerInfo -Status 'sent' }
        if (Test-AddressInList -List @($toList) -Address $runnerInfo.email) { Write-EmailRecipientStatus -Kind 'conflict' -Info $runnerInfo -Status 'sent' }
        $script:emailsSent++
        Write-Log -Label 'email-sent' -Object @{ kind = 'conflict'; branch = $Branch; source = $Source; to = $to; cc = $cc; attachments = @($attachments); delivery = 'smtp' }
    }
    else {
        Write-Host "cascade-merge:email=queued conflict $sentKey -> $to$ccText"
        if (Test-AddressInList -List @($toList) -Address $prOwnerInfo.email) { Write-EmailRecipientStatus -Kind 'conflict' -Info $prOwnerInfo -Status 'queued' -Reason 'SMTP confirmation unavailable (non-SMTP transport)' }
        if (Test-AddressInList -List @($toList) -Address $runnerInfo.email) { Write-EmailRecipientStatus -Kind 'conflict' -Info $runnerInfo -Status 'queued' -Reason 'SMTP confirmation unavailable (non-SMTP transport)' }
        Write-Log -Label 'email-queued' -Object @{ kind = 'conflict'; branch = $Branch; source = $Source; to = $to; cc = $cc; attachments = @($attachments); delivery = $script:lastEmailDeliveryMode }
    }
    try { Set-NodeState -Branch $Branch -Fields @{ emailSentFor = $sentKey; emailSentTo = $to } }
    catch { Write-Host "::warning::could not record conflict email state for $Branch`: $($_.Exception.Message)" }
}

function Send-SummaryEmail {
    # After the run, send the summary report to the developers involved (the same people who get
    # conflict mail, plus the author/default recipient of each handled branch). One email per run
    # and status; a crash summary and the later complete summary are separate.
    param([string]$ReportPath = $null)
    if (-not $script:emailSendSummaryReport) { return }
    if (-not (Test-EmailReady -Kind 'summary' -Branch '' -Source '')) { return }

    $hasResults = @($script:state.results).Count -gt 0
    $hasFailures = @($script:state.conflicts).Count -gt 0 -or
        @($script:state.testFails).Count -gt 0 -or
        @($script:state.errors).Count -gt 0 -or
        @($script:state.pushFails).Count -gt 0
    if (-not $hasResults) {
        Write-Log -Label 'email-summary-no-branch-results' -Object @{ reason = 'no branches were handled' }
    }

    $sentKey = "$($script:runId)|$($script:liveSummaryStatus)"
    if ($script:runState -and [string]$script:runState.summaryEmailSentFor -eq $sentKey) {
        Write-Log -Label 'email-summary-already-sent' -Object @{ runId = $script:runId; status = $script:liveSummaryStatus }
        return
    }

    $recipients = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($candidate in @($script:summaryRecipients)) {
        if ((Test-EmailAddress $candidate) -and -not $seen.ContainsKey($candidate.ToLower())) {
            $seen[$candidate.ToLower()] = $true
            $recipients.Add($candidate.Trim())
        }
    }
    foreach ($result in @($script:state.results)) {
        if (@('updated', 'conflict', 'test-failed', 'push-failed', 'error') -notcontains [string]$result.action) { continue }
        $branchesForEmail = New-Object System.Collections.Generic.List[string]
        $targetBranch = [string]$result.branch
        $sourceBranch = [string]$result.source
        if (-not [string]::IsNullOrWhiteSpace($targetBranch)) { $branchesForEmail.Add($targetBranch) }
        $sourceLooksLikeBranch = -not [string]::IsNullOrWhiteSpace($sourceBranch) -and
            $sourceBranch -ne $script:mainBranch -and
            $sourceBranch -notin @('config', 'prefix')
        if ($sourceLooksLikeBranch -and @($branchesForEmail | Where-Object { $_ -eq $sourceBranch }).Count -eq 0) {
            $branchesForEmail.Add($sourceBranch)
        }

        foreach ($emailBranch in @($branchesForEmail)) {
            $authorLogin = ''
            if ($script:branchAuthors -and $script:branchAuthors.ContainsKey($emailBranch)) { $authorLogin = [string]$script:branchAuthors[$emailBranch] }
            $candidates = @(Get-RecipientCandidates -Node @{ AuthorLogin = $authorLogin } -Branch $emailBranch)
            foreach ($candidate in $candidates) {
                if (-not (Test-EmailAddress $candidate)) { continue }
                $key = $candidate.Trim().ToLower()
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $recipients.Add($candidate.Trim())
            }
        }
    }
    if ((Test-EmailAddress $script:emailDefaultRecipient) -and -not $seen.ContainsKey($script:emailDefaultRecipient.ToLower())) {
        $seen[$script:emailDefaultRecipient.ToLower()] = $true
        $recipients.Add($script:emailDefaultRecipient.Trim())
    }
    $runnerInfo = Resolve-WorkflowRunnerRecipient
    if ($runnerInfo.warning) { Write-Host ("::warning::" + $runnerInfo.warning) }
    if (Test-DeliverableEmailAddress $runnerInfo.email) {
        $runner = ([string]$runnerInfo.email).Trim()
        if (-not $seen.ContainsKey($runner.ToLower())) {
            $seen[$runner.ToLower()] = $true
            $recipients.Add($runner)
        }
        Write-EmailRecipientStatus -Kind 'summary' -Info $runnerInfo -Status 'resolved'
    }
    else {
        Write-EmailRecipientStatus -Kind 'summary' -Info $runnerInfo -Status 'missing' -Reason $(if ($runnerInfo.warning) { [string]$runnerInfo.warning } else { 'not resolved' })
    }

    $prOwnerInfo = Resolve-TriggeredPrOwnerRecipient
    if ($prOwnerInfo.warning) { Write-Host ("::warning::" + $prOwnerInfo.warning) }
    if (Test-DeliverableEmailAddress $prOwnerInfo.email) {
        $owner = ([string]$prOwnerInfo.email).Trim()
        if (-not $seen.ContainsKey($owner.ToLower())) {
            $seen[$owner.ToLower()] = $true
            $recipients.Add($owner)
        }
        Write-EmailRecipientStatus -Kind 'summary' -Info $prOwnerInfo -Status 'resolved'
    }
    else {
        Write-EmailRecipientStatus -Kind 'summary' -Info $prOwnerInfo -Status 'missing' -Reason $(if ($prOwnerInfo.warning) { [string]$prOwnerInfo.warning } else { 'not resolved' })
    }
    if ((Test-EmailAddress $script:emailFrom) -and -not $seen.ContainsKey($script:emailFrom.Trim().ToLower())) {
        $seen[$script:emailFrom.Trim().ToLower()] = $true
        $recipients.Add($script:emailFrom.Trim())
    }
    $ccRecipients = @(Get-EmailCcRecipients)

    if ($recipients.Count -eq 0 -and $ccRecipients.Count -eq 0) {
        Write-Host '::warning::no recipient for the cascade-merge summary email; set email.recipients, email.defaultRecipient or email.cc'
        Write-Log -Label 'email-summary-no-recipient' -Object @{ runId = $script:runId }
        return
    }

    $statusText = if ($hasFailures) { 'finished with failures' } else { 'finished successfully' }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm') + ' UTC'
    $subjectKind = if ($hasFailures) { 'FAILURE NOTIFICATION' } else { 'SUCCESS SUMMARY' }
    $subject = '{0} {1} ({2}): {3}' -f $script:emailSubjectPrefix, $subjectKind, $statusText, $stamp

    $lines = @(
        'Hello,',
        '',
        "The cascade-merge run $statusText at $stamp.",
        '',
        (Get-SyncSummaryMarkdown),
        ''
    )
    if (-not $hasResults) {
        $lines += @('No eligible branches were processed in this run.', '')
    }
    if ($ReportPath -and (Test-Path -LiteralPath $ReportPath)) {
        $lines += @("The full run report is attached ($ReportPath).", '')
    }
    else {
        $lines += @('A copy of the run summary is attached.', '')
    }
    $runUrl = Get-WorkflowRunUrl
    if (-not [string]::IsNullOrWhiteSpace($runUrl)) {
        $lines += @("Workflow run and full report artifacts: $runUrl", '')
    }
    if ($hasFailures) {
        $lines += @('A failed branch was left unchanged and nothing was pushed for it. See the summary and the attached report for the conflict, test or push details.', '')
    }
    $body = $lines -join "`n"

    $attachments = New-Object System.Collections.Generic.List[string]
    if ($script:emailAttachReport) {
        if ($ReportPath -and (Test-Path -LiteralPath $ReportPath)) { $attachments.Add($ReportPath) }
        else { foreach ($summaryAttachment in @(Get-SummaryAttachments)) { $attachments.Add($summaryAttachment) } }
        if ($hasFailures -and $script:conflictLogPath -and (Test-Path -LiteralPath $script:conflictLogPath)) {
            $attachments.Add($script:conflictLogPath)
        }
    }

    try {
        $sent = Send-CascadeMergeMail -To @($recipients) -Cc $ccRecipients -Subject $subject -Body $body -Attachments @($attachments)
    }
    catch {
        Write-Host "::warning::summary email failed: $($_.Exception.Message)"
        Write-Log -Label 'email-failed' -Object @{ kind = 'summary'; runId = $script:runId; to = @($recipients); cc = $ccRecipients; error = $_.Exception.Message }
        if (Test-AddressInList -List @($recipients) -Address $prOwnerInfo.email) { Write-EmailRecipientStatus -Kind 'summary' -Info $prOwnerInfo -Status 'failed' -Reason $_.Exception.Message }
        if (Test-AddressInList -List @($recipients) -Address $runnerInfo.email) { Write-EmailRecipientStatus -Kind 'summary' -Info $runnerInfo -Status 'failed' -Reason $_.Exception.Message }
        $script:emailsFailed++
        return
    }
    if (-not $sent) {
        Write-Host '::warning::no valid recipient for the cascade-merge summary email'
        Write-Log -Label 'email-summary-no-recipient' -Object @{ runId = $script:runId }
        return
    }
    $ccText = if (@($ccRecipients).Count -gt 0) { " (cc: $(@($ccRecipients) -join ', '))" } else { '' }
    if ($script:lastEmailDeliveryMode -eq 'smtp') {
        Write-Host "cascade-merge:email=sent summary -> $(@($recipients) -join ', ')$ccText"
        if (Test-AddressInList -List @($recipients) -Address $prOwnerInfo.email) { Write-EmailRecipientStatus -Kind 'summary' -Info $prOwnerInfo -Status 'sent' }
        if (Test-AddressInList -List @($recipients) -Address $runnerInfo.email) { Write-EmailRecipientStatus -Kind 'summary' -Info $runnerInfo -Status 'sent' }
        $script:emailsSent++
        Write-Log -Label 'email-sent' -Object @{ kind = 'summary'; runId = $script:runId; to = @($recipients); cc = $ccRecipients; attachments = @($attachments); delivery = 'smtp' }
    }
    else {
        Write-Host "cascade-merge:email=queued summary -> $(@($recipients) -join ', ')$ccText"
        if (Test-AddressInList -List @($recipients) -Address $prOwnerInfo.email) { Write-EmailRecipientStatus -Kind 'summary' -Info $prOwnerInfo -Status 'queued' -Reason 'SMTP confirmation unavailable (non-SMTP transport)' }
        if (Test-AddressInList -List @($recipients) -Address $runnerInfo.email) { Write-EmailRecipientStatus -Kind 'summary' -Info $runnerInfo -Status 'queued' -Reason 'SMTP confirmation unavailable (non-SMTP transport)' }
        Write-Log -Label 'email-queued' -Object @{ kind = 'summary'; runId = $script:runId; to = @($recipients); cc = $ccRecipients; attachments = @($attachments); delivery = $script:lastEmailDeliveryMode }
    }
    try {
        if ($script:runState) {
            $script:runState.summaryEmailSentFor = $sentKey
            Save-RunState
        }
    }
    catch {
        Write-Host "::warning::could not record summary email state: $($_.Exception.Message)"
    }
}

function Read-WorktreeText {
    # Reads a file as UTF-8 and notes a BOM. A NUL byte in the first 8 KB marks it as binary.
    param([string]$FullPath)
    $bytes = [System.IO.File]::ReadAllBytes($FullPath)
    $bom = $false
    $start = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $bom = $true
        $start = 3
    }
    $scan = [Math]::Min(8192, $bytes.Length)
    for ($i = 0; $i -lt $scan; $i++) {
        if ($bytes[$i] -eq 0) {
            return @{ Text = ''; Bom = $bom; Binary = $true }
        }
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes, $start, $bytes.Length - $start)
    return @{ Text = $text; Bom = $bom; Binary = $false }
}

function Convert-ConflictText {
    # Resolves diff3 conflict blocks where only one side changed a line (or both made the same change). $null if any block would lose a change.
    param([string]$Text)
    $nl = "`n"
    if ($Text.Contains("`r`n")) { $nl = "`r`n" }
    # Regex.Split keeps a trailing empty entry when the file ends with a newline.
    $lines = @([regex]::Split($Text, "\r\n|\n"))
    $out = New-Object System.Collections.Generic.List[string]
    $i = 0
    $resolvedAny = $false
    while ($i -lt $lines.Count) {
        $line = [string]$lines[$i]
        if ($line.StartsWith('<<<<<<< ')) {
            $resolvedAny = $true
            $i++
            $ours = New-Object System.Collections.Generic.List[string]
            $base = $null
            $theirs = New-Object System.Collections.Generic.List[string]
            $stage = 'ours'
            $closed = $false
            while ($i -lt $lines.Count) {
                $part = [string]$lines[$i]
                if ($stage -eq 'ours' -and $part.StartsWith('||||||| ')) {
                    $base = New-Object System.Collections.Generic.List[string]
                    $stage = 'base'
                    $i++
                    continue
                }
                if (($stage -eq 'ours' -or $stage -eq 'base') -and $part -eq '=======') {
                    $stage = 'theirs'
                    $i++
                    continue
                }
                if ($stage -eq 'theirs' -and $part.StartsWith('>>>>>>> ')) {
                    $closed = $true
                    $i++
                    break
                }
                if ($part.StartsWith('<<<<<<< ')) { return $null }
                if ($stage -eq 'ours') { $ours.Add($part) }
                elseif ($stage -eq 'base') { $base.Add($part) }
                else { $theirs.Add($part) }
                $i++
            }
            if (-not $closed) { return $null }
            $oursText = ($ours -join $nl)
            $theirsText = ($theirs -join $nl)
            $pick = $null
            $ordinal = [System.StringComparison]::Ordinal
            if ([string]::Equals($oursText, $theirsText, $ordinal)) {
                $pick = $ours
            }
            elseif ($null -ne $base) {
                $baseText = ($base -join $nl)
                if ([string]::Equals($oursText, $baseText, $ordinal)) { $pick = $theirs }
                elseif ([string]::Equals($theirsText, $baseText, $ordinal)) { $pick = $ours }
                elseif ($ours.Count -eq $base.Count -and $theirs.Count -eq $base.Count) {
                    # Both sides edited this block, but possibly on different lines. Combine line by
                    # line; a line changed differently on both sides cannot be merged without loss.
                    $combined = New-Object System.Collections.Generic.List[string]
                    for ($k = 0; $k -lt $base.Count; $k++) {
                        $o = [string]$ours[$k]; $t = [string]$theirs[$k]; $b = [string]$base[$k]
                        if ([string]::Equals($o, $t, $ordinal)) { $combined.Add($o) }
                        elseif ([string]::Equals($o, $b, $ordinal)) { $combined.Add($t) }
                        elseif ([string]::Equals($t, $b, $ordinal)) { $combined.Add($o) }
                        else { $combined = $null; break }
                    }
                    if ($null -ne $combined) { $pick = $combined }
                }
            }
            # Never pick a side when both changed the same lines: that would drop someone's work.
            if ($null -eq $pick) { return $null }
            foreach ($picked in $pick) { $out.Add([string]$picked) }
            continue
        }
        $out.Add($line)
        $i++
    }
    if (-not $resolvedAny) { return $null }
    $resolved = ($out -join $nl)
    if ($resolved -match '(?m)^<<<<<<< ') { return $null }
    return $resolved
}

function Write-WorktreeText {
    # Writes text as UTF-8, with a BOM only when the original file had one.
    param(
        [string]$FullPath,
        [string]$Text,
        [bool]$Bom
    )
    $enc = New-Object System.Text.UTF8Encoding $false
    $bytes = $enc.GetBytes($Text)
    if ($Bom) {
        $all = New-Object byte[] (3 + $bytes.Length)
        $all[0] = 0xEF
        $all[1] = 0xBB
        $all[2] = 0xBF
        [System.Array]::Copy($bytes, 0, $all, 3, $bytes.Length)
        [System.IO.File]::WriteAllBytes($FullPath, $all)
    }
    else {
        [System.IO.File]::WriteAllBytes($FullPath, $bytes)
    }
}

function Get-WorktreePath {
    # Full path of a repo-relative file inside a worktree.
    param(
        [string]$WorkDir,
        [string]$File
    )
    $rel = $File -replace '/', [System.IO.Path]::DirectorySeparatorChar
    return (Join-Path $WorkDir $rel)
}

function Get-GitStageBlob {
    # Blob id of a conflicted file at a merge stage (1 = base, 2 = ours, 3 = theirs); $null if that stage is absent.
    param([string]$WorkDir, [int]$Stage, [string]$File)
    $out = Invoke-Git -ArgList @('rev-parse', '--verify', '--quiet', ":${Stage}:$File") -Dir $WorkDir -MustSucceed $false
    if ($LASTEXITCODE -ne 0) { return $null }
    $id = ([string]($out | Select-Object -First 1)).Trim()
    if ([string]::IsNullOrWhiteSpace($id)) { return $null }
    return $id
}

function Test-ResolveFileByGitDiff {
    # Resolves a file when only one side really changed it (or both made the same change).
    param([string]$WorkDir, [string]$File)
    $ours = Get-GitStageBlob -WorkDir $WorkDir -Stage 2 -File $File
    $theirs = Get-GitStageBlob -WorkDir $WorkDir -Stage 3 -File $File
    if (-not $ours -or -not $theirs) { return $false }
    $pick = $null
    if ($ours -eq $theirs) { $pick = '--ours' }
    else {
        $base = Get-GitStageBlob -WorkDir $WorkDir -Stage 1 -File $File
        if ($base) {
            if ($ours -eq $base) { $pick = '--theirs' }
            elseif ($theirs -eq $base) { $pick = '--ours' }
        }
    }
    if (-not $pick) { return $false }
    Invoke-Git -ArgList @('checkout', $pick, '--', $File) -Dir $WorkDir -MustSucceed $false | Out-Null
    if ($LASTEXITCODE -ne 0) { return $false }
    Invoke-Git -ArgList @('add', '--', $File) -Dir $WorkDir -MustSucceed $false | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Export-GitStageFile {
    # Writes the content of a file at a merge stage to $OutPath.
    param(
        [string]$WorkDir,
        [int]$Stage,
        [string]$File,
        [string]$OutPath
    )
    $errPath = "$OutPath.err"
    $proc = Start-Process -FilePath 'git' -ArgumentList @('-C', $WorkDir, 'show', ":${Stage}:$File") `
        -RedirectStandardOutput $OutPath -RedirectStandardError $errPath -Wait -PassThru -NoNewWindow
    Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue
    return ($proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $OutPath))
}

function Test-ResolveFileByGitMergeFile {
    # Re-merges the three stage versions with git merge-file and keeps the result only if no change is lost.
    param(
        [string]$WorkDir,
        [string]$File
    )
    $oursBlob = Get-GitStageBlob -WorkDir $WorkDir -Stage 2 -File $File
    $theirsBlob = Get-GitStageBlob -WorkDir $WorkDir -Stage 3 -File $File
    $baseBlob = Get-GitStageBlob -WorkDir $WorkDir -Stage 1 -File $File
    if (-not $oursBlob -or -not $theirsBlob) {
        return $false
    }
    $dir = Join-Path $env:TEMP ('cascade-merge-mergefile-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $oursPath = Join-Path $dir 'ours'
    $basePath = Join-Path $dir 'base'
    $theirsPath = Join-Path $dir 'theirs'
    try {
        if (-not (Export-GitStageFile -WorkDir $WorkDir -Stage 2 -File $File -OutPath $oursPath)) { return $false }
        if (-not (Export-GitStageFile -WorkDir $WorkDir -Stage 3 -File $File -OutPath $theirsPath)) { return $false }
        if ($baseBlob) {
            if (-not (Export-GitStageFile -WorkDir $WorkDir -Stage 1 -File $File -OutPath $basePath)) {
                New-Item -ItemType File -Force -Path $basePath | Out-Null
            }
        }
        else {
            New-Item -ItemType File -Force -Path $basePath | Out-Null
        }
        $prev = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & git merge-file --diff3 $oursPath $basePath $theirsPath 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $prev
        }
        $mergedBytes = [System.IO.File]::ReadAllBytes($oursPath)
        $scan = [Math]::Min(8192, $mergedBytes.Length)
        for ($i = 0; $i -lt $scan; $i++) {
            if ($mergedBytes[$i] -eq 0) { return $false }
        }
        $text = [System.Text.Encoding]::UTF8.GetString($mergedBytes)
        if ($code -ne 0) {
            $converted = Convert-ConflictText -Text $text
            if ($null -eq $converted) { return $false }
            $text = $converted
        }
        $full = Get-WorktreePath -WorkDir $WorkDir -File $File
        Write-WorktreeText -FullPath $full -Text $text -Bom $false
        Invoke-Git -ArgList @('add', '--', $File) -Dir $WorkDir -MustSucceed $false | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-UnmergedFiles {
    # Tries each safe auto-resolve strategy per file. Returns the resolved and unresolved files and how each was resolved.
    param(
        [string]$WorkDir,
        [string[]]$Files
    )
    $resolved = @()
    $unresolved = @()
    $methods = @{}
    foreach ($file in @($Files)) {
        if (Test-ResolveFileByGitDiff -WorkDir $WorkDir -File $file) {
            $resolved += $file
            $methods[$file] = 'only one side really changed this file (or both made the same change); that version was kept'
            continue
        }
        if (Test-ResolveFileByGitMergeFile -WorkDir $WorkDir -File $file) {
            Write-Host ("cascade-merge: auto-resolve=git-merge-file {0}" -f $file)
            $resolved += $file
            $methods[$file] = 'the two sides changed different lines; both changes were kept'
            continue
        }
        $full = Get-WorktreePath -WorkDir $WorkDir -File $file
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            $unresolved += $file
            continue
        }
        $read = Read-WorktreeText -FullPath $full
        if ($read.Binary) {
            $unresolved += $file
            continue
        }
        $converted = Convert-ConflictText -Text $read.Text
        if ($null -eq $converted) {
            $unresolved += $file
            continue
        }
        Write-WorktreeText -FullPath $full -Text $converted -Bom $read.Bom
        Invoke-Git -ArgList @('add', '--', $file) -Dir $WorkDir -MustSucceed $false | Out-Null
        if ($LASTEXITCODE -ne 0) {
            $unresolved += $file
            continue
        }
        $resolved += $file
        $methods[$file] = 'the two sides changed different lines; both changes were kept'
    }
    return @{ resolved = @($resolved); unresolved = @($unresolved); methods = $methods }
}

function Complete-MergeCommit {
    param([string]$WorkDir)
    Invoke-Git -ArgList @('commit', '--no-edit') -Dir $WorkDir -MustSucceed $false | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Disconnect-WorktreeNodeModules {
    # Removes the node_modules junction from a worktree (never the shared folder it points to).
    param([string]$WorkDir)
    $nodeModulesLink = Join-Path $WorkDir 'node_modules'
    if (-not (Test-Path -LiteralPath $nodeModulesLink)) { return }
    $item = Get-Item -LiteralPath $nodeModulesLink -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        if ($env:OS -eq 'Windows_NT') { & cmd.exe /c "rmdir `"$nodeModulesLink`"" | Out-Null }
        else { Remove-Item -LiteralPath $nodeModulesLink -Force -ErrorAction SilentlyContinue }
    }
}

function Connect-SharedNodeModules {
    # Links the repo's node_modules into a worktree. $true when a junction was created.
    param([string]$WorkDir, [string]$RepoDir)
    if ([string]::IsNullOrWhiteSpace($RepoDir) -or $WorkDir -eq $RepoDir) { return $false }
    $src = Join-Path $RepoDir 'node_modules'
    $dst = Join-Path $WorkDir 'node_modules'
    if (-not (Test-Path -LiteralPath $src) -or (Test-Path -LiteralPath $dst)) { return $false }
    try {
        $target = (Get-Item -LiteralPath $src).FullName
        $null = New-Item -ItemType Junction -Path $dst -Target $target -ErrorAction Stop
        return $true
    }
    catch { return $false }
}

function Sync-GeneratedStyleTypes {
    # The sass build writes src/**\*.module.scss.ts type stubs next to each
    # stylesheet, but .gitignore excludes them ('*.scss.ts'), so a fresh
    # worktree has none of them and ts-jest fails every suite that imports a
    # stylesheet with TS2307. Generate a permissive stub for every stylesheet
    # in the worktree (always overwriting, never copying the local build's
    # output: those stubs list literal class names from another branch's
    # sass build and would produce false TS2339 'property does not exist'
    # errors after a merge). The stubs are types-only - jest maps
    # *.module.scss to identity-obj-proxy at runtime, so the stub file itself
    # is never executed - so an index signature is both accurate and safe.
    param([string]$WorkDir)
    if ([string]::IsNullOrWhiteSpace($WorkDir)) { return }
    $workSrc = Join-Path $WorkDir 'src'
    if (-not (Test-Path -LiteralPath $workSrc)) { return }
    $body = @(
        '/* cascade-merge generated stub (gitignored sass output is absent in worktrees) */'
        'declare const styles: { readonly [key: string]: string };'
        'export default styles;'
        ''
    ) -join "`r`n"
    $generated = 0
    $sheets = @(Get-ChildItem -LiteralPath $workSrc -Recurse -File -Filter '*.module.scss' -ErrorAction SilentlyContinue)
    foreach ($sheet in $sheets) {
        $stubPath = $sheet.FullName + '.ts'
        try {
            Set-Content -LiteralPath $stubPath -Value $body -Encoding UTF8 -ErrorAction Stop
            $generated++
        }
        catch { }
    }
    if ($generated -gt 0) {
        Write-Host ("cascade-merge:test=style-stubs generated={0}" -f $generated)
    }
}

function New-MergeWorktree {
    # $Ref defaults to origin/<Branch>; a resume passes the saved merge commit instead.
    param([string]$RepoDir, [string]$Branch, [string]$Ref = '')
    New-Item -ItemType Directory -Force -Path $script:mergeWtRoot | Out-Null
    $safe = ($Branch -replace '[^A-Za-z0-9._-]', '_')
    if ($safe.Length -gt 60) { $safe = $safe.Substring(0, 60) }
    $path = Join-Path $script:mergeWtRoot ($safe + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8)))
    if ([string]::IsNullOrWhiteSpace($Ref)) { $Ref = "origin/$Branch" }
    $add = Invoke-Git -ArgList @('worktree', 'add', '--detach', $path, $Ref) -Dir $RepoDir -MustSucceed $false
    if ($LASTEXITCODE -ne 0) {
        Write-Host ("cascade-merge: worktree add failed for '{0}': {1}" -f $Branch, ($add -join ' | '))
        return $null
    }
    [void]$script:liveWorktrees.Add($path)
    return $path
}

function Remove-MergeWorktree {
    # Removes one merge worktree and forgets it.
    param([string]$RepoDir, [string]$WorkDir)
    if ([string]::IsNullOrWhiteSpace($WorkDir)) { return }
    Disconnect-WorktreeNodeModules -WorkDir $WorkDir
    if ($RepoDir) {
        Invoke-Git -ArgList @('worktree', 'remove', '--force', $WorkDir) -Dir $RepoDir -MustSucceed $false | Out-Null
    }
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    for ($i = $script:liveWorktrees.Count - 1; $i -ge 0; $i--) {
        if ([string]$script:liveWorktrees[$i] -eq $WorkDir) { $script:liveWorktrees.RemoveAt($i) }
    }
}

function Remove-AllMergeWorktrees {
    $repo = $script:syncRepoDir
    foreach ($path in @($script:liveWorktrees)) {
        # A merge that is still in conflict when the run is interrupted is kept on disk so a
        # resume can continue it (see Get-ResumableCheckpoint).
        if (@($script:preserveWt) -contains $path) { continue }
        Remove-MergeWorktree -RepoDir $repo -WorkDir $path
    }
    if ($repo) { Invoke-Git -ArgList @('worktree', 'prune') -Dir $repo -MustSucceed $false | Out-Null }
    if (@($script:preserveWt).Count -eq 0 -and $script:mergeWtRoot -and (Test-Path -LiteralPath $script:mergeWtRoot)) {
        Remove-Item -LiteralPath $script:mergeWtRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-ParallelGitMerges {
    # Runs one git merge per item in parallel under a shared timeout. Returns ExitCode, Unmerged and TimedOut per branch.
    param([object[]]$Items)
    $map = @{}
    if (@($Items).Count -eq 0) { return $map }
    # Even a single merge goes through the runspace pool so it, too, runs under the timeout below.
    $mergeScript = {
        param([string]$WorkDir, [string]$Source)
        $ErrorActionPreference = 'Continue'
        # git runs inside a job object so the main thread can kill it and everything it spawned
        # (hooks, merge drivers, ssh) if the merge hangs.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'git'
        $psi.Arguments = '-C "' + $WorkDir + '" -c merge.conflictStyle=diff3 merge --no-ff --no-edit "origin/' + $Source + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $mp = [System.Diagnostics.Process]::Start($psi)
        try { [void][CascadeMergeJob]::Assign($WorkDir, $mp.Handle) } catch { }
        # Drain both pipes, or git blocks once an output buffer is full.
        $null = $mp.StandardOutput.ReadToEndAsync()
        $null = $mp.StandardError.ReadToEndAsync()
        $mp.WaitForExit()
        $code = $mp.ExitCode
        try { [CascadeMergeJob]::Release($WorkDir) } catch { }
        $files = New-Object System.Collections.Generic.List[string]
        if ($code -ne 0) {
            $raw = & git -C $WorkDir diff --name-only --diff-filter=U 2>&1
            foreach ($line in @($raw)) {
                $s = [string]$line
                if ($line -is [System.Management.Automation.ErrorRecord]) { $s = [string]$line.ToString() }
                $s = $s.Trim()
                if (-not $s) { continue }
                if ($s -match '^(::|warning:|error:|fatal:|cascade-merge:)') { continue }
                $files.Add($s)
            }
        }
        return @{ ExitCode = [int]$code; Unmerged = @($files) }
    }
    $max = [Math]::Min(6, @($Items).Count)
    $pool = [runspacefactory]::CreateRunspacePool(1, $max)
    $pool.Open()
    $handles = @()
    try {
        foreach ($item in @($Items)) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($mergeScript).AddArgument($item.WorkDir).AddArgument($item.Node.Source)
            $handles += @{ PowerShell = $ps; Handle = $ps.BeginInvoke(); Branch = $item.Node.Branch; WorkDir = $item.WorkDir }
        }
        # All merges started together, so they share one deadline. A merge that is still running
        # at the deadline is killed and reported as timed out; it never blocks the others.
        $deadline = (Get-Date).AddSeconds($script:mergeTimeoutSec)
        $anyTimedOut = $false
        foreach ($h in $handles) {
            $waitMs = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
            if ($h.Handle.AsyncWaitHandle.WaitOne($waitMs)) {
                $result = $h.PowerShell.EndInvoke($h.Handle)
                $entry = $null
                if ($result -and $result.Count -gt 0) { $entry = $result[0] }
                if (-not $entry) { $entry = @{ ExitCode = 1; Unmerged = @() } }
                $map[$h.Branch] = @{ ExitCode = [int]$entry.ExitCode; Unmerged = @($entry.Unmerged); TimedOut = $false }
                $h.PowerShell.Dispose()
            }
            else {
                $anyTimedOut = $true
                Write-Host "::error::merge for '$($h.Branch)' exceeded $($script:mergeTimeoutSec) s; stopping it"
                try { [CascadeMergeJob]::Release($h.WorkDir) } catch { }
                Stop-ProcessesUsingPath -Path $h.WorkDir
                try { [void]$h.PowerShell.BeginStop($null, $null) } catch { }
                $map[$h.Branch] = @{ ExitCode = 124; Unmerged = @(); TimedOut = $true }
            }
        }
    }
    finally {
        if ($anyTimedOut) {
            # A stopped runspace may take a moment to unwind; do not block on it.
            try { [void]$pool.BeginClose($null, $null) } catch { }
        }
        else { $pool.Close(); $pool.Dispose() }
    }
    return $map
}

function Set-BranchTestFailed {
    # Records a test failure for a branch.
    param([hashtable]$Node, [string[]]$OutputLines)
    $branch = $Node.Branch
    $source = $Node.Source
    Write-Log -Label 'test-failed' -Object @{ branch = $branch; source = $source }
    [void]$script:state.testFails.Add("$source -> $branch")
    if ($OutputLines -and @($OutputLines).Count -gt 0) {
        [void]$script:state.testFailDetails.Add(@{ source = $source; branch = $branch; output = @($OutputLines) })
    }
    $script:lastTestOutput = $null
    Write-Host "::error::tests failed on $branch; not pushed"
    $nodeState = Get-NodeState -Branch $branch
    $sourceSha = if ($nodeState) { [string]$nodeState.sourceSha } else { '' }
    $mergeSha = if ($nodeState) { [string]$nodeState.mergeCommit } else { '' }
    Add-BranchResult -Branch $branch -Source $source -Action 'test-failed' -Reason 'tests failed - branch not pushed' -SourceSha $sourceSha -MergeSha $mergeSha
    Set-NodeState -Branch $branch -Fields @{ phase = 'test-failed' }
}

function Publish-MergedBranch {
    # Pushes a tested merge and records the result. Never pushes to the main branch.
    param([hashtable]$Node, [string]$WorkDir, [string]$HeadSha, [string[]]$PartialFiles)
    $branch = $Node.Branch
    $source = $Node.Source
    $headSha = $HeadSha
    $nodeState = Get-NodeState -Branch $branch
    $sourceSha = if ($nodeState) { [string]$nodeState.sourceSha } else { '' }
    if ($null -eq $PartialFiles) { $PartialFiles = @() }
    Test-CrashPoint "after-test:$branch"
    Test-CrashPoint "before-push:$branch"
    if ($branch -eq $script:mainBranch) {
        throw "Layer-2 guard: refusing to push to configured main branch '$script:mainBranch'."
    }
    $pushed = Invoke-Git -ArgList @('push', 'origin', "HEAD:$branch") -Dir $WorkDir -MustSucceed $false
    if ($LASTEXITCODE -ne 0) {
        Set-NodeState -Branch $branch -Fields @{ phase = 'push-failed' }
        $pushErr = @($pushed | Select-Object -Last 15)
        Write-Log -Label 'push-failed' -Object @{ branch = $branch; source = $source }
        [void]$script:state.pushFails.Add($branch)
        [void]$script:state.pushFailDetails.Add(@{ source = $source; branch = $branch; output = $pushErr })
        Write-Host "::error::push rejected for $branch (possibly branch protection); left unchanged"
        Add-BranchResult -Branch $branch -Source $source -Action 'push-failed' -Reason 'push rejected (branch protection or remote moved)' -SourceSha $sourceSha -MergeSha $headSha
        return $false
    }
    # Crash window on purpose: pushed, but not yet recorded. A resume must cope (the branch then
    # simply shows as up to date and its children are still synced).
    Test-CrashPoint "after-push:$branch"
    Set-NodeState -Branch $branch -Fields @{ phase = 'pushed' }
    Invoke-Git -ArgList @('update-ref', '-d', (Get-CheckpointRef -Branch $branch)) -Dir $WorkDir -MustSucceed $false | Out-Null
    [void]$script:state.updated.Add($branch)
    Write-Log -Label 'updated' -Object @{ branch = $branch; source = $source; partial = @($PartialFiles) }
    $pushReason = 'merged and pushed to remote'
    Add-BranchResult -Branch $branch -Source $source -Action 'updated' -Reason $pushReason -SourceSha $sourceSha -MergeSha $headSha
    return $true
}

function Complete-MergedBranch {
    # Checkpoints, tests and publishes a branch whose merge is committed.
    param([hashtable]$Node, [string]$WorkDir, [string]$RepoDir, [string[]]$PartialFiles)
    $branch = $Node.Branch
    $source = $Node.Source
    if ($null -eq $PartialFiles) { $PartialFiles = @() }
    Test-ThrowPoint -Branch $branch
    # The merge is committed: checkpoint it (git ref + state file) so an interruption from here on
    # never forces this merge, or its conflict resolution, to be redone.
    Save-MergeCheckpoint -Node $Node -WorkDir $WorkDir
    Test-CrashPoint "after-merge:$branch"
    $headSha = [string]((Invoke-Git -ArgList @('rev-parse', 'HEAD') -Dir $WorkDir -MustSucceed $false) | Select-Object -First 1)
    $headSha = $headSha.Trim()
    $saved = Get-NodeState -Branch $branch
    $null = Connect-SharedNodeModules -WorkDir $WorkDir -RepoDir $RepoDir
    Sync-GeneratedStyleTypes -WorkDir $WorkDir
    try {
        # Tests that already passed on this exact commit (before an interruption) are not re-run.
        $testReused = ($script:resuming -and $saved -and $headSha -and ([string]$saved.testedSha -eq $headSha))
        if ($testReused) {
            Write-Host "cascade-merge:test=reused $branch (tests already passed on this exact commit before the interruption)"
        }
        if (-not $testReused -and -not (Test-Branch -WorkDir $WorkDir -Branch $branch)) {
            Set-BranchTestFailed -Node $Node -OutputLines $script:lastTestOutput
            return $false
        }
        if (-not $testReused) { Set-NodeState -Branch $branch -Fields @{ phase = 'tested'; testedSha = $headSha } }
        return (Publish-MergedBranch -Node $Node -WorkDir $WorkDir -HeadSha $headSha -PartialFiles $PartialFiles)
    }
    finally { Disconnect-WorktreeNodeModules -WorkDir $WorkDir }
}

function Resolve-MergeConflictForNode {
    # Auto-resolves a merge conflict without dropping a change. If that is not possible, aborts the merge and reports the conflict.
    param([hashtable]$Node, [string]$WorkDir, [string]$RepoDir, [string[]]$ConflictFiles, [switch]$DeferPublish)
    $branch = $Node.Branch
    $source = $Node.Source
    $fileList = $(if ($ConflictFiles.Count -gt 0) { $ConflictFiles -join ', ' } else { 'none listed' })
    if ($ConflictFiles.Count -eq 0) {
        Undo-InProgressMerge -WorkDir $WorkDir -LeaveOnBranch $true
        Register-MergeConflict -Node $Node -Source $source -Branch $branch -Files $ConflictFiles `
            -Reason "merge conflict - branch left unchanged ($($ConflictFiles.Count) file(s): $fileList)"
        return $false
    }
    Write-Host "cascade-merge: merge conflict while merging '$source' into '$branch' ($($ConflictFiles.Count) file(s))"
    Write-Host "cascade-merge: attempting automatic conflict resolution for '$branch'"
    # Preserve a crash point so an interrupted merge can be resumed from its conflict worktree.
    Test-CrashPoint "conflict-prompted:$branch"
    $conflictCodes = Get-ConflictStatusCodes -WorkDir $WorkDir
    $cleanFiles = @(Get-StagedMergePaths -WorkDir $WorkDir | Where-Object { $ConflictFiles -notcontains $_ })
    $attempt = Resolve-UnmergedFiles -WorkDir $WorkDir -Files $ConflictFiles
    $resolvedFiles = @($cleanFiles) + @($attempt.resolved)
    $unresolvedFiles = @($attempt.unresolved)
    Write-Host ("cascade-merge: resolved {0} file(s); still conflicted {1}" -f $resolvedFiles.Count, $unresolvedFiles.Count)
    if ([string]$env:CASCADE_MERGE_TEST_FORCE_UNRESOLVED -eq $branch) {
        $unresolvedFiles = @($ConflictFiles)
    }
    if ($unresolvedFiles.Count -eq 0) {
        $mergeReady = Complete-MergeCommit -WorkDir $WorkDir
        if (-not $mergeReady) {
            Undo-InProgressMerge -WorkDir $WorkDir -LeaveOnBranch $true
            Register-MergeConflict -Node $Node -Source $source -Branch $branch -Files $ConflictFiles `
                -Reason "merge conflict - resolved files could not be committed; branch left unchanged ($fileList)"
            return $false
        }
        Write-Host "cascade-merge: auto-resolve compared changes and created the merge commit"
        $resolvedLines = @('Result: resolved automatically - no change from either side was dropped.',
            'The branch still has to pass the test command before it is pushed.', 'Files:')
        foreach ($file in @($attempt.resolved)) {
            $resolvedLines += "  - $file  [$(Get-ConflictKindText -Code ([string]$conflictCodes[$file]) -Source $source -Branch $branch)]"
            $resolvedLines += "      resolved: $($attempt.methods[$file])"
        }
        Write-ConflictLog -Title 'CONFLICT RESOLVED' -Source $source -Branch $branch -Lines $resolvedLines
        if ($DeferPublish) { return $true }
        return (Complete-MergedBranch -Node $Node -WorkDir $WorkDir -RepoDir $RepoDir -PartialFiles @())
    }
    # Capture the conflicting lines before the merge is aborted, so the log shows what to fix.
    $details = @(Get-ConflictFileDetails -WorkDir $WorkDir -Files $unresolvedFiles -Codes $conflictCodes -Source $source -Branch $branch)
    Undo-InProgressMerge -WorkDir $WorkDir -LeaveOnBranch $true
    Register-MergeConflict -Node $Node -Source $source -Branch $branch -Files $unresolvedFiles `
        -Reason "merge conflict - could not resolve automatically without losing a change; branch left unchanged ($($unresolvedFiles.Count) file(s): $($unresolvedFiles -join ', '))" `
        -Details $details
    return $false
}

function Register-BranchError {
    # Records an unexpected exception for ONE branch so the run can continue with the others.
    param([hashtable]$Node, $ErrorRecord, [string]$Message = '')
    $branch = [string]$Node.Branch
    $source = [string]$Node.Source
    $msg = $Message
    if ([string]::IsNullOrWhiteSpace($msg)) {
        try { $msg = [string]$ErrorRecord.Exception.Message } catch { $msg = 'unknown error' }
    }
    if ([string]::IsNullOrWhiteSpace($msg)) { $msg = 'unknown error' }
    Write-Host "::error::unexpected error on '$branch' (merging '$source'): $msg - branch skipped, other branches continue"
    Write-Log -Label 'branch-error' -Object @{ branch = $branch; source = $source; message = $msg }
    [void]$script:state.errors.Add("$source -> $branch")
    [void]$script:state.errorDetails.Add(@{ source = $source; branch = $branch; message = $msg })
    $nodeState = Get-NodeState -Branch $branch
    $sourceSha = if ($nodeState) { [string]$nodeState.sourceSha } else { '' }
    $mergeSha = if ($nodeState) { [string]$nodeState.mergeCommit } else { '' }
    Add-BranchResult -Branch $branch -Source $source -Action 'error' -Reason "unexpected error: $msg" -SourceSha $sourceSha -MergeSha $mergeSha
    try { Set-NodeState -Branch $branch -Fields @{ phase = 'error'; wtPath = '' } } catch { }
}

function Invoke-SyncNodeWave {
    # Merges a set of branches that do not depend on each other, then resolves, tests and pushes them. Returns branch -> success.
    param([object[]]$Nodes, [string]$RepoDir)
    $okByBranch = @{}
    $prepared = @()
    foreach ($node in @($Nodes)) {
        $branch = $node.Branch
        $source = $node.Source
        # Safety guard stays OUTSIDE the per-branch try/catch: it must stop the whole run.
        if ($branch -eq $script:mainBranch) { throw "Layer-1 guard: refusing to touch '$script:mainBranch'." }
        try {
            Write-Step "Sync $source -> $branch"
            if (-not (Test-GitRef -Dir $RepoDir -Ref $branch)) {
                Write-Log -Label 'skip' -Object @{ branch = $branch; reason = 'branch-not-found-on-remote' }
                [void]$script:state.skipped.Add($branch)
                Add-BranchResult -Branch $branch -Source $source -Action 'skip' -Reason 'branch not found on remote'
                $okByBranch[$branch] = $false
                continue
            }
            if ($node.Kind -eq 'child' -and -not (Test-GitRef -Dir $RepoDir -Ref $source)) {
                Write-Log -Label 'skip' -Object @{ branch = $branch; reason = "release-not-found: $source" }
                [void]$script:state.skipped.Add($branch)
                Add-BranchResult -Branch $branch -Source $source -Action 'skip' -Reason "$($script:releasePrefix) branch not found on remote"
                $okByBranch[$branch] = $false
                continue
            }
            Invoke-Git -ArgList @('merge-base', '--is-ancestor', "origin/$source", "origin/$branch") -Dir $RepoDir -MustSucceed $false | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Write-Log -Label 'up-to-date' -Object @{ branch = $branch; source = $source }
                [void]$script:state.skipped.Add($branch)
                Add-BranchResult -Branch $branch -Source $source -Action 'up-to-date' -Reason 'already contains the source changes'
                # Already containing the source is a GOOD state, not a failure. Returning $true lets
                # this branch's children still sync (e.g. after a previous run pushed the release
                # but was interrupted before reaching the children).
                $okByBranch[$branch] = $true
                Set-NodeState -Branch $branch -Fields @{ source = $source; kind = [string]$node.Kind; phase = 'up-to-date' }
                continue
            }

            # --- resume: reuse saved progress for this branch when it is still valid ---------
            $baseSha = ([string]((Invoke-Git -ArgList @('rev-parse', "origin/$branch") -Dir $RepoDir -MustSucceed $false) | Select-Object -First 1)).Trim()
            $srcSha0 = ([string]((Invoke-Git -ArgList @('rev-parse', "origin/$source") -Dir $RepoDir -MustSucceed $false) | Select-Object -First 1)).Trim()
            $cp = Get-ResumableCheckpoint -Node $node -RepoDir $RepoDir -BaseSha $baseSha -SourceSha $srcSha0
            if ($cp -and $cp.Kind -eq 'merged') {
                $wtR = New-MergeWorktree -RepoDir $RepoDir -Branch $branch -Ref $cp.Commit
                if ($wtR) {
                    Write-Host "cascade-merge:resume=reuse-merge $branch (finished merge $($cp.Commit.Substring(0, 7)) is reused; merge and conflict resolution are not redone)"
                    $prepared += @{ Node = $node; WorkDir = $wtR; Resumed = $true; Conflict = $false; Files = @() }
                    continue
                }
                Clear-NodeCheckpoint -Branch $branch -RepoDir $RepoDir
            }
            elseif ($cp -and $cp.Kind -eq 'conflict') {
                $wtC = [string]$cp.WtPath
                if (-not (@($script:liveWorktrees) -contains $wtC)) { [void]$script:liveWorktrees.Add($wtC) }
                $stillUnmerged = @(Get-UnmergedPaths -WorkDir $wtC)
                if ($stillUnmerged.Count -gt 0) {
                    Write-Host "cascade-merge:resume=reuse-conflict $branch ($($stillUnmerged.Count) file(s) still in conflict; the merge in progress is reused)"
                    $prepared += @{ Node = $node; WorkDir = $wtC; Resumed = $true; Conflict = $true; Files = $stillUnmerged }
                    continue
                }
                if (Complete-MergeCommit -WorkDir $wtC) {
                    Write-Host "cascade-merge:resume=reuse-conflict $branch (all conflicts were already resolved; merge commit created)"
                    $prepared += @{ Node = $node; WorkDir = $wtC; Resumed = $true; Conflict = $false; Files = @() }
                    continue
                }
                Clear-NodeCheckpoint -Branch $branch -RepoDir $RepoDir
            }
            # Fresh progress for this branch (nothing reusable).
            Set-NodeState -Branch $branch -Fields @{
                source = $source; kind = [string]$node.Kind; phase = 'started'
                baseSha = $baseSha; sourceSha = $srcSha0; mergeCommit = ''; testedSha = ''; wtPath = ''
            }

            $wt = New-MergeWorktree -RepoDir $RepoDir -Branch $branch
            if (-not $wt) {
                Write-Log -Label 'skip' -Object @{ branch = $branch; reason = 'cannot-checkout' }
                [void]$script:state.skipped.Add($branch)
                Add-BranchResult -Branch $branch -Source $source -Action 'skip' -Reason 'cannot checkout branch in workspace'
                $okByBranch[$branch] = $false
                continue
            }
            $prepared += @{ Node = $node; WorkDir = $wt; Resumed = $false; Conflict = $false; Files = @() }
        }
        catch {
            Register-BranchError -Node $node -ErrorRecord $_
            $okByBranch[$branch] = $false
        }
    }
    if ($prepared.Count -eq 0) {
        Write-Output -NoEnumerate $okByBranch
        return
    }
    $toMerge = @($prepared | Where-Object { -not $_.Resumed })
    $mergeMap = @{}
    if ($toMerge.Count -gt 0) {
        Write-Host ("cascade-merge: merging {0} branch(es) in parallel (shared git objects, no extra clone)" -f $toMerge.Count)
        $mergeMap = Invoke-ParallelGitMerges -Items $toMerge
    }
    $clean = @()
    $conflicted = @()
    foreach ($item in $prepared) {
        if ($item.Resumed) {
            # Saved progress: no merge to run. Continue straight to tests/push, or to the
            # remaining conflict resolution.
            if ($item.Conflict) { $conflicted += @{ Node = $item.Node; WorkDir = $item.WorkDir; Files = @($item.Files) } }
            else { $clean += $item }
            continue
        }
        $merge = $mergeMap[$item.Node.Branch]
        if ($merge -and $merge.TimedOut) {
            $script:runHadTimeout = $true
            Register-BranchError -Node $item.Node -Message "merge timed out after $($script:mergeTimeoutSec) s and was stopped"
            Set-NodeState -Branch $item.Node.Branch -Fields @{ phase = 'error' }
            $okByBranch[$item.Node.Branch] = $false
            Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $item.WorkDir
            continue
        }
        if ($merge -and [int]$merge.ExitCode -eq 0) { $clean += $item }
        else {
            $files = @()
            if ($merge) { $files = @($merge.Unmerged) }
            if ($files.Count -eq 0) { $files = @(Get-UnmergedPaths -WorkDir $item.WorkDir) }
            $conflicted += @{ Node = $item.Node; WorkDir = $item.WorkDir; Files = $files }
        }
    }
    # Each branch is isolated: an unexpected error in one branch is recorded and the loop
    # moves on to the next branch instead of aborting the whole run.
    # Several branches in one wave share the test time. Crash and resume-test hooks stay on the
    # one-by-one path so a killed run still stops at the same step.
    $useFastWave = [string]::IsNullOrWhiteSpace([string]$env:CASCADE_MERGE_CRASH_AT) `
        -and [string]::IsNullOrWhiteSpace([string]$env:CASCADE_MERGE_THROW_AT) `
        -and [string]::IsNullOrWhiteSpace([string]$env:CASCADE_MERGE_TEST_CMD) `
        -and ([int]$script:testParallel -gt 1) `
        -and (($clean.Count + $conflicted.Count) -ge 2)
    if ($useFastWave) {
        Invoke-FastMergedWave -Clean $clean -Conflicted $conflicted -RepoDir $RepoDir -OkByBranch $okByBranch
        Write-Output -NoEnumerate $okByBranch
        return
    }
    foreach ($item in $clean) {
        try { $okByBranch[$item.Node.Branch] = Complete-MergedBranch -Node $item.Node -WorkDir $item.WorkDir -RepoDir $RepoDir -PartialFiles @() }
        catch {
            Register-BranchError -Node $item.Node -ErrorRecord $_
            $okByBranch[$item.Node.Branch] = $false
        }
        finally { Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $item.WorkDir }
    }
    foreach ($item in $conflicted) {
        $cb = [string]$item.Node.Branch
        # Remember where this unfinished merge lives, so an interruption (Ctrl+C or kill) leaves the
        # worktree on disk and a resume can pick the same merge up again.
        Set-NodeState -Branch $cb -Fields @{ phase = 'conflict'; wtPath = [string]$item.WorkDir }
        if (-not (@($script:preserveWt) -contains $item.WorkDir)) { [void]$script:preserveWt.Add($item.WorkDir) }
        $script:conflictInFlight = $cb
        try {
            $okByBranch[$cb] = Resolve-MergeConflictForNode -Node $item.Node -WorkDir $item.WorkDir -RepoDir $RepoDir -ConflictFiles @($item.Files)
            $script:conflictInFlight = $null
        }
        catch {
            $script:conflictInFlight = $null
            Register-BranchError -Node $item.Node -ErrorRecord $_
            $okByBranch[$cb] = $false
            # Never leave a half-finished merge behind on the failed branch.
            try { Undo-InProgressMerge -WorkDir $item.WorkDir -LeaveOnBranch $true } catch { }
        }
        finally {
            if ([string]::IsNullOrEmpty($script:conflictInFlight)) {
                # Finished (resolved, skipped or failed): the worktree is no longer needed.
                $script:preserveWt.Remove($item.WorkDir)
                $cs = Get-NodeState -Branch $cb
                if ($cs -and [string]$cs.phase -eq 'conflict') {
                    Set-NodeState -Branch $cb -Fields @{ phase = 'conflict-skipped'; wtPath = '' }
                }
                Remove-MergeWorktree -RepoDir $RepoDir -WorkDir $item.WorkDir
            }
            # else: interrupted mid-resolution -> keep the worktree for the next run's resume.
        }
    }
    Write-Output -NoEnumerate $okByBranch
}

function Get-MissingPrerequisites {
    # Software this computer needs before anything is touched. Returns one "what - how to fix" line per problem.
    $missing = New-Object System.Collections.Generic.List[string]
    if ($null -eq (Get-Command git -ErrorAction SilentlyContinue)) {
        $missing.Add('Git is not installed. Install it from https://git-scm.com/download/win, then open a new terminal.')
    }
    if (-not [string]::IsNullOrWhiteSpace($env:CASCADE_MERGE_TEST_CMD)) { return ,$missing }
    $tools = New-Object System.Collections.Generic.List[string]
    if ($script:useTestCommand) {
        $first = ([string]$script:testCmd).Trim()
        if ($first -match '^"([^"]+)"') { $first = $Matches[1] } else { $first = ($first -split '\s+')[0] }
        if ($first) { $tools.Add($first) }
    }
    else { $tools.Add('node') }
    if (Test-Path -LiteralPath (Join-Path (Get-Location).Path 'package.json')) { $tools.Add('npm') }
    foreach ($tool in @($tools | Select-Object -Unique)) {
        if ($null -ne (Get-Command $tool -ErrorAction SilentlyContinue)) { continue }
        if ($tool -in @('node', 'npm', 'npx')) {
            $missing.Add("'$tool' was not found. Install Node.js (it includes npm) from https://nodejs.org, then open a new terminal.")
        }
        else {
            $missing.Add("'$tool' was not found. It is the first word of testCommand in config/cascade-merge.json. Install it, or change testCommand.")
        }
    }
    return ,$missing
}

function Stop-ForPrerequisites {
    # Ends the run before any branch is touched. Exit 8 tells the supervisor not to retry: retrying cannot install software.
    param([string[]]$Problems)
    Write-Host ''
    Write-Host '  THIS COMPUTER IS NOT READY FOR CASCADE-MERGE. Nothing was changed.'
    foreach ($p in $Problems) { Write-Host "::error::$p" }
    Write-Host '  Fix the items above, then run cascade-merge again.'
    Write-Host 'cascade-merge:fatal=prerequisites-missing'
    exit 8
}

# --- setup ---------------------------------------------------------------

try {
    Write-Step "Start"

    # Only one run at a time: two runs would fight over the same repo, stash and worktrees.
    # A lock left by a killed run (its process is gone) is stale and is taken over here.
    if (-not (Enter-RunLock)) {
        Write-Host "::error::another cascade-merge run (pid $($script:lockOwnerPid)) is already active on this repo. Wait for it to finish, or stop it, then run again."
        Write-Host 'cascade-merge:fatal=already-running'
        exit 3
    }

    # A git fetch/push that stalls (no data for 2 minutes) fails instead of hanging the run.
    if ([string]::IsNullOrWhiteSpace($env:GIT_HTTP_LOW_SPEED_LIMIT)) {
        $env:GIT_HTTP_LOW_SPEED_LIMIT = '1000'
        $env:GIT_HTTP_LOW_SPEED_TIME  = '120'
    }

    # If a previous run was killed before it could restore the person's branch and stashed
    # changes, do that first (no-op when there is nothing to recover).
    Restore-FromPreviousRun
    if ($RestoreOnly) {
        Write-Host 'cascade-merge:restore-only=done'
        exit 0
    }

    $jestSrc = Join-Path $PSScriptRoot 'run-jest29.cjs'
    $script:jestHelper = Join-Path $env:TEMP 'cascade-merge-run-jest29.cjs'
    if (Test-Path -LiteralPath $jestSrc) {
        Copy-Item -LiteralPath $jestSrc -Destination $script:jestHelper -Force
    }

    $exclude = @()
    $maxReleases = 0

    if (Test-Path -LiteralPath $script:configPath) {
        $raw = Get-Content -LiteralPath $script:configPath -Raw
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            try {
                $cfg = $raw | ConvertFrom-Json
                if ($cfg.PSObject.Properties['exclude'])       { $exclude = @($cfg.exclude) }
                if ($cfg.PSObject.Properties['excludePatterns']) { $script:excludePatterns = @($cfg.excludePatterns) }
                if ($cfg.PSObject.Properties['excludePRs'])    { $script:excludePRs = @($cfg.excludePRs) }
             if ($cfg.PSObject.Properties['skipPrefixes'])  { $script:skipPrefixes = @($cfg.skipPrefixes) }
                if ($cfg.PSObject.Properties['targets'])       { $script:targets = @($cfg.targets) }
                if ($cfg.PSObject.Properties['syncMode'])      { $script:syncMode = [string]$cfg.syncMode }
                if ($cfg.PSObject.Properties['testCommand'])   { if ($cfg.testCommand) { $script:testCmd = [string]$cfg.testCommand } }
                if ($cfg.PSObject.Properties['useTestCommand']) { $script:useTestCommand = [bool]$cfg.useTestCommand }
                if ($cfg.PSObject.Properties['email'] -and $null -ne $cfg.email) {
                    $em = $cfg.email
                    $emailKeys = @('enabled','smtpHost','smtpPort','useSsl','from','credentialUser','credentialPasswordEnv','domain','defaultRecipient','subjectPrefix','attachReport','sendSummaryReport')
                    foreach ($k in $emailKeys) {
                        if (-not $em.PSObject.Properties[$k]) { continue }
                        switch ($k) {
                            'enabled'            { $script:emailEnabled = [bool]$em.enabled }
                            'smtpHost'           { $script:emailSmtpHost = [string]$em.smtpHost }
                            'smtpPort'           { if ([int]$em.smtpPort -gt 0) { $script:emailSmtpPort = [int]$em.smtpPort } }
                            'useSsl'             { $script:emailUseSsl = [bool]$em.useSsl }
                            'from'               { $script:emailFrom = [string]$em.from }
                            'credentialUser'     { $script:emailCredentialUser = [string]$em.credentialUser }
                            'credentialPasswordEnv' { if ($em.credentialPasswordEnv) { $script:emailPasswordEnv = [string]$em.credentialPasswordEnv } }
                            'domain'             { $script:emailDomain = [string]$em.domain }
                            'defaultRecipient'   { $script:emailDefaultRecipient = [string]$em.defaultRecipient }
                            'subjectPrefix'      { if ($em.subjectPrefix) { $script:emailSubjectPrefix = [string]$em.subjectPrefix } }
                            'attachReport'       { $script:emailAttachReport = [bool]$em.attachReport }
                            'sendSummaryReport'  { $script:emailSendSummaryReport = [bool]$em.sendSummaryReport }
                        }
                    }
                    if ($em.PSObject.Properties['recipients'] -and $null -ne $em.recipients) {
                        $script:emailRecipients = @{}
                        foreach ($prop in $em.recipients.PSObject.Properties) {
                            if (-not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
                                $script:emailRecipients[[string]$prop.Name] = [string]$prop.Value
                            }
                        }
                    }
                    # email.cc: extra addresses CC'd on every conflict and summary email. Accepts a
                    # JSON array of addresses (one address per element). Invalid entries are ignored.
                    if ($em.PSObject.Properties['cc'] -and $null -ne $em.cc) {
                        $script:emailCc = New-Object System.Collections.Generic.List[string]
                        $seenCc = @{}
                        foreach ($addr in @($em.cc)) {
                            $text = [string]$addr
                            if (-not (Test-EmailAddress $text)) { continue }
                            $text = $text.Trim()
                            $key = $text.ToLowerInvariant()
                            if ($seenCc.ContainsKey($key)) { continue }
                            $seenCc[$key] = $true
                            $script:emailCc.Add($text)
                        }
                        if ($script:emailCc.Count -gt 0) {
                            Write-Host ("cascade-merge:email-cc={0}" -f (@($script:emailCc) -join ', '))
                        }
                    }
                }
                if ($cfg.PSObject.Properties['pauseBetweenBranchesSeconds']) {
                    $pauseVal = [double]$cfg.pauseBetweenBranchesSeconds
                    if ($pauseVal -gt 0 -and $pauseVal -le 60) { $script:pauseBetweenBranchesSec = $pauseVal }
                }
                if ($cfg.PSObject.Properties['maxReleases'])   { $maxReleases = [int]$cfg.maxReleases }
                if ($cfg.PSObject.Properties['mainBranch'])    { if ($cfg.mainBranch) { $script:mainBranch = [string]$cfg.mainBranch } }
                if ($cfg.PSObject.Properties['releasePrefix']) { if ($cfg.releasePrefix) { $script:releasePrefix = [string]$cfg.releasePrefix } }
                if ($cfg.PSObject.Properties['reportEnabled']) { $script:reportEnabled = [bool]$cfg.reportEnabled }
                if ($cfg.PSObject.Properties['reportTitle'])   { if ($cfg.reportTitle) { $script:reportTitle = [string]$cfg.reportTitle } }
                if ($cfg.PSObject.Properties['reportHistory']) { $script:reportHistory = [int]$cfg.reportHistory }
                if ($cfg.PSObject.Properties['reportFile'])    { if ($cfg.reportFile) { $script:reportFile = [string]$cfg.reportFile } }
                if ($cfg.PSObject.Properties['reportDateWise']) { $script:reportDateWise = [bool]$cfg.reportDateWise }
                if ($cfg.PSObject.Properties['liveSummaryFile']) {
                    if ($cfg.liveSummaryFile) { $script:liveSummaryFile = [string]$cfg.liveSummaryFile }
                    else { $script:liveSummaryFile = $null }
                }
                if ($cfg.PSObject.Properties['testTimeoutMinutes'])  { if ([double]$cfg.testTimeoutMinutes -gt 0)  { $script:testTimeoutSec  = [int]([double]$cfg.testTimeoutMinutes * 60) } }
                if ($cfg.PSObject.Properties['testParallel']) { $script:testParallel = [int]$cfg.testParallel }
                if ($cfg.PSObject.Properties['mergeTimeoutMinutes']) { if ([double]$cfg.mergeTimeoutMinutes -gt 0) { $script:mergeTimeoutSec = [int]([double]$cfg.mergeTimeoutMinutes * 60) } }
            }
            catch {
                Write-Host "::warning::config/cascade-merge.json malformed; using defaults"
            }
        }
    }

    $envCredentialUser = ([string]$env:CASCADE_MERGE_EMAIL_CREDENTIAL_USER).Trim()
    if (Test-EmailAddress $envCredentialUser) {
        $script:emailCredentialUser = $envCredentialUser
    }
    $envDefaultRecipient = ([string]$env:CASCADE_MERGE_DEFAULT_RECIPIENT).Trim()
    if (Test-EmailAddress $envDefaultRecipient) {
        $script:emailDefaultRecipient = $envDefaultRecipient
    }
    $envRunnerEmail = ([string]$env:CASCADE_MERGE_WORKFLOW_RUNNER_EMAIL).Trim()
    if (([string]$env:GITHUB_ACTIONS -eq 'true') -and -not [string]::IsNullOrWhiteSpace($envRunnerEmail) -and -not (Test-DeliverableEmailAddress $envRunnerEmail)) {
        Write-Host "::warning::CASCADE_MERGE_WORKFLOW_RUNNER_EMAIL is not a deliverable email address; it will be ignored."
    }
    $envPrOwnerEmail = ([string]$env:CASCADE_MERGE_PR_OWNER_EMAIL).Trim()
    if (([string]$env:GITHUB_ACTIONS -eq 'true') -and -not [string]::IsNullOrWhiteSpace($envPrOwnerEmail) -and -not (Test-DeliverableEmailAddress $envPrOwnerEmail)) {
        Write-Host "::warning::CASCADE_MERGE_PR_OWNER_EMAIL is not a deliverable email address; it will be ignored."
    }

    # Fill any email setting the person left empty (git identity, MX lookup) after config load.
    Resolve-EmailDynamicSettings

    # Test hooks: short timeouts so the "stuck test" / "stuck merge" cases finish in seconds.
    $envSec = 0
    if ([int]::TryParse([string]$env:CASCADE_MERGE_TEST_TIMEOUT_SEC, [ref]$envSec) -and $envSec -gt 0) { $script:testTimeoutSec = $envSec }
    $envSec = 0
    if ([int]::TryParse([string]$env:CASCADE_MERGE_MERGE_TIMEOUT_SEC, [ref]$envSec) -and $envSec -gt 0) { $script:mergeTimeoutSec = $envSec }
    Write-Host ("cascade-merge:timeouts test={0}s merge={1}s" -f $script:testTimeoutSec, $script:mergeTimeoutSec)

    # Test-BranchExcluded reads this script-scoped list.
    # Accept both legacy string entries and object entries such as { "name": "Release-X" }.
    $normalizedExclude = @()
    foreach ($item in @($exclude)) {
        $name = $null
        if ($item -is [string]) {
            $name = [string]$item
        }
        elseif ($null -ne $item -and $item.PSObject -and $item.PSObject.Properties['name']) {
            $name = [string]$item.name
        }
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            $normalizedExclude += $name.Trim()
        }
    }
    $exclude = @($normalizedExclude | Select-Object -Unique)
    $script:exclude = $exclude

    # Non-numeric or non-positive PR entries in the config are ignored.
    $validPRs = @()
    foreach ($item in @($script:excludePRs)) {
        $num = 0
        if ([int]::TryParse([string]$item, [ref]$num) -and $num -gt 0 -and $validPRs -notcontains $num) {
            $validPRs += $num
        }
    }
    $script:excludePRs = $validPRs

    if ($exclude.Count -gt 0) {
        Write-Host "cascade-merge:exclude-branches=$($exclude -join ', ')"
    }
    if ($script:excludePatterns.Count -gt 0) {
        Write-Host "cascade-merge:exclude-patterns=$($script:excludePatterns -join ', ')"
    }
    if ($script:excludePRs.Count -gt 0) {
        Write-Host "cascade-merge:exclude-prs=$($script:excludePRs -join ', ')"
    }

    if ([string]::IsNullOrWhiteSpace($script:mainBranch)) {
        $script:mainBranch = Resolve-DefaultBranch
        if (-not [string]::IsNullOrWhiteSpace($script:mainBranch)) {
            Write-Host "cascade-merge:mainBranch=auto-detected=$script:mainBranch"
        }
    }
    if ([string]::IsNullOrWhiteSpace($script:mainBranch)) {
        throw 'Could not determine "mainBranch". Set it in config/cascade-merge.json or make origin/HEAD resolvable so it can be auto-detected.'
    }
    try { $script:npmRoot = [System.IO.Path]::GetFullPath($script:npmRoot) } catch { }
    try { $script:buildRoot = [System.IO.Path]::GetFullPath($script:buildRoot) } catch { }
    # %TEMP% is often the 8.3 short path (C:\Users\AYUSHI~1.GUP\...). A worktree created from it
    # gets a short root while Vite resolves files to long paths, which makes path.relative() produce
    # "..\..\..\Ayushi.Gupta\..." and breaks the HTML asset name. Normalize to the long path.
    try { $script:mergeWtRoot = [System.IO.Path]::GetFullPath($script:mergeWtRoot) } catch { }

    # --- report helpers (defined early so every run can write a report) -------

    function Get-ReportRunId {
        # Run id shown in the reports: UTC time, short main SHA and the run mode.
        $sha = $script:mainSha
        $short = ''
        if ($sha) { $short = " ($sha)"; if ($short.Length -gt 9) { $short = " ($($sha.Substring(0,7)))" } }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + ' UTC'
        return "$stamp$short"
    }

    function Get-DateWiseReportPath {
        # Path of this run's report: reports/<date>/<name>-<time><ext> next to $BaseReportFile.
        param([string]$BaseReportFile)
        $now = Get-Date
        $dateFolder = $now.ToUniversalTime().ToString('yyyy-MM-dd')
        $timestamp = $now.ToUniversalTime().ToString('HH-mm-ss')
        $baseDir = Split-Path -Parent $BaseReportFile
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($BaseReportFile)
        $ext = [System.IO.Path]::GetExtension($BaseReportFile)
        $reportDir = Join-Path $baseDir "reports\$dateFolder"
        New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
        return (Join-Path $reportDir "$baseName-$timestamp$ext")
    }

    function Get-ReportIssueNumber {
        # Number of the open GitHub issue titled reportTitle, or $null.
        $q = "repo:$script:repoFullName state:open in:title `"$script:reportTitle`""
        $res = Invoke-GithubApiJson -Path "search/issues?q=$([uri]::EscapeDataString($q))"
        if ($null -ne $res -and $res.total_count -gt 0 -and @($res.items).Count -gt 0) {
            return [int]$res.items[0].number
        }
        return $null
    }

    function Add-RunHistory {
        # Appends one entry for this run to reports/cascade-merge-history.json. The file keeps every run.
        param([string]$Status)
        $historyPath = Join-Path $script:homeRoot 'reports\cascade-merge-history.json'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $historyPath) | Out-Null

        $entries = New-Object System.Collections.Generic.List[object]
        if (Test-Path -LiteralPath $historyPath) {
            try {
                $raw = Get-Content -LiteralPath $historyPath -Raw
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $parsed = ConvertFrom-Json -InputObject $raw
                    foreach ($e in $parsed) { $entries.Add($e) }
                }
            }
            catch {
                $backup = "$historyPath.unreadable-$((Get-Date).ToString('yyyyMMddHHmmss'))"
                Move-Item -LiteralPath $historyPath -Destination $backup -Force
                Write-Host "::warning::run history was unreadable; kept it as $backup and started a new file"
            }
        }

        $report = $null
        if ($script:lastReportPath) {
            $report = $script:lastReportPath
            if ($report.StartsWith($script:homeRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                $report = $report.Substring($script:homeRoot.Length).TrimStart('\', '/') -replace '\\', '/'
            }
        }

        $entries.Add([ordered]@{
            runId           = $script:runId
            finishedAt      = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            status          = $Status
            mainBranch      = $script:mainBranch
            mainCommit      = $script:mainSha
            pushed          = @($script:state.updated)
            skipped         = @($script:state.skipped)
            skippedChildren = @($script:state.skippedChildren)
            conflicts       = @($script:state.conflictDetails | ForEach-Object { [ordered]@{ branch = $_.branch; source = $_.source; files = @($_.files) } })
            testsFailed     = @($script:state.testFails)
            pushFailed      = @($script:state.pushFails)
            errors          = @($script:state.errors)
            results         = @($script:state.results | ForEach-Object { [ordered]@{ branch = $_.branch; source = $_.source; action = $_.action; reason = $_.reason; sourceSha = $_.sourceSha; mergeSha = $_.mergeSha } })
            emails          = [ordered]@{ sent = $script:emailsSent; failed = $script:emailsFailed }
            report          = $report
        })

        $tmp = "$historyPath.tmp"
        ConvertTo-Json -InputObject @($entries.ToArray()) -Depth 6 | Set-Content -LiteralPath $tmp -Encoding utf8
        Move-Item -LiteralPath $tmp -Destination $historyPath -Force
        Write-Host "cascade-merge:history=$historyPath"
    }

    function Update-StepReport {
        # Writes this run's report: a date-wise or local report file, or the GitHub report issue.
        if (-not $script:reportEnabled) {
            Write-Host "cascade-merge:report=disabled"
            return
        }

        $runId = Get-ReportRunId

        if ($script:reportFile) {
            if (-not [System.IO.Path]::IsPathRooted($script:reportFile)) {
                $script:reportFile = Join-Path $script:homeRoot $script:reportFile
            }
            # In local-repo mode a target branch may not contain .opencode (e.g. old
            # pre-sync branches), so git checkout removes this directory from the
            # working tree. Ensure the report parent exists before we write it.
            $reportDir = Split-Path -Parent $script:reportFile
            if (-not [string]::IsNullOrWhiteSpace($reportDir)) {
                New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
            }
            
            $runBlock = @(
                $runId,
                '',
                ($summaryMarkdown -join "`n")
            ) -join "`n"
            
            if ($script:reportDateWise) {
                # Date-wise report: save to reports/YYYY-MM-DD/report-HH-MM-SS.md
                $dateWisePath = Get-DateWiseReportPath -BaseReportFile $script:reportFile
                $bodyText = @(
                    "## $script:reportTitle",
                    '',
                    "Run at: $runId",
                    '',
                    ($summaryMarkdown -join "`n"),
                    ''
                ) -join "`n"
                Set-Content -LiteralPath $dateWisePath -Value $bodyText -Encoding utf8
                $script:lastReportPath = $dateWisePath
                Write-Host "cascade-merge:report=date-wise ($dateWisePath)"
                return
            }
            
            $oldRuns = @()
            if (Test-Path -LiteralPath $script:reportFile) {
                $existingBody = Get-Content -LiteralPath $script:reportFile -Raw
                $segments = @($existingBody -split '(?m)^<!-- run -->')
                $oldRuns = @($segments[1..($segments.Count - 1)] | ForEach-Object { ($_ -replace '^<!-- run -->', '').Trim() } | Where-Object { $_ -ne '' })
            }
            $runs = @($runBlock) + $oldRuns
            if ($runs.Count -gt $script:reportHistory) {
                $runs = $runs[0..($script:reportHistory - 1)]
            }
            $bodyText = @(
                "## $script:reportTitle",
                '',
                'Latest runs for the cascade-merge automation. Each run reports which branches were updated and which had conflicts or failures.',
                'Every run is recorded, including runs with nothing to sync.',
                '',
                '## Run history',
                '',
                (($runs | ForEach-Object { "<!-- run -->$_" }) -join "`n`n"),
                ''
            ) -join "`n"
            if ($bodyText.Length -gt 60000) {
                $bodyText = $bodyText.Substring(0, 60000)
                Write-Host "::warning::cascade-merge report truncated to 60000 chars"
            }
            Set-Content -LiteralPath $script:reportFile -Value $bodyText -Encoding utf8
            $script:lastReportPath = $script:reportFile
            Write-Host "cascade-merge:report=local-file ($script:reportFile)"
            return
        }

        $issueNumber = Get-ReportIssueNumber

        $runBlock = @(
            $runId,
            '',
            ($summaryMarkdown -join "`n")
        ) -join "`n"

        $oldRuns = @()
        if ($null -ne $issueNumber) {
            $issue = Invoke-GithubApiJson -Path "repos/$script:repoFullName/issues/$issueNumber"
            $existingBody = [string]$issue.body
            $segments = @($existingBody -split '(?m)^<!-- run -->')
            $oldRuns = @($segments[1..($segments.Count - 1)] | ForEach-Object { ($_ -replace '^<!-- run -->', '').Trim() } | Where-Object { $_ -ne '' })
        }

        $runs = @($runBlock) + $oldRuns
        if ($runs.Count -gt $script:reportHistory) {
            $runs = $runs[0..($script:reportHistory - 1)]
        }

        $bodyText = @(
            "## $script:reportTitle",
            '',
            'Latest runs for the cascade-merge automation. Each run reports which branches were updated and which had conflicts or failures.'
            'Every run is recorded, including runs with nothing to sync.',
            '',
            '## Run history',
            '',
            (($runs | ForEach-Object { "<!-- run -->$_" }) -join "`n`n"),
            ''
        ) -join "`n"

        if ($bodyText.Length -gt 60000) {
            $bodyText = $bodyText.Substring(0, 60000)
            Write-Host "::warning::cascade-merge report truncated to 60000 chars"
        }

        if ($null -eq $issueNumber) {
            Write-Host "cascade-merge:report=creating-issue '$script:reportTitle'"
            $payload = @{ title = $script:reportTitle; body = $bodyText } | ConvertTo-Json -Depth 4
            Invoke-GithubApi -Method POST -Path "repos/$script:repoFullName/issues" -Body $payload | Out-Null
            return
        }

        Write-Host "cascade-merge:report=updating-issue #$issueNumber"
        $payload = @{ body = $bodyText } | ConvertTo-Json -Depth 4
        Invoke-GithubApi -Method PATCH -Path "repos/$script:repoFullName/issues/$issueNumber" -Body $payload | Out-Null
    }

    $missingPrereqs = Get-MissingPrerequisites
    if ($missingPrereqs.Count -gt 0) { Stop-ForPrerequisites -Problems @($missingPrereqs) }

    # Test hook: CASCADE_MERGE_OFFLINE=1 skips every GitHub call (repo lookup, token, PR and branch
    # listing). It needs "targets" in the config, which supplies the plan instead.
    # Determine sync mode (pr-only, prefix-only, both). Defined here because the offline
    # branch-list fallback below needs it before the discovery section runs.
    $mode = ([string]$script:syncMode).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($mode)) { $mode = 'pr-only' }
    if ($mode -notin @('pr-only', 'prefix-only', 'both')) {
        throw "Invalid syncMode '$mode'. Use 'pr-only', 'prefix-only', or 'both'."
    }
    # Keep helper functions consistent with the normalized mode used for discovery.
    $script:syncMode = $mode
    Write-Host ("cascade-merge:syncMode={0}; releasePrefix={1}" -f $mode, $script:releasePrefix)

    $offline = ([string]$env:CASCADE_MERGE_OFFLINE -match '^(1|true|yes)$')
    if ($offline) {
        # Prefix/ancestry discovery needs no GitHub data, so it may run without targets.
        $offlineNeedsTargets = (@($script:targets).Count -eq 0) -and
            ($mode -notin @('prefix-only', 'both'))
        if ($offlineNeedsTargets) { throw 'CASCADE_MERGE_OFFLINE needs "targets" in config/cascade-merge.json (or syncMode prefix-only/both).' }
        $script:repoFullName = 'offline/offline'
        Write-Host 'cascade-merge:mode=offline-test (no GitHub calls; plan comes from config targets or prefix discovery)'
    }
    else {
        $script:repoFullName = Resolve-RepoFullName
        if ([string]::IsNullOrWhiteSpace($script:repoFullName)) {
            throw 'Could not determine the GitHub repository. Set GITHUB_REPOSITORY or run this script inside a clone whose origin remote is on github.com.'
        }
        Write-Host "cascade-merge:repo=$script:repoFullName"

        try { $script:token = Get-GitHubToken }
        catch {
            Stop-ForPrerequisites -Problems @('Git has no GitHub login on this computer. Run "git pull" once in this repository and sign in to GitHub when asked.')
        }
        Write-Host 'cascade-merge:auth=git-credentials (Git Credential Manager)'
    }

    # --- discover PRs ----------------------------------------------------

    Write-Step "Discover open pull requests"
    try {
        if ($offline) { $prs = @() } else { $prs = Get-OpenPrs }
    }
    catch {
        Write-Host "::error::could not list open PRs: $($_.Exception.Message)"
        Write-Host "cascade-merge:fatal=pr-list-failed"
        if ($script:stepSummary) {
            Add-Content -LiteralPath $script:stepSummary -Value "## Cascade merge`n`n**Stopped before any branch change:** listing open PRs failed." -Encoding utf8
        }
        $script:liveSummaryStatus = 'crashed'
        $script:liveSummaryNote = "listing open PRs failed: $($_.Exception.Message)"
        Write-LiveSyncSummary
        exit 1
    }

    # Keep the complete open-PR list for mode-specific filtering. Prefix-only does not
    # build a PR sync tree, but branches involved in any open PR must still be excluded.
    $allOpenPrs = @($prs)

    # Prefix-only must know about every open PR, including PRs whose head comes
    # from a fork. If a same-named local branch exists, it must not be processed
    # as a standalone prefix branch while an open PR uses that branch name.
    $allOpenPrHeads = @(
        $allOpenPrs |
            ForEach-Object { [string]$_.HeadRefName } |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
    )
    $allOpenPrBases = @(
        $allOpenPrs |
            ForEach-Object { [string]$_.BaseRefName } |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
    )
    $allOpenPrLinkedBranches = @(
        @($allOpenPrHeads) + @($allOpenPrBases)
    ) | Where-Object { [string]$_ -ne $script:mainBranch } | Select-Object -Unique

    Write-Host "cascade-merge:open-pr-count=$($allOpenPrs.Count)"
    if ($allOpenPrs.Count -gt 0) {
        $openPrDescriptions = @($allOpenPrs | ForEach-Object {
            "#$($_.Number) $($_.HeadRefName) -> $($_.BaseRefName)"
        })
        Write-Host ("cascade-merge:open-pr-branches=" + ($openPrDescriptions -join '; '))
    }

    $prChildren    = @{}   # parent -> @{ Branch; Number }
    $releasePrs    = @()   # PR heads targeting mainBranch
    $forkBranches  = @()

    if ($mode -ne 'prefix-only') {
        foreach ($pr in $allOpenPrs) {
            $head = [string]$pr.headRefName
            $base = [string]$pr.baseRefName
            $prNum = [int]$pr.number
            if (-not $head) {
                continue
            }
            # Skip excluded PRs
            if (Test-PRExcluded -PrNumber $prNum) {
                Write-Log -Label 'pr-excluded' -Object @{ number = $prNum; head = $head; base = $base }
                if (-not [string]::IsNullOrWhiteSpace($head)) {
                    $reason = "excluded by config excludePRs (PR #$prNum)"
                    $sourceForReport = if (-not [string]::IsNullOrWhiteSpace($base)) { $base } else { 'config' }
                    [void]$script:state.skipped.Add($head)
                    Add-BranchResult -Branch $head -Source $sourceForReport -Action 'excluded' -Reason $reason
                }
                continue
            }
            # Skip excluded branches
            if (Test-BranchExcluded -BranchName $head) {
                $reason = Get-BranchExcludeReason -BranchName $head
                if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'excluded by config' }
                Write-Log -Label 'branch-excluded-in-pr' -Object @{ branch = $head; pr = $prNum; reason = $reason }
                $sourceForReport = if (-not [string]::IsNullOrWhiteSpace($base)) { $base } else { 'config' }
                [void]$script:state.skipped.Add($head)
                Add-BranchResult -Branch $head -Source $sourceForReport -Action 'excluded' -Reason $reason
                continue
            }
            if ($pr.isCrossRepository) {
                [void]$forkBranches.Add("$head -> $base")
                continue
            }
            $authorLogin = [string]$pr.AuthorLogin
            if ($base -eq $script:mainBranch) {
                $releasePrs += @{ Branch = $head; Number = $prNum; AuthorLogin = $authorLogin; CreatedAt = $pr.createdAt }
            }
            elseif ($head -ne $base) {
                if (-not $prChildren.ContainsKey($base)) { $prChildren[$base] = @() }
                $prChildren[$base] += @{ Branch = $head; Number = $prNum; AuthorLogin = $authorLogin; CreatedAt = $pr.createdAt }
            }
        }
    }

    Write-Step "Discover branches"
    if ($offline) {
        # Offline: list remote branches from git instead of the GitHub API. No branch
        # names are supplied by the test - discovery works purely from what the remote has.
        $allBranches = @()
        if (($mode -eq 'prefix-only' -or $mode -eq 'both') -or @($script:targets).Count -eq 0) {
            $offlineWorkDir = Initialize-Workspace
            $refLines = @(Invoke-Git -ArgList @('for-each-ref', '--format=%(refname:short)', 'refs/remotes/origin') -Dir $offlineWorkDir -MustSucceed $false)
            $allBranches = @($refLines | ForEach-Object { ([string]$_).Trim() -replace '^origin/', '' } | Where-Object { $_ -and $_ -ne 'HEAD' } | Select-Object -Unique)
        }
    }
    else { $branchItems = Get-AllPages -Path 'branches'; $allBranches = @($branchItems | ForEach-Object { $_.name }) }

    $prBasedReleases = @()
    $prefixBasedReleases = @()
    $allPrefixMatches = @()

    # Discover every branch matching the configured prefix. This raw list is used for
    # ancestry checks; it is not automatically the final set of standalone prefix branches.
    if ($mode -eq 'prefix-only' -or $mode -eq 'both') {
        $prefixCandidates = @($allBranches | Where-Object {
            (Test-ReleasePrefix -Name $_) -and
            (-not (Test-SkipPrefix -Name $_))
        })
        $excludedPrefixMatches = @($prefixCandidates | Where-Object { Test-BranchExcluded -BranchName $_ })
        foreach ($excludedBranch in $excludedPrefixMatches) {
            $reason = Get-BranchExcludeReason -BranchName $excludedBranch
            if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'excluded by config' }
            [void]$script:state.skipped.Add([string]$excludedBranch)
            Add-BranchResult -Branch ([string]$excludedBranch) -Source 'config' -Action 'excluded' -Reason $reason
        }
        $allPrefixMatches = @($prefixCandidates | Where-Object { -not (Test-BranchExcluded -BranchName $_) })
        Write-Host "cascade-merge:prefix-discovery=$($allPrefixMatches.Count) branches match prefix '$($script:releasePrefix)'"
    }

    # In prefix-only mode, only branches matching releasePrefix that are attached to
    # mainBranch as child/grandchild in git ancestry are considered.
    if ($mode -eq 'prefix-only') {
        # Honor excludePRs in prefix-only mode too: if an open PR number is excluded,
        # remove that PR head branch from prefix candidates before ancestry filtering.
        if ($script:excludePRs.Count -gt 0 -and $allOpenPrs.Count -gt 0) {
            $excludedPrPairs = @(
                $allOpenPrs |
                    Where-Object { Test-PRExcluded -PrNumber ([int]$_.Number) } |
                    ForEach-Object {
                        [pscustomobject]@{
                            Number = [int]$_.Number
                            Head   = [string]$_.HeadRefName
                            Base   = [string]$_.BaseRefName
                        }
                    } |
                    Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.Head) }
            )
            if ($excludedPrPairs.Count -gt 0) {
                foreach ($excludedPr in $excludedPrPairs) {
                    $excludedHead = [string]$excludedPr.Head
                    if ($allPrefixMatches -notcontains $excludedHead) { continue }
                    $reason = "excluded by config excludePRs (PR #$([int]$excludedPr.Number))"
                    $sourceForReport = if (-not [string]::IsNullOrWhiteSpace([string]$excludedPr.Base)) { [string]$excludedPr.Base } else { 'config' }
                    Write-Host "cascade-merge:prefix-only-skipped=$excludedHead; reason=$reason"
                    Write-Log -Label 'prefix-only-skip-excluded-pr' -Object @{ branch = $excludedHead; base = [string]$excludedPr.Base; number = [int]$excludedPr.Number; reason = $reason }
                    [void]$script:state.skipped.Add($excludedHead)
                    Add-BranchResult -Branch $excludedHead -Source $sourceForReport -Action 'excluded' -Reason $reason
                }
                $excludedPrHeads = @($excludedPrPairs | ForEach-Object { [string]$_.Head } | Select-Object -Unique)
                $allPrefixMatches = @($allPrefixMatches | Where-Object { $_ -notin $excludedPrHeads })
            }
        }

        $lineageInput = @(
            @($allPrefixMatches) + @($script:mainBranch)
        ) | Select-Object -Unique
        $lineageMap = @{}
        if (@($lineageInput).Count -gt 1) {
            $lineageMap = Get-AncestryChildMap -Branches $lineageInput
        }

        $mainChildren = @()
        if ($lineageMap.ContainsKey($script:mainBranch)) {
            $mainChildren = @($lineageMap[$script:mainBranch] | ForEach-Object { [string]$_ } | Select-Object -Unique)
        }

        $mainGrandChildren = @()
        foreach ($parent in $mainChildren) {
            if (-not $lineageMap.ContainsKey($parent)) { continue }
            $mainGrandChildren += @($lineageMap[$parent] | ForEach-Object { [string]$_ })
        }
        $mainGrandChildren = @($mainGrandChildren | Select-Object -Unique)

        $eligiblePrefixBranches = @(
            @($mainChildren) + @($mainGrandChildren)
        ) | Select-Object -Unique
        $eligibleLookup = @{}
        foreach ($name in $eligiblePrefixBranches) { $eligibleLookup[[string]$name] = $true }

        # If nearest-parent inference is ambiguous (for example several branches share
        # the same tip as main), still accept branches that are in main's ancestry.
        $lineageWorkDir = $script:syncRepoDir
        if ([string]::IsNullOrWhiteSpace($lineageWorkDir)) {
            try { $lineageWorkDir = Initialize-Workspace } catch { $lineageWorkDir = $null }
        }
        if (-not [string]::IsNullOrWhiteSpace($lineageWorkDir)) {
            foreach ($branch in $allPrefixMatches) {
                $branchName = [string]$branch
                if ($eligibleLookup.ContainsKey($branchName)) { continue }
                if ($branchName -eq $script:mainBranch) { continue }
                if (Test-IsAncestor -Dir $lineageWorkDir -Ancestor $script:mainBranch -Descendant $branchName) {
                    $eligibleLookup[$branchName] = $true
                    Write-Log -Label 'prefix-only-main-lineage-fallback' -Object @{ branch = $branchName; reason = "main is ancestor (nearest-parent inference ambiguous)" }
                }
            }
        }

        foreach ($branch in $allPrefixMatches) {
            $branchName = [string]$branch
            if ($eligibleLookup.ContainsKey($branchName)) { continue }
            $reason = "not a child or grandchild of '$($script:mainBranch)' in git ancestry"
            Write-Host "cascade-merge:prefix-only-skipped=$branchName; reason=$reason"
            Write-Log -Label 'prefix-only-skip-main-lineage' -Object @{ branch = $branchName; reason = $reason }
            [void]$script:state.skipped.Add($branchName)
            Add-BranchResult -Branch $branchName -Source 'prefix' -Action 'skip' -Reason $reason
        }

        $prefixBasedReleases = @($allPrefixMatches | Where-Object {
            $eligibleLookup.ContainsKey([string]$_)
        })
        Write-Host "cascade-merge:prefix-only-eligible=$($prefixBasedReleases.Count) child/grandchild branch(es)"
    }
    elseif ($mode -eq 'both') {
        # PR-related branches are handled by PR discovery. Do not re-add any branch
        # participating in an open PR as a standalone prefix candidate—even when its PR
        # is excluded or filtered from the current PR tree. This prevents bypassing PR logic.
        $prefixBasedReleases = @($allPrefixMatches | Where-Object { $_ -notin $allOpenPrLinkedBranches })
        $prLinkedPrefixCount = @($allPrefixMatches).Count - @($prefixBasedReleases).Count
        Write-Host "cascade-merge:prefix-without-pr=$($prefixBasedReleases.Count); prefix-linked-to-open-pr=$prLinkedPrefixCount"
    }

    if ($mode -eq 'pr-only' -or $mode -eq 'both') {
        # A PR-related tree can start from either a branch with an open PR into mainBranch,
        # or a branch targeted by an open child PR. The latter may not have its own PR to
        # mainBranch, but it is still a parent branch in an active PR tree.
        $candidateParents = @(
            @($releasePrs | ForEach-Object { [string]$_.Branch }) +
            @($prChildren.Keys | ForEach-Object { [string]$_ })
        ) | Select-Object -Unique

        $prBasedReleases = @($allBranches | Where-Object {
            ($_ -in $candidateParents) -and
            ($_ -ne $script:mainBranch) -and
            (-not (Test-SkipPrefix -Name $_)) -and
            (-not (Test-BranchExcluded -BranchName $_))
        })

        # A candidate without its own open PR is only here because an open child PR targets it.
        # If that branch's own PR was closed or merged, it is finished work: do not sync it, nor
        # the PR tree under it. A branch that never had a PR (a plain parent branch) is kept.
        if (-not $offline) {
            $openSameRepoHeads = @($allOpenPrs | Where-Object { -not $_.IsCrossRepository } | ForEach-Object { [string]$_.HeadRefName })
            $keptPrReleases = @()
            foreach ($cand in @($prBasedReleases)) {
                $candName = [string]$cand
                if ($candName -in $openSameRepoHeads) { $keptPrReleases += $candName; continue }
                $reason = $null
                try {
                    $closedPrs = @(Get-ClosedPrsForHead -Branch $candName)
                    if ($closedPrs.Count -gt 0) {
                        $last = $closedPrs | Sort-Object { $_.Number } -Descending | Select-Object -First 1
                        $how = if ($last.Merged) { 'merged' } else { 'closed' }
                        $reason = "its PR #$($last.Number) into '$($last.BaseRefName)' is $how (no open PR for this branch)"
                    }
                }
                catch {
                    $reason = "could not check whether its PR is closed ($($_.Exception.Message)); skipped to be safe"
                }
                if (-not $reason) { $keptPrReleases += $candName; continue }

                Write-Host "cascade-merge:closed-pr-skipped=$candName; reason=$reason"
                Write-Log -Label 'closed-pr-skip' -Object @{ branch = $candName; reason = $reason }
                [void]$script:state.skipped.Add($candName)
                Add-BranchResult -Branch $candName -Source $script:mainBranch -Action 'skip' -Reason $reason
                $stack = New-Object System.Collections.Stack
                foreach ($c in @(New-BranchTreeChildren -Parent $candName -ChildrenByParent $prChildren)) { $stack.Push($c) }
                while ($stack.Count -gt 0) {
                    $c = $stack.Pop()
                    $childReason = "parent branch '$candName' was skipped: $reason"
                    Write-Host "cascade-merge:closed-pr-skipped=$($c.Branch); reason=$childReason"
                    [void]$script:state.skipped.Add([string]$c.Branch)
                    Add-BranchResult -Branch ([string]$c.Branch) -Source $candName -Action 'skip' -Reason $childReason
                    foreach ($g in @($c.Children)) { $stack.Push($g) }
                }
            }
            $prBasedReleases = @($keptPrReleases)
        }
        Write-Host "cascade-merge:pr-discovery=$($prBasedReleases.Count) PR-related parent candidate(s)"
    }

    # Combine PR-related roots and standalone prefix roots, removing duplicates.
    $releases = @(($prBasedReleases + $prefixBasedReleases) | Select-Object -Unique)
    $childBranches = @($prChildren.Values | ForEach-Object { $_ } | ForEach-Object { [string]$_.Branch } | Select-Object -Unique)
    $releases = @($releases | Where-Object { $_ -ne $script:mainBranch -and $_ -notin $childBranches } | Sort-Object)

    # Infer git-ancestry relationships for prefix branches. In both mode the ancestry check
    # uses all matching prefix branches so a no-PR child can remain under its PR-related
    # parent. However, an explicit PR relationship always wins over inferred ancestry.
    if (($mode -eq 'prefix-only' -or $mode -eq 'both') -and @($prefixBasedReleases).Count -gt 0) {
        if ($mode -eq 'both') {
            $ancestryInput = $allPrefixMatches
        }
        else {
            $ancestryInput = $prefixBasedReleases
        }
        $ancestryChildren = @{}
        if (@($ancestryInput).Count -gt 1) {
            $ancestryChildren = Get-AncestryChildMap -Branches $ancestryInput
        }

        $ancestryChildNames = @()
        foreach ($parent in $ancestryChildren.Keys) {
            foreach ($child in @($ancestryChildren[$parent])) {
                $childName = [string]$child
                if ($mode -eq 'both' -and $childName -in $allOpenPrLinkedBranches) {
                    continue
                }
                if (-not $prChildren.ContainsKey([string]$parent)) { $prChildren[[string]$parent] = @() }
                $already = @($prChildren[[string]$parent] | Where-Object { [string]$_.Branch -eq $childName })
                if ($already.Count -eq 0) {
                    $prChildren[[string]$parent] += @{ Branch = $childName; Number = 0; AuthorLogin = ''; CreatedAt = '' }
                    $ancestryChildNames += $childName
                }
            }
        }
        $ancestryChildNames = @($ancestryChildNames | Select-Object -Unique)
        $releases = @($releases | Where-Object { $ancestryChildNames -notcontains [string]$_ })
        Write-Host "cascade-merge:ancestry-discovery=$($ancestryChildren.Count) parent(s) checked from git history"
    }

    Write-Host 'cascade-merge:discovery=logging'
    Write-Log -Label 'discovery' -Object @{
        releases         = @($releases | ForEach-Object { "$_" })
        prChildren       = @($prChildren.Keys | ForEach-Object { "$_" })
        releaseToMain    = @($releasePrs | ForEach-Object { [string]$_.Branch })
        forkBranches     = @($forkBranches | ForEach-Object { "$_" })
        excluded         = @($exclude | ForEach-Object { "$_" })
    }

    # --- build the update plan -------------------------------------------

    $plan = @()
    foreach ($rel in $releases) {
        $children = @(New-BranchTreeChildren -Parent $rel -ChildrenByParent $prChildren)
        $relPr = @($releasePrs | Where-Object { $_.Branch -eq $rel }) | Select-Object -First 1
        $hasRelPr = $null -ne $relPr
        # A branch found by prefix (or listed explicitly) is in progress by definition:
        # it does not need an open PR or any child to be synced. The PR/child test only
        # filters PR-graph candidates, which is how this condition started out.
        $isPrefixRelease = ($mode -eq 'prefix-only' -or $mode -eq 'both') -and (Test-ReleasePrefix -Name $rel)
        if (($children.Count -gt 0) -or $hasRelPr -or $isPrefixRelease) {
            $ts = @()
            if ($relPr -and $relPr.CreatedAt -and $mode -ne 'prefix-only') { $ts += [datetime]$relPr.CreatedAt }
            foreach ($c in @($children)) {
                if ($c.CreatedAt -and $mode -ne 'prefix-only') { $ts += [datetime]$c.CreatedAt }
            }
            $created = if ($ts.Count -gt 0) { ($ts | Measure-Object -Minimum).Minimum } else { [datetime]::MinValue }
            $planPrNum = 0
            if ($mode -ne 'prefix-only' -and $relPr) { $planPrNum = [int]$relPr.Number }
            $plan += @{
                Release     = $rel
                PrNumber    = $planPrNum
                AuthorLogin = $(if ($relPr) { [string]$relPr.AuthorLogin } else { '' })
                CreatedAt   = $created
                Children    = $children
            }
        }
    }

    $plan = @($plan | Sort-Object { $_.CreatedAt })

    # --- manual targets override (testing / no-PR environments) ---------------
    # Manual targets remain supported for pr-only/both test runs. Prefix-only must
    # use automatic discovery so a stale targets list cannot bypass prefix/main-lineage discovery.

    if ($mode -eq 'prefix-only' -and @($script:targets).Count -gt 0) {
        Write-Host "::warning::syncMode=prefix-only ignores config targets and uses prefix + main-lineage discovery instead."
    }

    if (@($script:targets).Count -gt 0 -and $mode -ne 'prefix-only') {
        $flatNames = @(@($script:targets) | Where-Object { $_ -is [string] })
        if ($flatNames.Count -gt 0) {
            Write-Host "cascade-merge:targets=flat-list (relationships inferred from git history; real PR discovery ignored)"
            $workDir = Initialize-Workspace
            $inferred = @(Resolve-FlatTargetPlan -Names $flatNames -WorkDir $workDir)
            Write-Log -Label 'flat-inferred-plan' -Object @{
                targets = @($inferred | ForEach-Object {
                        @{
                            release  = $_.Release
                            children = @($_.Children | ForEach-Object { @{ branch = $_.Branch; number = $_.Number } })
                        }
                    })
            }
            $plan = @($inferred)
        }
        else {
            Write-Host "cascade-merge:targets=using-config-targets (real PR discovery ignored)"
            $plan = @()
            $targetMap = @{}
            foreach ($t in @($script:targets)) {
                $relName = [string]$t.release
                $children = @()
                foreach ($cn in @($t.children)) {
                    $children += @{ Branch = [string]$cn; Number = 0; AuthorLogin = ''; CreatedAt = ''; Children = @() }
                }
                $targetMap[$relName] = $children
            }
            $childBranches = @($targetMap.Values | ForEach-Object { $_ } | ForEach-Object { $_.Branch } | Select-Object -Unique)
            foreach ($relName in @($targetMap.Keys | Where-Object { $_ -notin $childBranches })) {
                $plan += @{
                    Release     = $relName
                    PrNumber    = 0
                    AuthorLogin = ''
                    CreatedAt   = [datetime]::MinValue
                    Children    = @(New-BranchTreeChildren -Parent $relName -ChildrenByParent $targetMap)
                }
            }
            $plan = @($plan | Sort-Object { $_.CreatedAt })
            Write-Log -Label 'target-plan' -Object @{
                targets = @($plan | ForEach-Object {
                        @{
                            release  = $_.Release
                            children = @($_.Children | ForEach-Object { @{ branch = $_.Branch; number = $_.Number } })
                        }
                    })
            }
        }
    }

    if ($maxReleases -gt 0 -and $plan.Count -gt $maxReleases) {
        Write-Log -Label 'max-releases' -Object @{ limit = $maxReleases; found = $plan.Count }
        $plan = @($plan | Select-Object -First $maxReleases)
    }

    if ($plan.Count -eq 0) {
        Write-Host "cascade-merge:no-in-progress-releases"
        $script:liveSummaryStatus = 'complete'
        $script:liveSummaryNote = "no in-progress $($script:releasePrefix)s; nothing to sync."
        $summaryMarkdown = Get-SyncSummaryMarkdown
        Write-LiveSyncSummary
        try {
            Update-StepReport
        }
        catch {
            Write-Host "::warning::could not update tracked report: $($_.Exception.Message)"
        }
        try {
            Add-RunHistory -Status 'nothing-to-merge'
        }
        catch {
            Write-Host "::warning::could not update run history: $($_.Exception.Message)"
        }
        Write-Host "cascade-merge:complete"
        Restore-LocalWorkspace
        exit 0
    }

    foreach ($rel in $plan) {
        if ($rel.Release -and -not [string]::IsNullOrWhiteSpace([string]$rel.AuthorLogin)) {
            $script:branchAuthors[[string]$rel.Release] = [string]$rel.AuthorLogin
        }
        if ($mode -eq 'prefix-only') {
            $rel.PrNumber = 0
            if ($rel.Children) {
                for ($ci = 0; $ci -lt $rel.Children.Count; $ci++) {
                    $rel.Children[$ci].Number = 0
                }
            }
        }
        Set-BranchTreeMetadata -Children @($rel.Children) -Parent $rel.Release -ChildrenByParent $prChildren
    }

    if ($mode -eq 'prefix-only') {
        foreach ($p in $plan) {
            $p.PrNumber = 0
            if ($p.Children) {
                foreach ($c in $p.Children) { $c.Number = 0 }
            }
        }
    }
    Write-Log -Label 'plan' -Object @{
        releases = @($plan | ForEach-Object {
                @{
                    release  = $_.Release
                    children = @($_.Children | ForEach-Object {
                            @{ branch = $_.Branch; number = $_.Number; detached = [bool]$_.Detached }
                        })
                }
            })
    }

    # --- resume decision: fresh run or continue an interrupted one -----------------

    Initialize-RunState
    Restore-LiveSummaryStateFromRunState
    $script:liveSummaryStatus = 'in-progress'
    Write-LiveSyncSummary

    # --- show the plan (never waits for input) --------------------------------

    Write-Step "Plan"
    $planLines = New-Object System.Collections.Generic.List[string]
    $planLines.Add('CASCADE MERGE PLAN')
    $planLines.Add('')
    $planLines.Add("Source: $($script:mainBranch) (latest code)")
    $planLines.Add('')
    $planLines.Add('Branches to update, in this order:')
    $relNo = 0
    foreach ($rel in $plan) {
        $relNo++
        $planLines.Add('')
        $planLines.Add(("{0}. {1}" -f $relNo, $rel.Release))
        $planLines.Add(("     merge {0} into it, run tests, push if the tests pass" -f $script:mainBranch))
        $children = @($rel.Children)
        if ($children.Count -gt 0) {
            $planLines.Add('     then sync each descendant from its direct parent, level by level:')
            Add-PlanChildLines -Lines $planLines -Children $children
        }
    }
    $planLines.Add('')
    $planLines.Add('What to expect:')
    $planLines.Add('  - Your branch and files are not touched. You can stop the run at any time.')
    $planLines.Add('  - A branch is pushed only if its tests pass.')
    $planLines.Add("  - $($script:mainBranch) itself is never changed.")
    $planLines.Add('  - Each branch takes about as long as one test run.')

    Write-Host ''
    foreach ($line in $planLines) { Write-Host "  $line" }
    Write-Host ''

    # --- workspace -----------------------------------------------------------

    $workDir = Initialize-Workspace

    # Drop checkpoint refs / worktrees that belong to other (discarded) runs.
    Remove-StaleCheckpoints -RepoDir $workDir

    if ([string]::IsNullOrWhiteSpace($script:mainSha)) {
        $script:mainSha = ((Invoke-Git -ArgList @('rev-parse', "origin/$script:mainBranch") -Dir $workDir) | Select-Object -First 1).Trim()
    }

    $releaseNodes = @()
    foreach ($rel in $plan) {
        $releaseNodes += @{
            Kind        = 'release'
            Branch      = $rel.Release
            Source      = $script:mainBranch
            Number      = $rel.PrNumber
            AuthorLogin = [string]$rel.AuthorLogin
            Release     = $rel.Release
        }
    }
    Write-Step "Parallel sync $($releaseNodes.Count) $($script:releasePrefix) branch(es)"
    $relOk = Invoke-SyncNodeWave -Nodes $releaseNodes -RepoDir $workDir
    if ($relOk -isnot [System.Collections.IDictionary]) { $relOk = @{} }

    $frontier = @()
    foreach ($rel in $plan) {
        if ($relOk -is [System.Collections.IDictionary] -and $relOk.Contains($rel.Release) -and [bool]$relOk[$rel.Release]) {
            foreach ($entry in @($rel.Children)) {
                $frontier += @{ Entry = $entry; Parent = $rel.Release }
            }
        }
        else {
            foreach ($entry in @($rel.Children)) {
                $frontier += @{ Entry = $entry; Parent = $rel.Release; Blocked = $true }
            }
        }
    }
    while ($frontier.Count -gt 0) {
        $childNodes = @()
        $blocked = @()
        foreach ($item in $frontier) {
            $entry = $item.Entry
            if ($item.Blocked) {
                $blocked += @{ Entry = $entry; Parent = $item.Parent; Reason = "parent $($item.Parent) was not updated, so child left unchanged" }
                continue
            }
            if ($entry.Detached) {
                $blocked += @{ Entry = $entry; Parent = $item.Parent; Reason = 'branch has open PRs into two different parent branches'; Action = 'detached' }
                continue
            }
            if ($entry.Branch -eq $script:mainBranch) {
                $blocked += @{ Entry = $entry; Parent = $item.Parent; Reason = "child branch cannot be $($script:mainBranch)" }
                continue
            }
            $childNodes += @{
                Kind        = 'child'
                Branch      = $entry.Branch
                Source      = $item.Parent
                Number      = $entry.Number
                AuthorLogin = [string]$entry.AuthorLogin
            }
        }
        foreach ($item in $blocked) {
            $entry = $item.Entry
            $action = if ($item.Action) { $item.Action } else { 'skip' }
            Write-Log -Label 'skip-child' -Object @{ branch = $entry.Branch; source = $item.Parent; reason = $item.Reason }
            [void]$script:state.skippedChildren.Add($entry.Branch)
            Add-BranchResult -Branch $entry.Branch -Source $item.Parent -Action $action -Reason $item.Reason
        }
        $childOk = @{}
        if ($childNodes.Count -gt 0) {
            Invoke-GitFetch -Dir $workDir
            Write-Step "Parallel sync $($childNodes.Count) child branch(es)"
            $childOk = Invoke-SyncNodeWave -Nodes $childNodes -RepoDir $workDir
            if ($childOk -isnot [System.Collections.IDictionary]) { $childOk = @{} }
        }
        $next = @()
        foreach ($item in $frontier) {
            $entry = $item.Entry
            if ($item.Blocked -or $entry.Detached -or $entry.Branch -eq $script:mainBranch) {
                foreach ($descendant in @($entry.Children)) {
                    $next += @{ Entry = $descendant; Parent = $entry.Branch; Blocked = $true }
                }
                continue
            }
            $ok = $childOk.Contains($entry.Branch) -and [bool]$childOk[$entry.Branch]
            foreach ($descendant in @($entry.Children)) {
                $next += @{ Entry = $descendant; Parent = $entry.Branch; Blocked = (-not $ok) }
            }
        }
        $frontier = $next
    }

    Invoke-Git -ArgList @('worktree', 'prune') -Dir $workDir -MustSucceed $false
    Write-Host "cascade-merge:workspace=kept for next run ($workDir)"

    Rebuild-OutcomeBucketsFromResults

    $hasFailures = @($script:state.conflicts).Count -gt 0 -or
        @($script:state.testFails).Count -gt 0 -or
        @($script:state.errors).Count -gt 0 -or
        @($script:state.pushFails).Count -gt 0

    # --- summary --------------------------------------------------------------

    $script:liveSummaryStatus = 'complete'
    $summaryMarkdown = Get-SyncSummaryMarkdown
    Write-LiveSyncSummary

    if ($script:stepSummary) {
        $summaryMarkdown | Set-Content -LiteralPath $script:stepSummary -Encoding utf8
    }

    try {
        Update-StepReport
    }
    catch {
        [void]$script:state.reportUpdateFails.Add('report-issue')
        Write-Host "::warning::could not update tracked report: $($_.Exception.Message)"
    }

    # Mail the run summary (and its report) to the developers involved. Best-effort: a send
    # failure is a warning and never changes a branch result.
    try {
        Send-SummaryEmail -ReportPath $script:lastReportPath
    }
    catch {
        Write-Host "::warning::could not send summary email: $($_.Exception.Message)"
        Write-Log -Label 'email-failed' -Object @{ kind = 'summary'; error = $_.Exception.Message }
    }

    try {
        Add-RunHistory -Status $(if ($hasFailures) { 'failed' } else { 'complete' })
    }
    catch {
        Write-Host "::warning::could not update run history: $($_.Exception.Message)"
    }

    # Every branch has now been handled (pushed, skipped or failed): nothing is left to resume.
    # A timed-out run keeps its state so the next attempt (supervisor retry or scheduled task) picks it up.
    if ($script:runHadTimeout) {
        Write-Host '::warning::a test or merge timed out; progress was saved. Run "cascade-merge" again when ready to try again.'
    }
    else {
        Complete-RunState -RepoDir $workDir
    }

    Write-Host ""
    Write-Host '=== cascade-merge summary ==='
    Write-Host '--- branch results (oldest PR first) ---'
    foreach ($r in $script:state.results) {
        $lbl = switch ($r.action) {
            'updated'            { 'PUSHED     ' }
            'conflict'           { 'CONFLICT   ' }
            'test-failed'        { 'TEST FAIL  ' }
            'push-failed'        { 'PUSH FAIL  ' }
            'error'              { 'ERROR      ' }
            'excluded'           { 'EXCLUDED   ' }
            'up-to-date'         { 'UP TO DATE ' }
            'detached'           { 'SKIPPED    ' }
            default              { 'SKIPPED    ' }
        }
        $why = if ($r.reason) { "  ($($r.reason))" } else { '' }
        Write-Host ("{0} {1} -> {2}{3}" -f $lbl, $r.source, $r.branch, $why)
    }
    Write-Host ''
    Write-Host ('merged/pushed:    {0}' -f (@($script:state.updated) -join ', '))
    Write-Host ('skipped:          {0}' -f (@($script:state.skipped) -join ', '))
    Write-Host ('skipped children: {0}' -f (@($script:state.skippedChildren) -join ', '))
    Write-Host ('conflicts:        {0}' -f (@($script:state.conflicts) -join ', '))
    if ($script:abortSync) {
        Write-Host 'aborted:           user stopped the sync after a merge conflict'
    }
    Write-Host ('tests failed:     {0}' -f (@($script:state.testFails) -join ', '))
    Write-Host ('push failed:      {0}' -f (@($script:state.pushFails) -join ', '))
    Write-Host ('unexpected errors: {0}' -f (@($script:state.errors) -join ', '))
    Write-Host ('report updates failed: {0}' -f (@($script:state.reportUpdateFails) -join ', '))

    # --- failure details on the console --------------------------------------

    if (@($script:state.conflictDetails).Count -gt 0) {
        Write-Host ''
        Write-Host '=== CONFLICTS (details) ==='
        foreach ($c in $script:state.conflictDetails) {
            Write-Host ("  {0} -> {1}" -f $c.source, $c.branch)
            if (@($c.files).Count -gt 0) {
                foreach ($f in $c.files) { Write-Host ("    conflict file: {0}" -f $f) }
            }
        }
    }
    if (@($script:state.testFailDetails).Count -gt 0) {
        Write-Host ''
        Write-Host '=== TESTS FAILED (details) ==='
        foreach ($t in $script:state.testFailDetails) {
            Write-Host ("  {0} -> {1}" -f $t.source, $t.branch)
            foreach ($line in @($t.output)) { Write-Host ("    {0}" -f $line) }
        }
    }
    if (@($script:state.errorDetails).Count -gt 0) {
        Write-Host ''
        Write-Host '=== UNEXPECTED ERRORS (details) ==='
        foreach ($e in $script:state.errorDetails) {
            Write-Host ("  {0} -> {1}" -f $e.source, $e.branch)
            Write-Host ("    {0}" -f $e.message)
        }
    }
    if (@($script:state.pushFailDetails).Count -gt 0) {
        Write-Host ''
        Write-Host '=== PUSH FAILED (details) ==='
        foreach ($p in $script:state.pushFailDetails) {
            Write-Host ("  {0} -> {1}" -f $p.source, $p.branch)
            foreach ($line in @($p.output)) { Write-Host ("    {0}" -f $line) }
        }
    }

    Write-Log -Label 'summary' -Object @{
        updated     = @($script:state.updated)
        skipped     = @($script:state.skipped)
        conflicts   = @($script:state.conflicts)
        conflictDetails = @($script:state.conflictDetails)
        testFails   = @($script:state.testFails)
        testFailDetails = @($script:state.testFailDetails)
        pushFails   = @($script:state.pushFails)
        errors      = @($script:state.errors)
        errorDetails = @($script:state.errorDetails)
        pushFailDetails = @($script:state.pushFailDetails)
    }

    if ($hasFailures) {
        if ($script:abortSync) {
            Write-Host '::error::cascade-merge aborted by user after a merge conflict'
        }
        else {
            Write-Host '::error::cascade-merge finished with conflicts or failures; not promoting any failed branch'
        }
    }

    Write-Host "cascade-merge:complete"
    Restore-LocalWorkspace
    if ($script:runHadTimeout) {
        exit 3
    }
    if ($hasFailures) {
        exit $script:FailedExit
    }
    exit 0
}
catch {
    Write-Host "::error::cascade-merge crashed: $($_.Exception.Message)"
    Write-Host "cascade-merge:fatal=1"
    $script:liveSummaryStatus = 'crashed'
    $script:liveSummaryNote = $_.Exception.Message
    $summaryMarkdown = Get-SyncSummaryMarkdown
    Write-LiveSyncSummary
    Restore-LocalWorkspace
    if ($script:stepSummary) {
        Add-Content -LiteralPath $script:stepSummary -Value $summaryMarkdown -Encoding utf8
    }
    if ($script:reportEnabled) {
        try {
            Update-StepReport
        }
        catch {
            Write-Host "::warning::could not write crash report: $($_.Exception.Message)"
        }
    }
    # Tell the developers involved that the run crashed. Best-effort only.
    try {
        Send-SummaryEmail -ReportPath $script:lastReportPath
    }
    catch {
        Write-Host "::warning::could not send crash summary email: $($_.Exception.Message)"
    }
    try {
        Add-RunHistory -Status 'crashed'
    }
    catch {
        Write-Host "::warning::could not update run history: $($_.Exception.Message)"
    }
    exit 1
}
finally {
    # Runs on Ctrl+C / pipeline stop as well as normal exit. On a normal or crash exit
    # Restore-LocalWorkspace has already run and removed the recovery marker, so this does
    # nothing. If the marker is still there, the run was interrupted: put the person's
    # branch and stashed changes back now. (A hard kill cannot run this block; the marker
    # is then picked up by Restore-FromPreviousRun at the start of the next run.)
    # Only the process that owns the run lock may touch the recovery marker / workspace: if this
    # process was refused because another run is active, it must leave that run's files alone.
    try {
        foreach ($jestPid in @($script:parallelJestPids)) {
            try { Stop-ProcessTree -ProcId ([int]$jestPid) } catch { }
        }
        if ($script:parallelJestPids) { $script:parallelJestPids.Clear() }
        if ($script:lockHeld) {
            $recoveryPath = Get-RecoveryFilePath
            if ($recoveryPath -and (Test-Path -LiteralPath $recoveryPath)) {
                Write-Host 'cascade-merge: interrupted - restoring your workspace'
                if ($script:liveSummaryStatus -eq 'in-progress') {
                    $script:liveSummaryStatus = 'crashed'
                    $script:liveSummaryNote = 'run was interrupted before it finished'
                    Write-LiveSyncSummary
                }
                Restore-LocalWorkspace
                if ($null -ne $script:runState) {
                    Write-Host 'cascade-merge: progress was saved; run again to resume where it stopped (use -Fresh to start over)'
                }
            }
            Exit-RunLock
        }
    }
    catch {
        Write-Host "::warning::cleanup after interruption failed: $($_.Exception.Message)"
    }
}
