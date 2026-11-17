<#
.SYNOPSIS
  Runs the cascade-merge conflict resolver against each Git conflict type.

  For every scenario a throwaway repo is built with a common base, a change on
  'main' (the incoming source) and a change on 'Release-A' (the branch being
  synced). 'main' is merged into 'Release-A' exactly the way cascade-merge does it,
  and then the real Resolve-MergeConflictForNode from cascade-merge.ps1 is run.

  The report shows what Git flagged, what cascade-merge did, and what ended up in
  the merge commit (whose change survived, and whether conflict markers leaked).

  Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File run-conflict-type-tests.ps1
#>
$ErrorActionPreference = 'Stop'

$syncScript = Join-Path $PSScriptRoot '..\scripts\cascade-merge.ps1'
$needed = @(
    'Write-Log', 'Invoke-Git', 'Get-GitPathLines', 'Get-UnmergedPaths', 'Get-StagedMergePaths',
    'Undo-InProgressMerge', 'Read-WorktreeText', 'Convert-ConflictText', 'Write-WorktreeText',
    'Get-WorktreePath', 'Get-GitStageBlob', 'Test-ResolveFileByGitDiff', 'Export-GitStageFile',
    'Test-ResolveFileByGitMergeFile', 'Resolve-UnmergedFiles', 'Complete-MergeCommit',
    'Resolve-MergeConflictForNode', 'Resolve-CascadeMergeFilePath', 'Get-ConflictLogPath',
    'Write-ConflictLog', 'Get-ConflictStatusCodes', 'Get-ConflictKindText', 'Get-ConflictHunkLines',
    'Get-ConflictFileDetails', 'Register-MergeConflict'
)
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $syncScript), [ref]$null, [ref]$null)
$defs = $ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $needed -contains $n.Name
    }, $false)
foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }
$missing = @($needed | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
if ($missing.Count -gt 0) { throw "functions not found in cascade-merge.ps1: $($missing -join ', ')" }

# Side effects that are irrelevant here (crash hooks, PR comments, run summary).
function Test-CrashPoint { param([string]$Name) }
function Notify-Pr { param([hashtable]$Node, [string]$Message) }
function Test-ReleasePrefix { param([string]$Name) return $true }
$script:lastConflictReason = $null
function Add-BranchResult {
    param([string]$Branch, [string]$Source, [string]$Action, [string]$Reason = '')
    $script:lastConflictReason = $Reason
}
$script:state = @{
    conflicts       = New-Object System.Collections.ArrayList
    conflictDetails = New-Object System.Collections.ArrayList
}
$script:mainBranch = 'main'
$script:syncMode = 'pr-only'
$script:conflictLogPath = $null

function G {
    param([string]$Dir)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & git -C $Dir @args 2>&1 } finally { $ErrorActionPreference = $prev }
    return @($out | ForEach-Object { [string]$_ })
}
function Put {
    param([string]$Dir, [string]$Path, [string]$Text)
    $full = Join-Path $Dir $Path
    $parent = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [System.IO.File]::WriteAllText($full, $Text.Replace("`r`n", "`n"))
}
function Commit {
    param([string]$Dir, [string]$Message)
    $null = G $Dir add -A
    $null = G $Dir commit -q -m $Message
}
function Lines {
    param([string]$Tag, [int]$Count = 12)
    (1..$Count | ForEach-Object { "$Tag line $_ of a file that is long enough for rename detection" }) -join "`n"
}

$baseText = Lines 'base'
$scenarios = [ordered]@{}

function Rows {
    param([hashtable]$Edits)
    ((1..10 | ForEach-Object { if ($Edits.ContainsKey($_)) { "row $_ $($Edits[$_])" } else { "row $_" } }) -join "`n") + "`n"
}

# Expect: 'clean' = Git merges by itself, 'resolved' = cascade-merge merges it keeping both sides,
#         'left unchanged' = cascade-merge refuses (a change would be lost) and logs it.
$scenarios['1 same-line'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'app.txt' "line1`nline2`nline3`n" }
    Main   = { param($d) Put $d 'app.txt' "line1`nline2 MAIN-EDIT`nline3`n" }
    Branch = { param($d) Put $d 'app.txt' "line1`nline2 BRANCH-EDIT`nline3`n" }
}
$scenarios['2a same file, lines far apart'] = @{
    Expect = 'clean'
    Base   = { param($d) Put $d 'app.txt' (Rows @{}) }
    Main   = { param($d) Put $d 'app.txt' (Rows @{ 2 = 'MAIN-EDIT' }) }
    Branch = { param($d) Put $d 'app.txt' (Rows @{ 8 = 'BRANCH-EDIT' }) }
}
$scenarios['2b same file, neighbouring lines'] = @{
    Expect = 'resolved'
    Base   = { param($d) Put $d 'app.txt' (Rows @{}) }
    Main   = { param($d) Put $d 'app.txt' (Rows @{ 4 = 'MAIN-EDIT' }) }
    Branch = { param($d) Put $d 'app.txt' (Rows @{ 5 = 'BRANCH-EDIT' }) }
}
$scenarios['2c same file, overlapping lines'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'app.txt' (Rows @{}) }
    Main   = { param($d) Put $d 'app.txt' (Rows @{ 1 = 'MAIN-ONLY-TOP'; 4 = 'MAIN-EDIT'; 5 = 'MAIN-EDIT'; 6 = 'MAIN-EDIT' }) }
    Branch = { param($d) Put $d 'app.txt' (Rows @{ 10 = 'BRANCH-ONLY-BOTTOM'; 5 = 'BRANCH-EDIT'; 6 = 'BRANCH-EDIT'; 7 = 'BRANCH-EDIT' }) }
}
$scenarios['3 add/add'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'readme.txt' "base`n" }
    Main   = { param($d) Put $d 'new.txt' "shared header`nMAIN-EDIT content`n" }
    Branch = { param($d) Put $d 'new.txt' "shared header`nBRANCH-EDIT content`n" }
}
$scenarios['4 modify/delete (branch modifies, main deletes)'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'old.txt' $baseText }
    Main   = { param($d) Remove-Item (Join-Path $d 'old.txt') }
    Branch = { param($d) Put $d 'old.txt' ($baseText + "`nBRANCH-EDIT") }
}
$scenarios['5 delete/modify (branch deletes, main modifies)'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'old.txt' $baseText }
    Main   = { param($d) Put $d 'old.txt' ($baseText + "`nMAIN-EDIT") }
    Branch = { param($d) Remove-Item (Join-Path $d 'old.txt') }
}
$scenarios['6 rename/rename'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'a.txt' $baseText }
    Main   = { param($d) $null = G $d mv a.txt a-main.txt }
    Branch = { param($d) $null = G $d mv a.txt a-branch.txt }
}
$scenarios['7a rename/delete (main renames, branch deletes)'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'a.txt' $baseText }
    Main   = { param($d) $null = G $d mv a.txt a-main.txt }
    Branch = { param($d) Remove-Item (Join-Path $d 'a.txt') }
}
$scenarios['7b rename/delete (branch renames, main deletes)'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'a.txt' $baseText }
    Main   = { param($d) Remove-Item (Join-Path $d 'a.txt') }
    Branch = { param($d) $null = G $d mv a.txt a-branch.txt }
}
$scenarios['8a file/directory (main file, branch directory)'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'readme.txt' "base`n" }
    Main   = { param($d) Put $d 'config' "MAIN-EDIT config file`n" }
    Branch = { param($d) Put $d 'config/settings.txt' "BRANCH-EDIT settings`n" }
}
$scenarios['8b file/directory (main directory, branch file)'] = @{
    Expect = 'left unchanged'
    Base   = { param($d) Put $d 'readme.txt' "base`n" }
    Main   = { param($d) Put $d 'config/settings.txt' "MAIN-EDIT settings`n" }
    Branch = { param($d) Put $d 'config' "BRANCH-EDIT config file`n" }
}

$root = Join-Path $env:TEMP ('cascade-merge-conflict-types-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path $root | Out-Null
$script:homeRoot = $root
$summary = @()

foreach ($name in $scenarios.Keys) {
    $s = $scenarios[$name]
    $d = Join-Path $root (($name -replace '[^A-Za-z0-9]+', '-').Trim('-'))
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    $null = G $d init -q -b main
    $null = G $d config user.name 'conflict-test'
    $null = G $d config user.email 'conflict-test@example.com'
    $null = G $d config core.autocrlf false
    & $s.Base $d; Commit $d 'base'
    $null = G $d checkout -q -b Release-A
    & $s.Branch $d; Commit $d 'branch change'
    $null = G $d checkout -q main
    & $s.Main $d; Commit $d 'main change'
    $null = G $d checkout -q Release-A
    $branchTipBefore = (G $d rev-parse HEAD)[0]

    Write-Host ''
    Write-Host ('=' * 78)
    Write-Host "SCENARIO $name"
    Write-Host ('=' * 78)

    $mergeOut = G $d -c merge.conflictStyle=diff3 merge --no-ff --no-edit main
    $mergeCode = $LASTEXITCODE
    $gitStatus = @(G $d status --porcelain | Where-Object { $_ -match '^(DD|AU|UD|UA|DU|AA|UU) ' })
    $conflictFiles = @(G $d diff --name-only --diff-filter=U | Where-Object { $_ })
    Write-Host 'git merge says:'
    $mergeOut | Where-Object { $_ -match 'CONFLICT|Automatic merge|Merge made' } | ForEach-Object { Write-Host "  $_" }
    Write-Host ('git conflict codes: ' + $(if ($gitStatus.Count) { $gitStatus -join '; ' } else { '(none)' }))

    $outcome = ''
    if ($mergeCode -eq 0) {
        $outcome = 'no conflict - git merged it by itself'
    }
    else {
        $script:lastConflictReason = $null
        Write-Host '--- cascade-merge resolver output ---'
        $ok = Resolve-MergeConflictForNode -Node @{ Branch = 'Release-A'; Source = 'main'; Number = 0 } `
            -WorkDir $d -RepoDir $d -ConflictFiles $conflictFiles -DeferPublish
        Write-Host '-----------------------------------'
        if ($ok) { $outcome = 'auto-resolved and merge commit created' }
        else { $outcome = "NOT resolved - branch left unchanged: $script:lastConflictReason" }
    }

    $tipAfter = (G $d rev-parse HEAD)[0]
    $tracked = @(G $d ls-files | Where-Object { $_ })
    $allText = ''
    $markerFiles = @()
    foreach ($f in $tracked) {
        $full = Join-Path $d $f
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $t = [System.IO.File]::ReadAllText($full)
            $allText += "`n$t"
            if ($t -match '(?m)^(<<<<<<<|=======$|>>>>>>>)') { $markerFiles += $f }
        }
    }
    $mainKept = $allText -match 'MAIN-EDIT|MAIN-ONLY'
    $branchKept = $allText -match 'BRANCH-EDIT|BRANCH-ONLY'

    Write-Host "RESULT: $outcome"
    Write-Host ('  branch tip moved:         {0}' -f ($tipAfter -ne $branchTipBefore))
    Write-Host ('  files in result:          {0}' -f ($tracked -join ', '))
    Write-Host ('  main''s change in result:  {0}' -f $mainKept)
    Write-Host ('  branch''s change in result:{0}' -f $branchKept)
    Write-Host ('  conflict markers leaked:  {0}' -f $(if ($markerFiles.Count) { $markerFiles -join ', ' } else { 'no' }))
    foreach ($f in $tracked) {
        $full = Join-Path $d $f
        if ((Test-Path -LiteralPath $full -PathType Leaf) -and $f -ne 'readme.txt') {
            Write-Host "  --- $f ---"
            ([System.IO.File]::ReadAllText($full) -split "`n") | Select-Object -First 14 | ForEach-Object { Write-Host "    $_" }
        }
    }

    $actual = $(if ($mergeCode -eq 0) { 'clean' } elseif ($outcome -like 'auto*') { 'resolved' } else { 'left unchanged' })
    $problems = @()
    if ($actual -ne $s.Expect) { $problems += "expected '$($s.Expect)', got '$actual'" }
    if ($actual -eq 'left unchanged' -and $tipAfter -ne $branchTipBefore) { $problems += 'branch moved although it should be unchanged' }
    if ($actual -ne 'left unchanged' -and -not ($mainKept -and $branchKept)) { $problems += 'a change from one side was lost' }
    if ($markerFiles.Count) { $problems += 'conflict markers were committed' }
    Write-Host $(if ($problems.Count) { "FAIL: $($problems -join '; ')" } else { 'PASS' })

    $summary += [pscustomobject]@{
        Check        = $(if ($problems.Count) { 'FAIL' } else { 'PASS' })
        Scenario     = $name
        GitCodes     = $(if ($gitStatus.Count) { (($gitStatus | ForEach-Object { $_.Substring(0, 2) }) | Select-Object -Unique) -join ',' } else { '-' })
        Expected     = $s.Expect
        Outcome      = $actual
        MainKept     = $mainKept
        BranchKept   = $branchKept
        Markers      = $(if ($markerFiles.Count) { 'YES' } else { 'no' })
    }
}

Write-Host ''
Write-Host 'SUMMARY'
$summary | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
Write-Host "repos kept for inspection under: $root"
$logs = @(Get-ChildItem -LiteralPath (Join-Path $root 'conflict-logs') -Recurse -File -ErrorAction SilentlyContinue)
foreach ($l in $logs) { Write-Host "conflict log: $($l.FullName)" }
$failed = @($summary | Where-Object { $_.Check -eq 'FAIL' }).Count
Write-Host ("{0} scenario(s), {1} failed" -f $summary.Count, $failed)
if ($failed -gt 0) { exit 1 }
