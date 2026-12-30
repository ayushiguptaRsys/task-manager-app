# Azure Email Setup for Cascade Merge (Azure Communication Services Email SDK)

Cascade Merge GitHub workflow runs send all email directly through **Azure Communication
Services (ACS) Email** using the `@azure/communication-email` SDK. The workflow calls
[`.opencode/cascade-merge/scripts/send-cascade-email.cjs`](../scripts/send-cascade-email.cjs),
which builds a styled HTML email (status banner, conflict section, report snippet) and sends
it through ACS with the report and conflict logs attached. No SMTP credentials and no Logic
App are needed.

This is a one-time setup, done in the Azure portal and in the GitHub repository settings.

## What gets emailed

- **Workflow started**: sent when the cascade run begins.
- **Workflow completed**: sent when the run ends, with the run status, a summary report
  snippet, a highlighted conflict section when conflicts were detected, and the full
  report + conflict logs as attachments.
- Recipients: the workflow initiator, the PR owner (on `pull_request` runs), the
  owners of all open PRs (on manually dispatched runs), each resolved through
  `email.recipients` in `config/cascade-merge.json` or automatic GitHub
  resolution, and the `CASCADE_MERGE_DEFAULT_RECIPIENT` fallback when configured.

## Prerequisites

- An Azure subscription where you can create resources.
- Owner/admin access to the GitHub repository (to add secrets and variables).

## Step 1 - Create an Azure Communication Services resource

1. Open the [Azure portal](https://portal.azure.com) and select **Create a resource**.
2. Search for **Communication Services** and select **Create**.
3. Pick your subscription and resource group, give the resource a name (for example
   `cascade-merge-comms`), pick a data location, and select **Review + create**, then
   **Create**.

## Step 2 - Provision an email domain and sender address

1. Open the Communication Services resource and go to **Email > Domains**.
2. Fastest option: select **Add domain > Azure managed domain**. Azure provisions a
   domain like `xxxxxxxx-xxxx.azurecomm.net` with no DNS work.
3. Production option: add a **custom domain** and complete the SPF/DKIM verification
   records it shows you.
4. Open the domain and note the **MailFrom address**, for example
   `DoNotReply@xxxxxxxx-xxxx.azurecomm.net`. This is the sender the workflow uses.

## Step 3 - Copy the connection string

1. In the Communication Services resource, go to **Settings > Keys**.
2. Copy the **Primary connection string**. It looks like
   `endpoint=https://<resource>.communication.azure.com/;accesskey=...`.
3. Treat it as a credential: anyone with it can send mail through your ACS resource.

## Step 4 - Configure the GitHub repository

In the GitHub repository, go to **Settings > Secrets and variables > Actions**:

1. **Secrets** tab > **New repository secret**:
   - Name: `CASCADE_MERGE_ACS_CONNECTION_STRING`
   - Value: the connection string from Step 3.
2. **Variables** tab > **New repository variable**:
   - Name: `CASCADE_MERGE_ACS_SENDER`
   - Value: the MailFrom address from Step 2 (for example
     `DoNotReply@xxxxxxxx-xxxx.azurecomm.net`).
3. **Variables** tab (recommended):
   - `CASCADE_MERGE_DEFAULT_RECIPIENT` = a fallback mailbox that always receives
     notifications (used when the PR owner or runner has no mapping).
4. Optional: map GitHub logins to mailboxes in `email.recipients` in
   `.opencode/cascade-merge/config/cascade-merge.json`. The map is an explicit override —
   unmapped users are resolved automatically by
   `scripts/resolve-notification-recipients.ps1`, which tries in order: PR head
   commits (PR owner only) → author commits on this repo → public push events on
   any public repo → public profile email (GitHub `users.noreply.github.com` and
   bot addresses are skipped). The source used is logged as
   `cascade-merge:recipient-source=owner:<source>` / `runner:<source>`. Add a
   mapping when someone's commits use a `noreply` address, when they have no
   public GitHub activity at all, or when you want a different mailbox.

## Step 5 - Smoke-test the sender locally

With Node.js 20+ and repo dependencies installed (`npm ci`), run from the repo root:

```powershell
$env:ACS_EMAIL_CONNECTION_STRING = "<connection string from Step 3>"
$env:ACS_EMAIL_SENDER = "DoNotReply@xxxxxxxx-xxxx.azurecomm.net"

node .opencode/cascade-merge/scripts/send-cascade-email.cjs `
  --type workflow-end --status success `
  --subject "Cascade Merge SMOKE TEST" `
  --to "your.mailbox@example.com" `
  --run-id smoke-test --run-url "https://github.com/<owner>/<repo>" `
  --attach package.json
```

Expected results:

- The console shows `cascade-merge:acs-email=sent -> your.mailbox@example.com (1 attachment(s))`.
- The test email arrives in the target mailbox with the styled HTML summary and
  `package.json` attached.

To preview the HTML without sending, add `--dry-run --dump-html preview.html` (no
connection string needed).

## Step 6 - Verify end to end

1. In GitHub, run the **Cascade merge** workflow manually (**Actions > Cascade merge >
   Run workflow**) with `mode=run`. Manual runs have no PR context, so notifications go
   to the dispatching user (resolved through `email.recipients`) and the
   `CASCADE_MERGE_DEFAULT_RECIPIENT` fallback.
2. Confirm the workflow log shows `cascade-merge:azure-email=sent start` and
   `cascade-merge:azure-email=sent end(...)`.
3. Confirm the dispatching user receives the start and end emails, and that the end
   email includes the report snippet (and attachments). On `pull_request` triggers, the
   PR owner is emailed as well.

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Workflow log shows `cascade-merge:azure-email=skipped ... missing-config` | Secret `CASCADE_MERGE_ACS_CONNECTION_STRING` or variable `CASCADE_MERGE_ACS_SENDER` is not set | Add them in repository settings (Step 4) |
| Sender prints `cascade-merge:acs-email=failed` with an auth error | Connection string is wrong or rotated | Re-copy the primary connection string from **Settings > Keys** (Step 3) |
| Send fails with a sender/domain error | MailFrom address not provisioned or wrong | Check **Email > Domains > MailFrom addresses** (Step 2) and fix `CASCADE_MERGE_ACS_SENDER` |
| Email sent but a teammate did not receive it | Their login is not mapped and auto-resolution found nothing usable (commits use a `noreply` address, or they have no commits on this repo, no public push events, and a private profile email) | Add the login-to-mailbox mapping in `config/cascade-merge.json` (the map overrides auto-resolution); check the run log for `cascade-merge:recipient-source=runner:none` |
| No recipients resolved (`no-recipient` warning) | Neither PR owner nor runner is mapped and no fallback is set | Set variable `CASCADE_MERGE_DEFAULT_RECIPIENT` |
| Log shows `Attachments dropped after ACS 10 MB reject` | Report/conflict logs exceeded the ACS 10 MB payload limit | Nothing to do: the email is re-sent without attachments by design; full files remain in the run artifacts |
| Workflow fails at `node @sendArgs` with `Cannot find module '@azure/communication-email'` | Dependencies not installed on the runner | The workflow runs `npm ci` when `package.json` exists; make sure `@azure/communication-email` stays in `devDependencies` |

## Notes

- Email delivery never blocks the merge: notification steps warn and continue on any
  failure, so a broken email setup cannot fail a cascade run.
- Attachments are capped at a safe budget (~7 MB before base64) and the sender
  automatically retries without attachments if ACS rejects the message for exceeding
  its 10 MB payload limit.
- Local workstation runs are unaffected: they still use the script's Outlook/SMTP path.
