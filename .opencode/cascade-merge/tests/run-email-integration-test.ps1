param(
    [switch]$KeepTemp
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$Text) {
    Write-Host "[integration] $Text"
}

function Invoke-Git {
    param(
        [string]$Dir,
        [string[]]$Args
    )
    $out = & git -C $Dir @Args 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("git failed in {0}: git {1}`n{2}" -f $Dir, ($Args -join ' '), (@($out) -join "`n"))
    }
    return @($out | ForEach-Object { [string]$_ })
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$syncScript = Join-Path $repoRoot 'scripts\cascade-merge.ps1'
if (-not (Test-Path -LiteralPath $syncScript)) {
    throw "cascade-merge.ps1 not found at $syncScript"
}

$smtpHost = [string]$env:CASCADE_MERGE_IT_SMTP_HOST
$smtpFrom = [string]$env:CASCADE_MERGE_IT_SMTP_FROM
$smtpUser = [string]$env:CASCADE_MERGE_IT_SMTP_USER
$smtpPass = [string]$env:CASCADE_MERGE_IT_SMTP_PASSWORD
$prAuthorEmail = [string]$env:CASCADE_MERGE_IT_PR_AUTHOR_EMAIL
$runnerEmail = [string]$env:CASCADE_MERGE_IT_RUNNER_EMAIL
$messagesApi = [string]$env:CASCADE_MERGE_IT_SMTP_MESSAGES_API
$smtpPortText = [string]$env:CASCADE_MERGE_IT_SMTP_PORT
$smtpPort = 587
if (-not [string]::IsNullOrWhiteSpace($smtpPortText)) {
    $parsedPort = 0
    if ([int]::TryParse($smtpPortText, [ref]$parsedPort) -and $parsedPort -gt 0) {
        $smtpPort = $parsedPort
    }
}
$smtpUseSsl = $true
if ($env:CASCADE_MERGE_IT_SMTP_USE_SSL -match '^(false|0|no)$') { $smtpUseSsl = $false }

$required = @(
    'CASCADE_MERGE_IT_SMTP_HOST',
    'CASCADE_MERGE_IT_SMTP_FROM',
    'CASCADE_MERGE_IT_SMTP_USER',
    'CASCADE_MERGE_IT_SMTP_PASSWORD',
    'CASCADE_MERGE_IT_PR_AUTHOR_EMAIL',
    'CASCADE_MERGE_IT_RUNNER_EMAIL'
)
$missing = @($required | Where-Object { [string]::IsNullOrWhiteSpace([string][Environment]::GetEnvironmentVariable($_, 'Process')) })
if ($missing.Count -gt 0) {
    Write-Host ''
    Write-Host 'INTEGRATION TEST SKIPPED'
    Write-Host 'Missing required SMTP sandbox env vars:'
    foreach ($m in $missing) { Write-Host ("  - " + $m) }
    Write-Host ''
    Write-Host 'Set these vars to run full SMTP integration verification:'
    Write-Host '  CASCADE_MERGE_IT_SMTP_HOST, CASCADE_MERGE_IT_SMTP_PORT (optional, default 587), CASCADE_MERGE_IT_SMTP_USE_SSL (optional)'
    Write-Host '  CASCADE_MERGE_IT_SMTP_FROM, CASCADE_MERGE_IT_SMTP_USER, CASCADE_MERGE_IT_SMTP_PASSWORD'
    Write-Host '  CASCADE_MERGE_IT_PR_AUTHOR_EMAIL, CASCADE_MERGE_IT_RUNNER_EMAIL'
    Write-Host ''
    Write-Host 'Then run:'
    Write-Host '  powershell -NoProfile -ExecutionPolicy Bypass -File .\.opencode\cascade-merge\tests\run-email-integration-test.ps1'
    exit 2
}

$root = Join-Path $env:TEMP ('cascade-merge-email-integration-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$remote = Join-Path $root 'remote.git'
$seed = Join-Path $root 'seed'
$work = Join-Path $root 'work'
$home = Join-Path $root 'home'
$runLog = Join-Path $root 'integration-run.log'

try {
    New-Item -ItemType Directory -Force -Path $root, $home | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $home 'config'), (Join-Path $home 'state'), (Join-Path $home 'reports') | Out-Null

    Write-Step "Creating isolated git repositories at $root"
    & git init --bare $remote | Out-Null

    New-Item -ItemType Directory -Force -Path $seed | Out-Null
    Invoke-Git -Dir $seed -Args @('init', '-b', 'main')
    Invoke-Git -Dir $seed -Args @('config', 'user.name', 'integration-test')
    Invoke-Git -Dir $seed -Args @('config', 'user.email', 'integration@test.local')
    Invoke-Git -Dir $seed -Args @('config', 'core.autocrlf', 'false')
    Invoke-Git -Dir $seed -Args @('remote', 'add', 'origin', $remote)

    @(
        'line-1 base',
        'line-2 base'
    ) | Set-Content -LiteralPath (Join-Path $seed 'app.txt') -Encoding utf8
    Invoke-Git -Dir $seed -Args @('add', '.')
    Invoke-Git -Dir $seed -Args @('commit', '-m', 'base')
    Invoke-Git -Dir $seed -Args @('push', '-u', 'origin', 'main')

    Invoke-Git -Dir $seed -Args @('checkout', '-b', 'Release-1')
    Invoke-Git -Dir $seed -Args @('push', '-u', 'origin', 'Release-1')

    Invoke-Git -Dir $seed -Args @('checkout', '-b', 'Release-2')
    @(
        'line-1 release2-change',
        'line-2 base'
    ) | Set-Content -LiteralPath (Join-Path $seed 'app.txt') -Encoding utf8
    Invoke-Git -Dir $seed -Args @('add', 'app.txt')
    Invoke-Git -Dir $seed -Args @('commit', '-m', 'release2-change')
    Invoke-Git -Dir $seed -Args @('push', '-u', 'origin', 'Release-2')

    Invoke-Git -Dir $seed -Args @('checkout', 'main')
    @(
        'line-1 main-change',
        'line-2 base'
    ) | Set-Content -LiteralPath (Join-Path $seed 'app.txt') -Encoding utf8
    'success-note' | Set-Content -LiteralPath (Join-Path $seed 'success.txt') -Encoding utf8
    Invoke-Git -Dir $seed -Args @('add', '.')
    Invoke-Git -Dir $seed -Args @('commit', '-m', 'main-change')
    Invoke-Git -Dir $seed -Args @('push')

    Write-Step "Cloning test worktree"
    & git clone $remote $work | Out-Null
    Invoke-Git -Dir $work -Args @('checkout', 'main')
    Invoke-Git -Dir $work -Args @('config', 'user.name', 'integration-runner')
    Invoke-Git -Dir $work -Args @('config', 'user.email', 'integration-runner@test.local')
    Invoke-Git -Dir $work -Args @('config', 'core.autocrlf', 'false')

    $config = [ordered]@{
        mainBranch = 'main'
        releasePrefix = 'Release-*'
        syncMode = 'prefix-only'
        reportEnabled = $true
        reportTitle = 'Cascade Merge Integration Report'
        reportFile = 'cascade-merge-report.md'
        reportDateWise = $true
        useTestCommand = $false
        email = [ordered]@{
            enabled = $true
            smtpHost = $smtpHost
            smtpPort = $smtpPort
            useSsl = $smtpUseSsl
            from = $smtpFrom
            credentialUser = $smtpUser
            credentialPasswordEnv = 'CASCADE_MERGE_SMTP_PASSWORD'
            defaultRecipient = $runnerEmail
            sendSummaryReport = $true
            attachReport = $true
            recipients = [ordered]@{
                'it-pr-author' = $prAuthorEmail
                'it-runner' = $runnerEmail
            }
            cc = @()
        }
    }
    ($config | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath (Join-Path $home 'config\cascade-merge.json') -Encoding utf8

    Write-Step 'Running actual cascade-merge.ps1'
    $old = Get-Location
    try {
        Set-Location -LiteralPath $work
        $env:CASCADE_MERGE_HOME = $home
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_ACTOR = 'it-runner'
        $env:GITHUB_SERVER_URL = 'https://github.com'
        $env:GITHUB_REPOSITORY = 'integration/repo'
        $env:GITHUB_RUN_ID = '999999'
        $env:CASCADE_MERGE_WORKFLOW_RUN_URL = 'https://github.com/integration/repo/actions/runs/999999'
        $env:CASCADE_MERGE_PR_OWNER_LOGIN = 'it-pr-author'
        $env:CASCADE_MERGE_PR_OWNER_EMAIL = $prAuthorEmail
        $env:CASCADE_MERGE_WORKFLOW_RUNNER_EMAIL = $runnerEmail
        $env:CASCADE_MERGE_SMTP_PASSWORD = $smtpPass
        $env:CASCADE_MERGE_GITHUB_NOTIFICATIONS_ONLY = 'false'
        $env:GITHUB_STEP_SUMMARY = Join-Path $root 'step-summary.md'

        & powershell -NoProfile -ExecutionPolicy Bypass -STA -File $syncScript -Fresh 2>&1 | Tee-Object -FilePath $runLog
        $exitCode = $LASTEXITCODE
    }
    finally {
        Set-Location -LiteralPath $old
    }

    Write-Step "Cascade merge exit code: $exitCode"
    # Partial conflict should be non-zero (failed branch present).
    Assert-True ($exitCode -eq 7) "Expected exit code 7 for partial conflict scenario, got $exitCode"

    $summaryPath = Join-Path $home 'cascade-merge-live-summary.md'
    Assert-True (Test-Path -LiteralPath $summaryPath) "Missing summary file at $summaryPath"
    $summary = Get-Content -LiteralPath $summaryPath -Raw
    Assert-True (-not [string]::IsNullOrWhiteSpace($summary)) 'Summary is empty'
    Assert-True ($summary -match 'Release-1') 'Summary missing successful branch details for Release-1'
    Assert-True ($summary -match 'Release-2') 'Summary missing conflict branch details for Release-2'
    Assert-True ($summary -match 'source SHA') 'Summary missing commit ID details'

    $conflictDir = Join-Path $home 'conflict-logs'
    $conflictFile = @(Get-ChildItem -LiteralPath $conflictDir -Filter 'conflicts-*.log' -ErrorAction SilentlyContinue | Select-Object -First 1)
    Assert-True ($conflictFile.Count -gt 0) 'Conflict log file was not generated'
    $conflictText = Get-Content -LiteralPath $conflictFile[0].FullName -Raw
    Assert-True ($conflictText -match 'Release-2') 'Conflict log missing Release-2 details'
    Assert-True ($conflictText -match 'app.txt') 'Conflict log missing conflicting file name'

    Assert-True (Test-Path -LiteralPath $runLog) 'Run log was not captured'
    $log = Get-Content -LiteralPath $runLog -Raw
    Assert-True ($log -match 'cascade-merge:email=sent conflict') 'Conflict email send marker missing'
    Assert-True ($log -match 'cascade-merge:email=sent summary') 'Summary email send marker missing'
    Assert-True ($log -match 'role=pr-owner status=sent .*email=' + [regex]::Escape($prAuthorEmail)) 'PR author sent-status marker missing'
    Assert-True ($log -match 'role=workflow-runner status=sent .*email=' + [regex]::Escape($runnerEmail)) 'Runner sent-status marker missing'

    if (-not [string]::IsNullOrWhiteSpace($messagesApi)) {
        Write-Step "Fetching SMTP sandbox messages from $messagesApi"
        $response = Invoke-RestMethod -Uri $messagesApi -Method Get
        $responseText = ($response | ConvertTo-Json -Depth 20)
        Assert-True ($responseText -match [regex]::Escape($prAuthorEmail)) 'SMTP message capture missing PR author recipient'
        Assert-True ($responseText -match [regex]::Escape($runnerEmail)) 'SMTP message capture missing workflow runner recipient'
        Assert-True ($responseText -match 'Release-1') 'SMTP message capture missing successful branch details'
        Assert-True ($responseText -match 'Release-2') 'SMTP message capture missing conflict branch details'
        Assert-True ($responseText -match 'app\.txt') 'SMTP message capture missing conflicting file details'
        Assert-True ($responseText -match 'source SHA') 'SMTP message capture missing commit ID details'
        Assert-True ($responseText -match 'https://github\.com/integration/repo/actions/runs/999999') 'SMTP message capture missing report link'
    }
    else {
        Write-Host 'WARNING: CASCADE_MERGE_IT_SMTP_MESSAGES_API is not set; SMTP acceptance is verified, but captured email-body content verification must be done manually in your sandbox.'
    }

    Write-Step 'Integration verification passed.'
    Write-Host ''
    Write-Host 'EVIDENCE'
    Write-Host ("  Exit code: {0}" -f $exitCode)
    Write-Host ("  Summary file: {0}" -f $summaryPath)
    Write-Host ("  Conflict log: {0}" -f $conflictFile[0].FullName)
    Write-Host ("  Run log: {0}" -f $runLog)
    Write-Host ''
    Write-Host 'SMTP ACCEPTANCE NOTE'
    Write-Host '  This test verifies SMTP server acceptance through successful Send() execution markers.'
    Write-Host '  Inbox delivery (recipient mailbox arrival) must be verified separately in your SMTP sandbox UI/logs.'
}
finally {
    if ($KeepTemp) {
        Write-Host "Keeping temp directory for inspection: $root"
    }
    elseif (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        Write-Step 'Cleaned up temporary repositories and test data.'
    }
}
