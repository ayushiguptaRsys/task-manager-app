# Cascade Merge

## Contents

1. [What it does](#1-what-it-does)
2. [Words used here](#2-words-used-here)
3. [Rules for the agent](#3-rules-for-the-agent)
4. [Our branches](#4-our-branches)
5. [How it works](#5-how-it-works)
6. [How it finds branches](#6-how-it-finds-branches)
7. [Branches you want to skip](#7-branches-you-want-to-skip)
8. [Conflicts](#8-conflicts)
9. [When something goes wrong](#9-when-something-goes-wrong)
10. [Stopping and starting again](#10-stopping-and-starting-again)
11. [Reports](#11-reports)
12. [Emails](#12-emails)
13. [Settings](#13-settings)
14. [Safety rules](#14-safety-rules)
15. [Testing](#15-testing)
16. [Things to know](#16-things-to-know)

---

## 1. What it does

Cascade merge brings new code from `main` into active release branches, then into child branches, by running one supervised PowerShell command.
Merge the release branch and its direct child branch only.

---

## 2. Words used here

Terms that must match the agent prompt are defined once in [`.opencode/agent/cascade-merge.md`](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/agent/cascade-merge.md):

- **Release branch**
- **Conflict**

This README links to those definitions and does not redefine them.

---

## 3. Rules for the agent

The canonical agent behavior is in [`.opencode/agent/cascade-merge.md`](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/agent/cascade-merge.md).

### 3.1 Commands

| If the person says        | The agent runs                                                                                                            | Behavior                                                                  |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| `run cascade-merge`       | `powershell -NoProfile -ExecutionPolicy Bypass -File .opencode/cascade-merge/scripts/cascade-merge-supervised.ps1`        | Continue an interrupted run when state exists; otherwise start a new run. |
| `run cascade-merge fresh` | `powershell -NoProfile -ExecutionPolicy Bypass -File .opencode/cascade-merge/scripts/cascade-merge-supervised.ps1 -Fresh` | Clear saved run state, then process every branch from the beginning.      |

`run cascade-merge` handles both cases: if saved state exists it resumes, and if no saved state exists it starts a new run.

`fresh` clears only run-state files: `state/run-state.json`, `state/run-state.json.tmp`, `state/run.lock`, `state/recovery.json`, and `state/recovery.json.tmp`.

### 3.2 Preflight

Before any branch merge, the script checks prerequisites. If missing, it emits `cascade-merge:fatal=prerequisites-missing` and exits with code `8`.

### 3.3 Merge flow

The command runs once, waits for completion, and reports output plus report/log files. The agent does not auto-start a second run unless the user asks again.

### 3.4 Conflicts

Conflict handling and definitions match the agent prompt:

- unresolved conflicts keep the branch unchanged,
- child branches of that branch are skipped,
- unrelated branches continue.

### 3.5 Failures and exit codes

Failure markers and exit codes must match script output exactly:

- `fatal=already-running` (exit `3`)
- `fatal=prerequisites-missing` (exit `8`)
- `fatal=pr-list-failed` (exit `1`)
- `fatal=1` (exit `1`)
- complete with failures (exit `7`)
- complete success (exit `0`)

### 3.6 Reports

When the run reaches report stage it can emit:

- `cascade-merge:report=date-wise (...)`
- `cascade-merge:report=local-file (...)`
- `cascade-merge:report=creating-issue ...`
- `cascade-merge:report=updating-issue ...`
- `cascade-merge:report=disabled`

### 3.7 Settings ownership

The agent changes [`.opencode/cascade-merge/config/cascade-merge.json`](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/cascade-merge/config/cascade-merge.json) only when the user explicitly asks for a specific setting change.

---

## 4. Our branches

- `main` is the source branch.
- Release branches receive updates from `main`.
- Child branches receive updates from their parent release branch.

---

## 5. How it works

### 5.1 When it runs

Automatic GitHub runs are triggered by merged pull requests:

- workflow trigger: `pull_request` with `types: [closed]`
- job condition: `github.event.pull_request.merged == true`
- manual runs remain available through `workflow_dispatch`.
- manual (`workflow_dispatch`) runs use the selected workflow branch checkout, so that branch's `config/cascade-merge.json` is applied for all settings (for example `mainBranch`, `syncMode`, `exclude`, `excludePatterns`, and `excludePRs`).

For GitHub runs, `state/` and `reports/` are persisted as workflow artifacts. Resume mode restores the previous run's state artifact before invoking the script.

### 5.2 Steps

1. Check prerequisites.
2. Load or initialize run state.
3. Discover target branches.
4. Merge, test, push branch by branch.
5. Write report and update history.

---

## 6. How it finds branches

Branch discovery uses `syncMode` from config:

- `pr-only`
- `prefix-only`
- `both`

Optional `targets` allows explicit branch lists for test runs.
In `prefix-only`, a branch must match `releasePrefix` and be a child or grandchild of `mainBranch` in git ancestry.
When ancestry inference is ambiguous (for example several branches at the same tip), `prefix-only` keeps branches where `mainBranch` is still an ancestor.

---

## 7. Branches you want to skip

Use config keys:

- `skipPrefixes`
- `exclude`
- `excludePatterns`
- `excludePRs`

`excludePRs` skips open PR head branches for those PR numbers in every sync mode, including `prefix-only`, and reports them as `EXCLUDED` in Branch results.
When the PR base is known, the Branch results row keeps that base as the source (`base -> head`) so both branches are visible in the report.
Branches skipped by `exclude` or `excludePatterns` are reported in **Branch results** as `EXCLUDED`.

---

## 8. Conflicts

When conflict is not safely auto-resolvable:

- the branch is left unchanged,
- child branches are skipped,
- conflict details are written under `conflict-logs/`,
- next run can continue after manual fix.

---

## 9. When something goes wrong

### 9.1 One branch fails

Branch-level issues (conflict, tests, push, unexpected branch error) mark the run failed but let unrelated branches continue.

### 9.2 The whole run stops

The run stops before branch changes when:

- prerequisites are missing (`fatal=prerequisites-missing`, exit `8`)
- another run is active (`fatal=already-running`, exit `3`)
- PR list cannot be loaded (`fatal=pr-list-failed`, exit `1`)
- generic crash (`fatal=1`, exit `1`)

### 9.3 Time limits

- Merge timeout per branch: `mergeTimeoutMinutes`
- Test timeout per branch: `testTimeoutMinutes`
- Workflow timeout: 90 minutes

### 9.4 End codes

| Code | Meaning                                                        |
| ---- | -------------------------------------------------------------- |
| `0`  | Success                                                        |
| `1`  | Crash or PR-list failure (`fatal=1` or `fatal=pr-list-failed`) |
| `3`  | Another run already active                                     |
| `7`  | Run finished, but one or more branches failed                  |
| `8`  | Prerequisites missing                                          |

The supervisor resumes unexpected crashes automatically. It retries exit `1` up to 3 attempts total. It does not retry exit `3` (another run is active or a test/merge timed out); ask it to resume later when ready.

---

## 10. Stopping and starting again

- `run` and `resume` both continue saved progress when it exists.
- When `run` finds unfinished data in `state/run-state.json`, it prints a resume notice and continues from saved progress.
- `fresh` means one action: clear saved run state and process every branch from the beginning.
- `fresh` never rewrites history or undoes already pushed commits.

---

## 11. Reports

Runs that reach report stage write report output according to report mode.

Runs that exit early with code `3` or `8` do **not** write a report because they stop before report stage.

Live progress is written to:

- [`.opencode/cascade-merge/cascade-merge-live-summary.md`](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/cascade-merge/cascade-merge-live-summary.md)

When a run is resumed, the live summary keeps already finished branch outcomes from saved run state, then continues updating from there.

---

## 12. Emails

### 12.1 Types

- conflict email (per unresolved conflict)
- summary email (end of run)
- conflict and summary recipients automatically include the workflow runner, PR owners, and branch owners for the branches handled in the run

Email configuration warnings are not branch-merge failures.

Cascade Merge does not post comments on pull requests. Run reports and configured emails are used to share results.

### 12.2 Recipient derivation and domain setting

Recipient derivation order:

1. explicit mapping from `email.recipients` (primary for PR owner and workflow runner by login)
2. workflow-resolved email from GitHub when not mapped, tried in order by `.opencode/cascade-merge/scripts/resolve-notification-recipients.ps1`: PR head commits (PR owner only) → author commits on this repo → public push events on any public repo → public profile email (GitHub `users.noreply.github.com` and bot addresses are skipped). The resolution source is logged as `cascade-merge:recipient-source=owner:<source>` / `runner:<source>`.
3. commit-author email discovered from branch history (explicit fallback for branch ownership only; must be deliverable)
4. default from `email.defaultRecipient` / `CASCADE_MERGE_DEFAULT_RECIPIENT`
5. sender fallback from `email.from` / `CASCADE_MERGE_EMAIL_FROM` (ensures a deliverable address)

GitHub `users.noreply.github.com` addresses are intentionally not treated as deliverable owner/runner emails.
`email.domain` is still used for sender/domain settings, but recipient usernames are not auto-expanded to `<github-login>@<domain>`.

### 12.3 Sending path

- Local run: Outlook path (when available)
- GitHub run: Azure Communication Services Email via the `@azure/communication-email` SDK (single delivery path), sent by [scripts/send-cascade-email.cjs](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/cascade-merge/scripts/send-cascade-email.cjs) from the workflow
- GitHub workflow start/end notifications send a styled HTML email (status banner, conflict section, report snippet) to resolved PR owner + workflow runner emails (plus `CASCADE_MERGE_DEFAULT_RECIPIENT` fallback when configured). On manually dispatched runs there is no single triggering PR, so the resolver additionally resolves the owners of all open PRs in the repo and notifies them too (logged as `cascade-merge:recipient-source=pr-owners:<n>`)
- Workflow-end notification attaches the full report plus conflict logs when available; attachments are size-capped and automatically dropped with a retry if ACS rejects the 10 MB payload limit
- In GitHub workflow runs, script-level SMTP emails are disabled (`CASCADE_MERGE_GITHUB_NOTIFICATIONS_ONLY=true`) so Azure is the single email delivery path
- On `pull_request` workflow runs, the triggering PR owner login is provided and PR commit author email is resolved (when available) for direct delivery
- On manual (`workflow_dispatch`) runs there is no PR context, so notifications go to the workflow runner (plus `CASCADE_MERGE_DEFAULT_RECIPIENT` fallback when configured)
- When the run has conflicts/failures, the run-summary email also attaches the conflict log (along with the summary report attachment when enabled)

For GitHub workflow runs, configure:
- repository secret `CASCADE_MERGE_ACS_CONNECTION_STRING` (ACS connection string from the Azure portal; required for email delivery)
- repository variable `CASCADE_MERGE_ACS_SENDER` (ACS MailFrom address, for example `DoNotReply@....azurecomm.net`)
- repository variable `CASCADE_MERGE_DEFAULT_RECIPIENT` (recommended fallback recipient)

One-time Azure setup (Communication Services resource + email domain) is documented step by step in [docs/azure-email-setup.md](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/cascade-merge/docs/azure-email-setup.md).

Also map team GitHub logins to real mailboxes in `email.recipients` for reliable PR-owner/runner delivery.
When the ACS connection string or sender is not configured, email sending is skipped with explicit warnings; merge/report/artifact behavior is unchanged.

---

## 13. Settings

Config file: [`.opencode/cascade-merge/config/cascade-merge.json`](C:/Users/Ayushi.Gupta/task-manager-app/.opencode/cascade-merge/config/cascade-merge.json)

Important keys include:

- `mainBranch`, `releasePrefix`, `syncMode`, `excludePRs`
- optional `targets` (manual plan input for `pr-only`/`both`)
- `testCommand`, `useTestCommand`, `testParallel`
- `testTimeoutMinutes`, `mergeTimeoutMinutes`
- `reportEnabled`, `reportDateWise`, `reportFile`
- `email.enabled`, `email.domain`, `email.recipients`, `email.defaultRecipient`, `email.cc`

---

## 14. Safety rules

1. Never push to `main`.
2. Never force-push.
3. No config edits unless explicitly requested.
4. No automatic retries beyond supervisor policy.

---

## 15. Testing

### 15.1 Automatic tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-resume-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-conflict-type-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-email-notification-tests.ps1
# Optional full SMTP integration (requires sandbox SMTP credentials in env vars):
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-email-integration-test.ps1
```

### 15.2 GitHub workflow verification

Manual verification flow:

1. Dispatch workflow with `mode=fresh` on a non-release test branch/repository target.
2. Dispatch workflow with `mode=resume`.
3. Confirm the second run downloads previous state artifact and continues.
4. Confirm state/report artifacts are uploaded on both runs.

### 15.3 New-repo onboarding

To check a new setup before production use:

1. Run Cascade Merge on test branches and check which branches it selected and the report it created.
2. Resolve any conflicts or failures.
3. Use the same config in production once the test run behavior is confirmed.

---

## 16. Things to know

- Resume is state-driven, not a separate merge strategy.
- Runtime files are ignored by git under `.opencode/cascade-merge/state/`, `reports/`, and `conflict-logs/`.
