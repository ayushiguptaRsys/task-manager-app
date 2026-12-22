$ErrorActionPreference = 'Stop'

function Test-EmailAddress {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return $Value.Trim() -match '^[^@\s]+@[^@\s]+\.[^@\s]+$'
}

function Add-UniqueAddress {
    param(
        [System.Collections.Generic.List[string]]$List,
        [string]$Address
    )
    if (-not (Test-EmailAddress $Address)) { return }
    $trimmed = $Address.Trim()
    foreach ($existing in $List) {
        if ([string]::Equals($existing, $trimmed, [System.StringComparison]::OrdinalIgnoreCase)) { return }
    }
    $List.Add($trimmed)
}

try {
    $cascadeRoot = Split-Path -Parent $PSScriptRoot
    $configPath = Join-Path $cascadeRoot 'config\cascade-merge.json'
    if (-not (Test-Path -LiteralPath $configPath)) {
        Write-Host "::warning::workflow failure email skipped: missing config $configPath"
        exit 0
    }

    $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $mailConfig = $config.email
    if ($null -eq $mailConfig -or -not [bool]$mailConfig.enabled) {
        Write-Host '::warning::workflow failure email skipped: email.enabled is false'
        exit 0
    }

    $to = New-Object 'System.Collections.Generic.List[string]'
    $cc = New-Object 'System.Collections.Generic.List[string]'
    $recipientMap = $mailConfig.recipients
    foreach ($login in @([string]$env:CASCADE_MERGE_PR_OWNER_LOGIN, [string]$env:GITHUB_ACTOR)) {
        if ([string]::IsNullOrWhiteSpace($login) -or $login -match '\[bot\]$') { continue }
        $mappedAddress = ''
        if ($null -ne $recipientMap) {
            foreach ($mapping in $recipientMap.PSObject.Properties) {
                if ([string]::Equals([string]$mapping.Name, $login, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $mappedAddress = [string]$mapping.Value
                    break
                }
            }
        }
        if ($mappedAddress) {
            Add-UniqueAddress -List $to -Address $mappedAddress
        }
        else {
            $normalizedLogin = $login.Trim().ToLowerInvariant()
            $userId = ''
            if (-not [string]::IsNullOrWhiteSpace([string]$env:GITHUB_TOKEN)) {
                try {
                    $apiUrl = [string]$env:GITHUB_API_URL
                    if ([string]::IsNullOrWhiteSpace($apiUrl)) { $apiUrl = 'https://api.github.com' }
                    $headers = @{
                        Authorization = "Bearer $env:GITHUB_TOKEN"
                        Accept = 'application/vnd.github+json'
                        'X-GitHub-Api-Version' = '2022-11-28'
                    }
                    $user = Invoke-RestMethod -Method Get -Uri "$apiUrl/users/$normalizedLogin" -Headers $headers -TimeoutSec 10
                    if ($null -ne $user.id) { $userId = [string]$user.id }
                }
                catch { }
            }
            $noreplyAddress = if ($userId) {
                '{0}+{1}@users.noreply.github.com' -f $userId, $normalizedLogin
            }
            else {
                '{0}@users.noreply.github.com' -f $normalizedLogin
            }
            Add-UniqueAddress -List $to -Address $noreplyAddress
        }
    }
    $defaultRecipient = [string]$mailConfig.defaultRecipient
    if ([string]::IsNullOrWhiteSpace($defaultRecipient)) { $defaultRecipient = [string]$env:CASCADE_MERGE_DEFAULT_RECIPIENT }
    Add-UniqueAddress -List $to -Address $defaultRecipient
    Add-UniqueAddress -List $to -Address ([string]$env:CASCADE_MERGE_EMAIL_FROM)
    foreach ($address in @($mailConfig.cc)) { Add-UniqueAddress -List $cc -Address ([string]$address) }

    $smtpHost = [string]$mailConfig.smtpHost
    if ([string]::IsNullOrWhiteSpace($smtpHost)) { $smtpHost = [string]$env:CASCADE_MERGE_SMTP_HOST }
    $from = [string]$mailConfig.from
    if ([string]::IsNullOrWhiteSpace($from)) { $from = [string]$env:CASCADE_MERGE_EMAIL_FROM }
    if ([string]::IsNullOrWhiteSpace($from)) { $from = $defaultRecipient }
    if ([string]::IsNullOrWhiteSpace($smtpHost) -or -not (Test-EmailAddress $from)) {
        Write-Host '::warning::workflow failure email skipped: SMTP host or valid sender is not configured'
        exit 0
    }
    if ($to.Count -eq 0 -and $cc.Count -eq 0) {
        Write-Host '::warning::workflow failure email skipped: no valid recipient is configured'
        exit 0
    }

    $runOutcome = [string]$env:CASCADE_MERGE_SCRIPT_OUTCOME
    $runStatus = if ($runOutcome -eq 'success') {
        'The Cascade Merge script completed, but a later workflow step failed.'
    }
    else {
        'The workflow failed before the Cascade Merge script completed.'
    }
    $runUrl = '{0}/{1}/actions/runs/{2}' -f $env:GITHUB_SERVER_URL, $env:GITHUB_REPOSITORY, $env:GITHUB_RUN_ID
    $reportDir = Join-Path $cascadeRoot 'reports'
    New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
    $reportPath = Join-Path $reportDir 'workflow-failure-summary.md'
    $reportLines = @(
        '# Cascade Merge workflow failure',
        '',
        $runStatus,
        '',
        ('- Event: {0}' -f $env:GITHUB_EVENT_NAME),
        ('- Started by: {0}' -f $env:GITHUB_ACTOR),
        ('- PR author: {0}' -f $env:CASCADE_MERGE_PR_OWNER_LOGIN),
        ('- Workflow run: {0}' -f $runUrl),
        '',
        'Review the failed GitHub Actions step for the specific cause.'
    )
    $reportLines | Set-Content -LiteralPath $reportPath -Encoding utf8

    $subjectPrefix = [string]$mailConfig.subjectPrefix
    if ([string]::IsNullOrWhiteSpace($subjectPrefix)) { $subjectPrefix = '[cascade-merge]' }
    $subject = "$subjectPrefix WORKFLOW FAILURE: $env:GITHUB_REPOSITORY"
    $body = @(
        'Hello,',
        '',
        $runStatus,
        "Started by: $($env:GITHUB_ACTOR)",
        "PR author: $($env:CASCADE_MERGE_PR_OWNER_LOGIN)",
        "Workflow run: $runUrl",
        '',
        'Please review the failed GitHub Actions step and the attached failure summary.'
    ) -join "`n"

    $mail = New-Object -TypeName System.Net.Mail.MailMessage
    $client = $null
    try {
        $mail.From = New-Object -TypeName System.Net.Mail.MailAddress -ArgumentList $from
        foreach ($address in $to) { $mail.To.Add($address) }
        foreach ($address in $cc) { $mail.CC.Add($address) }
        $mail.Subject = $subject
        $mail.Body = $body
        $mail.BodyEncoding = [System.Text.Encoding]::UTF8
        if ($mailConfig.attachReport -ne $false) {
            [void]$mail.Attachments.Add((New-Object -TypeName System.Net.Mail.Attachment -ArgumentList $reportPath))
        }
        $conflictLogDir = Join-Path $cascadeRoot 'conflict-logs'
        if (Test-Path -LiteralPath $conflictLogDir) {
            $conflictLogs = @(Get-ChildItem -LiteralPath $conflictLogDir -Recurse -File -Filter '*.log' -ErrorAction SilentlyContinue)
            foreach ($conflictLog in $conflictLogs) {
                [void]$mail.Attachments.Add((New-Object -TypeName System.Net.Mail.Attachment -ArgumentList $conflictLog.FullName))
            }
        }

        $port = 587
        if ([int]::TryParse([string]$mailConfig.smtpPort, [ref]$port) -eq $false) { $port = 587 }
        $client = New-Object -TypeName System.Net.Mail.SmtpClient -ArgumentList $smtpHost, $port
        $client.EnableSsl = if ($null -ne $mailConfig.useSsl) { [bool]$mailConfig.useSsl } else { $true }
        $client.Timeout = 30000
        $credentialUser = [string]$mailConfig.credentialUser
        $passwordEnv = [string]$mailConfig.credentialPasswordEnv
        if ([string]::IsNullOrWhiteSpace($passwordEnv)) { $passwordEnv = 'CASCADE_MERGE_SMTP_PASSWORD' }
        $password = [string][Environment]::GetEnvironmentVariable($passwordEnv)
        if ($credentialUser -and $password) {
            $client.Credentials = New-Object -TypeName System.Net.NetworkCredential -ArgumentList $credentialUser, $password
        }
        elseif ($credentialUser) {
            throw "SMTP credential password environment variable '$passwordEnv' is empty"
        }
        $client.Send($mail)
        Write-Host "cascade-merge:email=sent workflow-failure -> $($to -join ', ')"
    }
    finally {
        if ($mail) { $mail.Dispose() }
        if ($client) { $client.Dispose() }
    }
}
catch {
    Write-Host "::warning::workflow failure email could not be sent: $($_.Exception.Message)"
}

exit 0
