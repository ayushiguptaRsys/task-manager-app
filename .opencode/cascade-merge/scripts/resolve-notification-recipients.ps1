# Resolves notification recipients for the cascade-merge workflow.
#
# Detects WHO triggered the workflow (github.actor) and WHO owns the PR
# (pull_request event), then resolves a deliverable email for each using
# this fallback chain:
#
#   1. recipients map in .opencode/cascade-merge/config/cascade-merge.json
#   2. PR head commit author emails           (PR owner only)
#   3. commit history on this repo            (commits?author=<login>)
#   4. public events on GitHub                (PushEvent author emails, any repo)
#   5. public profile email                   (users/<login>.email)
#
# The workflow adds a final catch-all: the CASCADE_MERGE_DEFAULT_RECIPIENT
# repository variable (used by the Notify steps when both resolve empty).
#
# Inputs (environment variables):
#   GH_TOKEN               - token used by gh api (secrets.GITHUB_TOKEN)
#   EVENT_NAME             - github.event_name
#   EVENT_PR_NUMBER        - github.event.pull_request.number
#   EVENT_PR_OWNER_LOGIN   - github.event.pull_request.user.login
#   EVENT_PR_OWNER_ID      - github.event.pull_request.user.id
#   RUNNER_LOGIN           - github.actor (who ran the workflow)
#   GITHUB_REPOSITORY      - owner/repo
#   GITHUB_OUTPUT          - step output file (provided by Actions)
#
# Outputs (GITHUB_OUTPUT):
#   login, owner_id, owner_email, runner_email
#
# Log markers:
#   cascade-merge:recipient-source=owner:<source>
#   cascade-merge:recipient-source=runner:<source>
#   where <source> is map | pr-commits | repo-commits | public-events | profile | none

$ErrorActionPreference = 'Stop'

$login = ''
$userId = ''
$ownerEmail = ''
$runnerEmail = ''
$ownerSource = 'none'
$runnerSource = 'none'

function Test-DeliverableEmail([string]$value) {
  if ([string]::IsNullOrWhiteSpace($value)) { return $false }

  $candidate = $value.Trim()

  if ($candidate -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
    return $false
  }

  if ($candidate -match 'users\.noreply\.github\.com$') {
    return $false
  }

  if ($candidate -match 'github-actions\[bot\]|^actions@') {
    return $false
  }

  return $true
}

function Get-PrCommitEmail([string]$prNumber) {
  # First deliverable author email among the PR's head commits.
  if ([string]::IsNullOrWhiteSpace($prNumber)) { return '' }
  try {
    $response = gh api "repos/$env:GITHUB_REPOSITORY/pulls/$prNumber/commits?per_page=100" 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    # '| ForEach-Object { $_ }' forces array enumeration on both PS 5.1 and PS 7.
    foreach ($commit in @($response | ConvertFrom-Json | ForEach-Object { $_ })) {
      $candidate = [string]$commit.commit.author.email
      if (Test-DeliverableEmail $candidate) { return $candidate.Trim() }
    }
  }
  catch { }
  return ''
}

function Get-RepoCommitEmail([string]$authorLogin) {
  # First deliverable author email from the person's recent commits on this repo.
  if ([string]::IsNullOrWhiteSpace($authorLogin)) { return '' }
  try {
    $response = gh api "repos/$env:GITHUB_REPOSITORY/commits?author=$authorLogin&per_page=5" 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    foreach ($commit in @($response | ConvertFrom-Json | ForEach-Object { $_ })) {
      $candidate = [string]$commit.commit.author.email
      if (Test-DeliverableEmail $candidate) { return $candidate.Trim() }
    }
  }
  catch { }
  return ''
}

function Get-PublicEventEmail([string]$authorLogin) {
  # First deliverable author email from the person's public push events on
  # GitHub (any public repo, last 90 days). Helps when the person has no
  # commits on THIS repository but pushes publicly elsewhere.
  if ([string]::IsNullOrWhiteSpace($authorLogin)) { return '' }
  try {
    $response = gh api "users/$authorLogin/events/public?per_page=100" 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    foreach ($evt in @($response | ConvertFrom-Json | ForEach-Object { $_ })) {
      if ($evt.type -ne 'PushEvent') { continue }
      foreach ($commit in @($evt.payload.commits)) {
        $candidate = [string]$commit.author.email
        if (Test-DeliverableEmail $candidate) { return $candidate.Trim() }
      }
    }
  }
  catch { }
  return ''
}

function Get-ProfileEmail([string]$authorLogin) {
  # The person's public profile email (only present if they chose to publish it).
  if ([string]::IsNullOrWhiteSpace($authorLogin)) { return '' }
  try {
    $response = gh api "users/$authorLogin" 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    $candidate = [string](($response | ConvertFrom-Json).email)
    if (Test-DeliverableEmail $candidate) { return $candidate.Trim() }
  }
  catch { }
  return ''
}

function Resolve-UserEmail([string]$userLogin, [bool]$isPrOwner, [string]$prNumber, [hashtable]$map) {
  # Returns a hashtable: @{ Email = ''; Source = 'none' }
  $result = @{ Email = ''; Source = 'none' }
  if ([string]::IsNullOrWhiteSpace($userLogin)) { return $result }

  # 1. Explicit recipients map (highest priority).
  if ($map.ContainsKey($userLogin)) {
    $candidate = $map[$userLogin]
    if (Test-DeliverableEmail $candidate) {
      $result.Email = $candidate.Trim()
      $result.Source = 'map'
      return $result
    }
    Write-Warning "Invalid email mapping for '${userLogin}': $($map[$userLogin])"
  }

  # 2. PR head commits (PR owner only).
  if ($isPrOwner) {
    $candidate = Get-PrCommitEmail $prNumber
    if ($candidate) {
      $result.Email = $candidate
      $result.Source = 'pr-commits'
      return $result
    }
  }

  # 3. Commit history on this repo.
  $candidate = Get-RepoCommitEmail $userLogin
  if ($candidate) {
    $result.Email = $candidate
    $result.Source = 'repo-commits'
    return $result
  }

  # 4. Public events (pushes to any public repo).
  $candidate = Get-PublicEventEmail $userLogin
  if ($candidate) {
    $result.Email = $candidate
    $result.Source = 'public-events'
    return $result
  }

  # 5. Public profile email.
  $candidate = Get-ProfileEmail $userLogin
  if ($candidate) {
    $result.Email = $candidate
    $result.Source = 'profile'
    return $result
  }

  return $result
}

# --- Recipients map from config -------------------------------------------------

$configPath = '.opencode/cascade-merge/config/cascade-merge.json'
$recipientMap = @{}

if (Test-Path -LiteralPath $configPath) {
  $cfg = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

  if ($cfg.email -and $cfg.email.recipients) {
    foreach ($prop in $cfg.email.recipients.PSObject.Properties) {
      $recipientMap[[string]$prop.Name] = [string]$prop.Value
    }
  }
}

# --- Resolve PR owner -------------------------------------------------------------

if ($env:EVENT_NAME -eq 'pull_request') {
  $login = $env:EVENT_PR_OWNER_LOGIN
  $userId = $env:EVENT_PR_OWNER_ID
}

if ($login) {
  $ownerResult = Resolve-UserEmail -userLogin $login -isPrOwner $true -prNumber $env:EVENT_PR_NUMBER -map $recipientMap
  $ownerEmail = $ownerResult.Email
  $ownerSource = $ownerResult.Source
}

# --- Resolve workflow runner (who ran the flow) -----------------------------------

$runnerLogin = $env:RUNNER_LOGIN

if ($runnerLogin) {
  $runnerResult = Resolve-UserEmail -userLogin $runnerLogin -isPrOwner $false -prNumber '' -map $recipientMap
  $runnerEmail = $runnerResult.Email
  $runnerSource = $runnerResult.Source
}

# --- Resolve owners of open PRs ---------------------------------------------------
# Manually dispatched runs have no single triggering PR, but the cascade processes
# branches linked to open PRs. Resolve each open PR owner's email so they are
# notified too. (Skipped for pull_request-triggered runs, which already resolve
# their single PR owner above.)

$prOwnerEmails = @()
$prOwnerLogins = @()

if ($env:EVENT_NAME -ne 'pull_request') {
  try {
    $response = gh api "repos/$env:GITHUB_REPOSITORY/pulls?state=open&per_page=20" 2>$null
    if ($LASTEXITCODE -eq 0) {
      foreach ($pr in @($response | ConvertFrom-Json | ForEach-Object { $_ })) {
        $prLogin = [string]$pr.user.login
        if ([string]::IsNullOrWhiteSpace($prLogin)) { continue }
        $prResult = Resolve-UserEmail -userLogin $prLogin -isPrOwner $true -prNumber ([string]$pr.number) -map $recipientMap
        if ($prResult.Email -and -not ($prOwnerEmails -contains $prResult.Email)) {
          $prOwnerEmails += $prResult.Email
          $prOwnerLogins += "$prLogin($($prResult.Source))"
        }
      }
    }
  }
  catch { }
}

# --- Report -----------------------------------------------------------------------

Write-Host "PR Owner Login: $login"
Write-Host "PR Owner ID: $userId"
Write-Host "PR Owner Email: $(if ($ownerEmail) {"Resolved ($ownerSource)"} else {'Not available'})"
Write-Host "Workflow Runner: $runnerLogin"
Write-Host "Runner Email: $(if ($runnerEmail) {"Resolved ($runnerSource)"} else {'Not available'})"
Write-Host "cascade-merge:recipient-source=owner:$ownerSource"
Write-Host "cascade-merge:recipient-source=runner:$runnerSource"
Write-Host "cascade-merge:recipient-source=pr-owners:$($prOwnerEmails.Count)$(if ($prOwnerLogins.Count) { ' [' + ($prOwnerLogins -join ', ') + ']' })"

if ($login -and -not $ownerEmail) {
  Write-Host "::warning::Could not resolve a deliverable email for PR owner '$login' (no recipients mapping and no usable GitHub email source)."
}

if ($runnerLogin -and -not $runnerEmail) {
  Write-Host "::warning::Could not resolve a deliverable email for workflow runner '$runnerLogin' (no recipients mapping and no usable GitHub email source)."
}

if (-not $login) {
  Write-Host "::notice::No PR owner available. Only runner notification can be considered."
}

"login=$login" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append
"owner_id=$userId" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append
"owner_email=$ownerEmail" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append
"runner_email=$runnerEmail" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append
"pr_owner_emails=$($prOwnerEmails -join ';')" | Out-File -FilePath $env:GITHUB_OUTPUT -Encoding utf8 -Append
