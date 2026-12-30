$ErrorActionPreference = 'Stop'

$syncScript = Join-Path $PSScriptRoot '..\scripts\cascade-merge.ps1'
$needed = @(
    'Test-EmailAddress',
    'Test-DeliverableEmailAddress',
    'Test-AddressInList',
    'New-RecipientResolution',
    'Write-EmailRecipientStatus',
    'Get-RecipientCandidates',
    'Resolve-WorkflowRunnerRecipient',
    'Resolve-TriggeredPrOwnerRecipient',
    'Get-RunnerEmail',
    'Get-TriggeredPrOwnerEmail',
    'Get-WorkflowRunUrl',
    'Get-SmtpValidationIssues',
    'Send-ConflictEmail',
    'Send-SummaryEmail'
)

$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $syncScript), [ref]$null, [ref]$null)
$defs = $ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $needed -contains $n.Name
    }, $false)
foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }
$missing = @($needed | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
if ($missing.Count -gt 0) { throw "functions not found in cascade-merge.ps1: $($missing -join ', ')" }

$script:logs = New-Object System.Collections.Generic.List[object]
$script:sentMails = New-Object System.Collections.Generic.List[object]
$script:nodeStates = @{}
$script:lastWarning = $null

function Write-Log {
    param([string]$Label, [object]$Object)
    [void]$script:logs.Add([pscustomobject]@{ Label = $Label; Data = $Object })
}
function Test-EmailReady {
    param([string]$Kind, [string]$Branch, [string]$Source)
    if ($script:forceEmailReady -is [bool]) { return [bool]$script:forceEmailReady }
    return $true
}
function Get-SyncSummaryMarkdown { return $script:mockSummaryMarkdown }
function Get-SummaryAttachments {
    param([string]$Branch = '')
    return @($script:mockSummaryAttachment)
}
function Get-EmailCcRecipients { return @() }
function Send-CascadeMergeMail {
    param([string[]]$To, [string]$Subject, [string]$Body, [string[]]$Attachments = @(), [string[]]$Cc = @())
    $script:lastEmailDeliveryMode = 'smtp'
    [void]$script:sentMails.Add([pscustomobject]@{
        To = @($To)
        Cc = @($Cc)
        Subject = $Subject
        Body = $Body
        Attachments = @($Attachments)
    })
    return $true
}
function Get-NodeState { param([string]$Branch) return $script:nodeStates[$Branch] }
function Set-NodeState {
    param([string]$Branch, [hashtable]$Fields)
    $current = $script:nodeStates[$Branch]
    if ($null -eq $current) { $current = @{} }
    foreach ($key in $Fields.Keys) { $current[$key] = $Fields[$key] }
    $script:nodeStates[$Branch] = $current
}
function Save-RunState { }
function Get-ConflictLogPath { return $script:mockConflictLog }
function Invoke-Git {
    param([string[]]$ArgList, [string]$Dir, [bool]$MustSucceed = $false)
    return @($script:mockGitEmails)
}
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Reset-TestState {
    $script:logs = New-Object System.Collections.Generic.List[object]
    $script:sentMails = New-Object System.Collections.Generic.List[object]
    $script:nodeStates = @{}
    $script:emailRecipients = @{}
    $script:emailDefaultRecipient = ''
    $script:emailFrom = 'bot@company.com'
    $script:summaryRecipients = New-Object System.Collections.Generic.List[string]
    $script:branchAuthors = @{}
    $script:state = @{
        results = [System.Collections.ArrayList]@()
        conflicts = [System.Collections.ArrayList]@()
        conflictDetails = [System.Collections.ArrayList]@()
        testFails = [System.Collections.ArrayList]@()
        testFailDetails = [System.Collections.ArrayList]@()
        errors = [System.Collections.ArrayList]@()
        errorDetails = [System.Collections.ArrayList]@()
        pushFails = [System.Collections.ArrayList]@()
        pushFailDetails = [System.Collections.ArrayList]@()
    }
    $script:runId = 'run-1'
    $script:liveSummaryStatus = 'complete'
    $script:runState = @{}
    $script:emailSendSummaryReport = $true
    $script:emailAttachReport = $true
    $script:lastEmailDeliveryMode = ''
    $script:mainBranch = 'main'
    $script:syncRepoDir = 'C:\repo'
    $script:emailSmtpHost = 'smtp.company.com'
    $script:emailSmtpPort = 587
    $script:emailCredentialUser = 'smtp-user@company.com'
    $script:emailPasswordEnv = 'CASCADE_MERGE_SMTP_PASSWORD'
    [Environment]::SetEnvironmentVariable('CASCADE_MERGE_SMTP_PASSWORD', 'password123', 'Process')
    $script:forceEmailReady = $null
    $script:mockGitEmails = @()
    $script:mockSummaryMarkdown = "- Updated: `Release-1` (source SHA 111111111111, merge SHA 222222222222)`n- Skipped: `Release-2` - excluded by config"
    $tmp = Join-Path $env:TEMP ('cascade-email-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $script:testTemp = $tmp
    $script:mockSummaryAttachment = Join-Path $tmp 'summary.md'
    $script:mockConflictLog = Join-Path $tmp 'conflict.log'
    Set-Content -LiteralPath $script:mockSummaryAttachment -Value 'summary' -Encoding utf8
    Set-Content -LiteralPath $script:mockConflictLog -Value 'conflict' -Encoding utf8
    $env:GITHUB_ACTIONS = 'true'
    $env:GITHUB_ACTOR = 'runner1'
    $env:GITHUB_SERVER_URL = 'https://github.com'
    $env:GITHUB_REPOSITORY = 'owner/repo'
    $env:GITHUB_RUN_ID = '12345'
    $env:CASCADE_MERGE_PR_OWNER_LOGIN = ''
    $env:CASCADE_MERGE_PR_OWNER_EMAIL = ''
    $env:CASCADE_MERGE_WORKFLOW_RUNNER_EMAIL = ''
}

function Cleanup-TestState {
    if ($script:testTemp -and (Test-Path -LiteralPath $script:testTemp)) {
        Remove-Item -LiteralPath $script:testTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$tests = @(
    @{
        Name = '1 success summary includes expected details'
        Run = {
            Reset-TestState
            $script:emailRecipients['owner1'] = 'owner1@company.com'
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'owner1'
            $script:branchAuthors['Release-1'] = 'owner1'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'updated'; branch = 'Release-1'; source = 'main' })
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 1) 'summary email should be sent once'
            $mail = $script:sentMails[0]
            Assert-True (($mail.To -contains 'owner1@company.com') -and ($mail.To -contains 'runner1@company.com')) 'summary should include PR author and runner'
            Assert-True ($mail.Body -match 'finished successfully') 'summary should indicate success'
            Assert-True ($mail.Body -match 'Workflow run and full report artifacts: https://github.com/owner/repo/actions/runs/12345') 'summary should include workflow report link'
            $recipientLogs = @($script:logs | Where-Object { $_.Label -eq 'email-recipient-status' -and $_.Data.kind -eq 'summary' -and $_.Data.status -eq 'sent' })
            Assert-True (@($recipientLogs | Where-Object { $_.Data.role -eq 'pr-owner' }).Count -gt 0) 'summary should log sent status for PR owner'
            Assert-True (@($recipientLogs | Where-Object { $_.Data.role -eq 'workflow-runner' }).Count -gt 0) 'summary should log sent status for workflow runner'
            Cleanup-TestState
        }
    },
    @{
        Name = '2 partial success sends failure summary'
        Run = {
            Reset-TestState
            $script:emailRecipients['owner1'] = 'owner1@company.com'
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            $script:branchAuthors['Release-1'] = 'owner1'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'updated'; branch = 'Release-1'; source = 'main' })
            [void]$script:state.results.Add([pscustomobject]@{ action = 'conflict'; branch = 'Release-2'; source = 'Release-1' })
            [void]$script:state.conflicts.Add('Release-2')
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 1) 'summary should be sent for partial success'
            Assert-True ($script:sentMails[0].Body -match 'finished with failures') 'partial success summary should report failures'
            Cleanup-TestState
        }
    },
    @{
        Name = '3 all conflicts still send summary'
        Run = {
            Reset-TestState
            $script:emailRecipients['owner1'] = 'owner1@company.com'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'conflict'; branch = 'Release-2'; source = 'Release-1' })
            [void]$script:state.conflicts.Add('Release-2')
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 1) 'summary should be sent when all branches conflict'
            Cleanup-TestState
        }
    },
    @{
        Name = '4 summary send does not depend on workflow failure status'
        Run = {
            Reset-TestState
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'conflict'; branch = 'Release-2'; source = 'Release-1' })
            [void]$script:state.conflicts.Add('Release-2')
            $script:liveSummaryStatus = 'complete'
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 1) 'summary should send even when status is complete with conflicts'
            Cleanup-TestState
        }
    },
    @{
        Name = '5 non-zero style status still sends summary'
        Run = {
            Reset-TestState
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'error'; branch = 'Release-3'; source = 'main' })
            [void]$script:state.errors.Add('Release-3')
            $script:liveSummaryStatus = 'crashed'
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 1) 'summary should send for non-zero/crashed status'
            Cleanup-TestState
        }
    },
    @{
        Name = '6 PR author resolves through recipients map'
        Run = {
            Reset-TestState
            $script:emailRecipients['authorx'] = 'authorx@company.com'
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'authorx'
            $email = Get-TriggeredPrOwnerEmail
            Assert-True ($email -eq 'authorx@company.com') 'PR author should resolve from email.recipients'
            Cleanup-TestState
        }
    },
    @{
        Name = '7 manual run valid PR email is used'
        Run = {
            Reset-TestState
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'authorx'
            $env:CASCADE_MERGE_PR_OWNER_EMAIL = 'authorx@company.com'
            $email = Get-TriggeredPrOwnerEmail
            Assert-True ($email -eq 'authorx@company.com') 'PR owner should resolve from CASCADE_MERGE_PR_OWNER_EMAIL'
            Cleanup-TestState
        }
    },
    @{
        Name = '8 missing PR author email is handled gracefully'
        Run = {
            Reset-TestState
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'authorx'
            $email = Get-TriggeredPrOwnerEmail
            Assert-True ($null -eq $email) 'missing PR owner email should return null'
            $info = Resolve-TriggeredPrOwnerRecipient
            Assert-True ($info.warning -match "Missing email.recipients\['authorx'\]") 'missing PR owner mapping should produce a clear warning'
            Cleanup-TestState
        }
    },
    @{
        Name = '9 conflict email includes conflict and report details'
        Run = {
            Reset-TestState
            $script:emailRecipients['owner1'] = 'owner1@company.com'
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            Send-ConflictEmail -Node @{ AuthorLogin = 'owner1' } -Source 'main' -Branch 'Release-1' -Files @('a.txt', 'b.txt') -Reason 'same-line edit'
            Assert-True ($script:sentMails.Count -eq 1) 'conflict email should be sent'
            $body = $script:sentMails[0].Body
            Assert-True ($body -match "could not merge 'main' into 'Release-1'") 'conflict body should include source and target'
            Assert-True ($body -match 'Reason: same-line edit') 'conflict body should include reason'
            Assert-True ($body -match 'Workflow run and full report artifacts: https://github.com/owner/repo/actions/runs/12345') 'conflict body should include run link'
            Cleanup-TestState
        }
    },
    @{
        Name = '10 duplicate summary notifications are prevented'
        Run = {
            Reset-TestState
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'updated'; branch = 'Release-1'; source = 'main' })
            $script:runState.summaryEmailSentFor = "$($script:runId)|$($script:liveSummaryStatus)"
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 0) 'duplicate summary should not be sent'
            Cleanup-TestState
        }
    },
    @{
        Name = '11 missing runner mapping is logged clearly'
        Run = {
            Reset-TestState
            $runnerInfo = Resolve-WorkflowRunnerRecipient
            Assert-True ($runnerInfo.warning -match "email\.recipients\['runner1'\]") 'missing workflow runner mapping should be warned clearly'
            Assert-True ($runnerInfo.source -eq 'email.from') 'runner should use configured fallback when mapping is missing'
            Cleanup-TestState
        }
    },
    @{
        Name = '12 invalid SMTP configuration is detected'
        Run = {
            Reset-TestState
            $script:emailSmtpHost = ''
            $script:emailFrom = ''
            $script:emailCredentialUser = 'smtp-user@company.com'
            [Environment]::SetEnvironmentVariable('CASCADE_MERGE_SMTP_PASSWORD', '', 'Process')
            $issues = @(Get-SmtpValidationIssues)
            Assert-True (@($issues | Where-Object { $_ -match 'smtpHost is missing' }).Count -gt 0) 'smtpHost missing issue should be reported'
            Assert-True (@($issues | Where-Object { $_ -match 'email.from is missing' }).Count -gt 0) 'email.from missing issue should be reported'
            Assert-True (@($issues | Where-Object { $_ -match 'SMTP password is missing' }).Count -gt 0) 'SMTP password missing issue should be reported'
            Cleanup-TestState
        }
    },
    @{
        Name = '13 critical merged-PR partial conflict scenario sends both notifications'
        Run = {
            Reset-TestState
            $script:emailRecipients['owner1'] = 'owner1@company.com'
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'owner1'
            [void]$script:state.results.Add([pscustomobject]@{
                action = 'updated'; branch = 'Release-1'; source = 'main'; reason = 'merged and pushed'; sourceSha = '111111111111'; mergeSha = 'aaaaaaaaaaaa'
            })
            [void]$script:state.results.Add([pscustomobject]@{
                action = 'conflict'; branch = 'Release-2'; source = 'Release-1'; reason = 'same-line edit'; sourceSha = '222222222222'; mergeSha = ''
            })
            [void]$script:state.conflicts.Add('Release-2')
            [void]$script:state.conflictDetails.Add([pscustomobject]@{
                source = 'Release-1'; branch = 'Release-2'; files = @('src/a.ts', 'src/b.ts')
            })
            Send-ConflictEmail -Node @{ AuthorLogin = 'owner1' } -Source 'Release-1' -Branch 'Release-2' -Files @('src/a.ts', 'src/b.ts') -Reason 'same-line edit'
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 2) 'critical scenario should send conflict + summary emails'
            $conflictMail = $script:sentMails | Where-Object { $_.Subject -match 'Conflict:' } | Select-Object -First 1
            $summaryMail = $script:sentMails | Where-Object { $_.Subject -match 'SUMMARY|FAILURE' } | Select-Object -First 1
            Assert-True ($null -ne $conflictMail) 'conflict email should exist'
            Assert-True ($null -ne $summaryMail) 'summary email should exist'
            Assert-True (($conflictMail.To -contains 'owner1@company.com') -and ($conflictMail.To -contains 'runner1@company.com')) 'conflict email should include PR author and runner'
            Assert-True (($summaryMail.To -contains 'owner1@company.com') -and ($summaryMail.To -contains 'runner1@company.com')) 'summary email should include PR author and runner'
            Assert-True ($conflictMail.Body -match 'src/a.ts' -and $conflictMail.Body -match 'same-line edit') 'conflict email should include files and reason'
            Assert-True ($summaryMail.Body -match 'source SHA 111111111111' -and $summaryMail.Body -match 'merge SHA 222222222222') 'summary should include commit IDs from summary markdown'
            Assert-True ($summaryMail.Body -match 'Workflow run and full report artifacts: https://github.com/owner/repo/actions/runs/12345') 'summary should include full report link'
            Cleanup-TestState
        }
    },
    @{
        Name = '14 manual dispatch with pr_number-style owner email not skipped'
        Run = {
            Reset-TestState
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'owner-manual'
            $env:CASCADE_MERGE_PR_OWNER_EMAIL = 'owner-manual@company.com'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'updated'; branch = 'Release-1'; source = 'main' })
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 1) 'manual dispatch summary email should be sent'
            $mail = $script:sentMails[0]
            Assert-True (($mail.To -contains 'owner-manual@company.com') -and ($mail.To -contains 'runner1@company.com')) 'manual dispatch summary should include PR owner and runner'
            Cleanup-TestState
        }
    },
    @{
        Name = '15 missing email configuration does not break summary flow'
        Run = {
            Reset-TestState
            $script:forceEmailReady = $false
            [void]$script:state.results.Add([pscustomobject]@{ action = 'updated'; branch = 'Release-1'; source = 'main' })
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment
            Assert-True ($script:sentMails.Count -eq 0) 'summary should be skipped when email config is unavailable'
            Cleanup-TestState
        }
    },
    @{
        Name = '16 conflict notification is independent of workflow failure gate'
        Run = {
            Reset-TestState
            $script:emailRecipients['owner1'] = 'owner1@company.com'
            $script:emailRecipients['runner1'] = 'runner1@company.com'
            $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'owner1'
            # Simulate workflow-reported success while merge state contains an unresolved conflict.
            $script:liveSummaryStatus = 'complete'
            [void]$script:state.results.Add([pscustomobject]@{ action = 'updated'; branch = 'Release-1'; source = 'main' })
            [void]$script:state.results.Add([pscustomobject]@{ action = 'conflict'; branch = 'Release-2'; source = 'Release-1'; reason = 'same-line edit' })
            [void]$script:state.conflicts.Add('Release-2')

            Send-ConflictEmail -Node @{ AuthorLogin = 'owner1' } -Source 'Release-1' -Branch 'Release-2' -Files @('src/a.ts') -Reason 'same-line edit'
            Send-SummaryEmail -ReportPath $script:mockSummaryAttachment

            Assert-True ($script:sentMails.Count -eq 2) 'both conflict and summary notifications should be sent'
            $conflictMail = $script:sentMails | Where-Object { $_.Subject -match 'Conflict:' } | Select-Object -First 1
            Assert-True ($null -ne $conflictMail) 'conflict notification should still be sent when status is complete'
            Cleanup-TestState
        }
    }
)

$passed = 0
foreach ($test in $tests) {
    try {
        & $test.Run
        $passed++
        Write-Host "PASS $($test.Name)"
    }
    catch {
        Write-Host "FAIL $($test.Name): $($_.Exception.Message)"
        exit 1
    }
}

Write-Host "All email notification tests passed ($passed/$($tests.Count))."
