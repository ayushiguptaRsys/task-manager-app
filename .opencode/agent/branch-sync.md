---
description: Sync merged main-branch changes into in-progress release and child branches. Use when asked to run, resume, or freshly start branch-sync.
mode: primary
---

# Branch sync plan

\*_Goal:_ When approved code is merged into the configured root branch (`mainBranch`), update in-progress release/parent branches with `mainBranch`, then update each release's in-progress child branches. No extra PRs. Never push to `mainBranch`. No hand-maintained branch list.

Current values for your repo (root branch, release prefix, excludes, dry-run, prompts) live in `.opencode/branch-sync/config/branch-sync.json`.

**Automatic trigger.** `.github/workflows/branch-sync.yml` processes every update to the configured `mainBranch`, including merged PRs and direct pushes. Updates to other branches are ignored. `workflow_dispatch` also allows a manual run from the GitHub Actions page.

**How to run manually:** in OpenCode, ask: **run branch-sync**. OpenCode must execute `.opencode/branch-sync/scripts/branch-sync-supervised.ps1` (do not search files, do not spawn a subagent). It runs `branch-sync.ps1` and, if that dies unexpectedly (crash, kill, error), restarts it with `-Resume` by itself (up to 3 attempts, 30 s / 60 s waits). It does **not** retry when the run finished with failed branches (exit 7), when another run is active (exit 3), or when a person pressed Ctrl+C. You can also run either script from a terminal; `branch-sync.ps1` alone does no automatic restart.

**Command time limit (important):** a sync runs for minutes (tests run once per changed branch), longer than the shell tool's default timeout. Run the script **once**, with the shell tool `timeout` set to the number `3600000` (milliseconds, 60 minutes; a number, not a string). If the tool still times out, do **not** start the script again and do not inspect or kill processes: report that it timed out and tell the person to run **resume branch-sync**. Exit code 3 means another run is already active; report it and stop.

**Resume in OpenCode:** if a run was interrupted, ask **resume branch-sync**. OpenCode must run the same script with `-Resume`. (Plain **run branch-sync** also works: it asks "resume?" when it finds a saved run.) Ask **run branch-sync fresh** to run it with `-Fresh` (discard the saved run). Never delete `.opencode/branch-sync/state/` by hand to "fix" a stuck run; use `-Fresh`.

- `"dryRun": true` → preview only. **No tests, push, comments, or prompts** with the repository's current prompt settings.
- `"dryRun": false` → merge, test, and push automatically with the repository's current prompt settings. Conflicts are resolved automatically in the background.

**`dryRun` belongs to the person, not the agent.** The agent never edits that flag — not to `true`, not to `false`, not temporarily, not "just for this run", not to make a requested real run possible. It changes only when the person changes it or explicitly tells the agent to change it. If a real run is requested while the config says `"dryRun": true`, the agent reports that the config blocks it and stops; it does not touch the file. There is no command-line or environment override: the script forces dry-run whenever the config says `true`, so editing the config is the only way to change the mode, and that edit is the person's.

---

## Current branching model

1. `mainBranch` holds production-ready code.
2. When a new module starts, we cut a **release** (parent) branch from `mainBranch`. With `allowBranchRelation: false` its name must start with `releasePrefix`; with `true` any name works (relations come from the PR graph).
3. Developers cut **child** branches from that release and open PRs **into it** (draft is enough).
4. When the release is approved, a **person** opens a PR to `mainBranch` and merges it. That is the only way `mainBranch` changes.

Backup branches (names starting with any configured `skipPrefixes`, for example `Backup`) are not part of this plan.

---

## Flow

When someone merges an approved PR into `mainBranch`:

1. GitHub Actions starts the sync workflow after `mainBranch` is updated (or a person starts it manually).
2. List open GitHub PRs. If that listing fails, **stop. Change no branches.**
3. Find in-progress releases and their children (rules below).
4. Print the full plan to the run log. The current configuration does not pause for confirmation.
5. **Recursive parallel sync:** automatically identify top-level parents from the PR graph, merge those from `mainBranch` at the same time (cheap git worktrees), then process each level of children in parallel from its direct parent. Continue downstream only when a parent updated successfully or was already up to date. A failure blocks only that branch's descendants; sibling branches continue.
6. Existing developer PRs are not replaced. Unless `skipComments` is true, comment on that PR that the branch was updated. They pick up commits because the branch was pushed.
7. Every run writes the report: **merged/pushed**, conflicts (with file list), tests failed (with output), and push failures — on both success and failure runs.

Never force-push. Never open a sync PR. On a conflict, resolve automatically only when nothing is lost (changes on different lines); never pick one side over the other. Otherwise log the branch, source, files, conflicting lines, and reason to `.opencode/branch-sync/conflict-logs/<YYYY-MM-DD>/conflicts-<HH-mm-ss>.log`, leave that branch unchanged, and continue syncing unrelated branches. Conflict handling does not show a popup.

```mermaid
flowchart TD
  mainUpdated[Person merges an approved PR into mainBranch]
  manualRun[A person runs the sync script]
  listPrs[List open GitHub PRs]
  listFail[Stop. Change no branches]
  findBranches[Find in-progress releases and children]
  mergeRelease[Merge mainBranch into that release]
  testRelease[Run tests]
  pushRelease[Push the release]
  mergeChild[Merge that release into each in-progress child]
  testChild[Run tests]
  pushChild[Push the child]
  stopNode[Do not push. Stop. Comment on the existing PR]

  mainUpdated --> manualRun
  manualRun --> listPrs
  listPrs --> listFail
  listPrs --> findBranches
  findBranches --> mergeRelease
  mergeRelease --> testRelease
  testRelease --> pushRelease
  testRelease --> stopNode
  mergeRelease --> stopNode
  pushRelease --> mergeChild
  mergeChild --> testChild
  testChild --> pushChild
  testChild --> stopNode
  mergeChild --> stopNode
```

---

## How release and child branches are found

**Top-level parent (in progress)** — a branch is a root when it has an open PR into `mainBranch`. Nested parent branches are discovered from open PRs into them; branch names are ignored when `allowBranchRelation: true` (default). With `allowBranchRelation: false`, the configured `releasePrefix` still determines eligible top-level branches.

Finished releases with no open PRs are skipped. Names starting with any configured `skipPrefixes` (for example `Backup`) and anything excluded (see **Exclusions** below) are skipped.

### Discovery mode — `syncMode`

`syncMode` in the config chooses how candidates are found:

| Value               | What is synced                                                                                  |
| ------------------- | ----------------------------------------------------------------------------------------------- |
| `pr-only` (default) | Only branches reachable from open PRs (the PR graph).                                           |
| `prefix-only`       | Only branches whose name starts with `releasePrefix` — no PR needed.                            |
| `both`              | The union of the two: PR-derived branches **plus** every `releasePrefix` branch, de-duplicated. |

In `prefix-only` and `both`, a top-level branch is any `releasePrefix` branch whose parent (by git ancestry) is `mainBranch`; its children are the other matching branches that descend from it. Discovery needs no list of branch names — neither in `targets`, on the command line, nor in the config. This is why `targets` can stay empty for normal operation.

A branch found by prefix **needs no pull request and no child** to be synced: it is in progress by definition, so it is merged, tested and pushed like any other release. Its children are found from git history (`merge-base`) rather than from PRs, and each child is updated from its direct parent. A branch that descends from two unrelated parents is left unattached and logged as `ancestry-ambiguous`.

`releasePrefix` may be written with or without the trailing wildcard — `"Release-*"` and `"Release-"` mean the same thing and both match `Release-Foo`. (A literal `"Release-*"` used to be pasted into `"$prefix*"`, becoming `Release-**`; that was a bug and is fixed.)

In `pr-only` mode a branch with no PR is never touched. That is unchanged and intentional.

**Child** — open PR (including draft) whose **base** is its direct parent branch. This relation is followed recursively, so grandchildren receive updates from their parent, not directly from the root. Siblings are processed in parallel at each depth; PR creation order remains available for plan display.

**Generic config (optional):** `mainBranch` and `releasePrefix` are not required. `mainBranch` is auto-detected when omitted (from `origin/HEAD`, then the remote's default `HEAD`, then `main`/`master`/`develop`). `releasePrefix` only matters when `allowBranchRelation: false`. By default (`allowBranchRelation: true`) the script trusts the PR graph completely — a branch is a parent if a PR targets it or a PR from it targets `mainBranch`, regardless of the branch name. Set `allowBranchRelation: false` to switch to branch-name discovery: a parent must start with `releasePrefix`, and PRs targeting `mainBranch` from non-`releasePrefix` names are reported as wrong-base. Example: with `mainBranch: "final"` and `allowBranchRelation: true`, a PR `test → final` makes `test` a release, and a PR `child → test` makes `child` its child.

**Skip and report, do not push**

- Same branch has open PRs into **two different releases**
- Open PRs that look like module work but target `mainBranch` instead of a `releasePrefix` branch (listed in the summary; a person fixes the PR base)
- With `allowBranchRelation: false`, names that contain `releasePrefix`-like text but do not start with `releasePrefix` (warn in the summary; do not guess)

Opening a PR into the release when work starts is enough. No JSON list of branches is needed for normal operation.

---

## Exclusions

Four layers, applied in this order, decide what is skipped. A skipped branch is never merged into and never pushed.

**1. `skipPrefixes` (config)** — any branch whose name starts with one of these is skipped. Default: `["Backup"]`.

**2. `exclude` / `excludePatterns` / `excludePRs` (config)** — in `config/branch-sync.json`:

- `exclude`: exact branch names.
- `excludePatterns`: wildcard patterns (`*` and `?`), e.g. `"*-temp"`, `"WIP-*"`.
- `excludePRs`: PR numbers whose branches are ignored during discovery (never a release, never a child).

**3. `.opencode/branch-sync/exclude-branches.txt`** — one rule per line; `#` comments and blank lines are ignored. A line containing `*` or `?` is treated as a wildcard pattern, anything else as an exact branch name. Merged into `exclude`/`excludePatterns` at startup.

```text
# exact names
Release-Legacy
old-feature

# wildcard patterns
*-temp
WIP-*
```

**4. `.opencode/branch-sync/exclude-prs.txt`** — one PR number per line; comments and blanks ignored; non-numeric lines are dropped. Merged into `excludePRs` at startup.

Both files are optional. If absent, only the config lists apply. Each run logs what was loaded (`branch-sync:exclude-branches=...`, `branch-sync:exclude-patterns=...`, `branch-sync:exclude-prs=...`), so a typo in the file is visible in the log.

---

## Reports

Every run writes a report containing successes, skipped branches and PRs, conflicts (with file list), test failures (with output) and push failures (with reason).

- **Tracked report** — one rolling file (`reportFile`, default `branch-sync-report.md`) keeping the last `reportHistory` runs (default 20).
- **Date-wise reports** — set `"reportDateWise": true` to write one file per run into a date folder instead: `.opencode/branch-sync/reports/<YYYY-MM-DD>/branch-sync-report-<HH-MM-SS>.md`. Nothing is overwritten, so the full history is kept and easy to browse by day. The rolling file is not written while this is on.
- **Session report** — `sessionReportFile` (append-only; empty string disables it).
- **Live summary** — `branch-sync-live-summary.md` is rewritten as each branch finishes, so a run that dies still shows what completed.

### Email notifications (conflict and run summary)

Optional and off by default (`email.enabled: false`). When enabled, branch-sync sends two kinds of mail:

- **Conflict email** — sent immediately when a merge conflict cannot be resolved automatically. It goes to the developer of that branch with the conflict reason, the files, the fix-by-hand commands, the run summary, and the conflict log and a summary-report snapshot attached.
- **Run summary email** — sent once at the end of a run that handled at least one branch (and on a crash). It goes to the developers involved — everyone who received a conflict email, plus the PR author (or branch/default recipient) of each updated, conflicted, test-failed, push-failed or errored branch — with the complete run summary in the body and the run report attached. On a resume, the summary is sent once per run and status, so a crash summary and the later complete summary are separate. Controlled by `email.sendSummaryReport` (default `true`).

Recipient lookup order (used for both kinds; the PR/branch author comes first):

1. `email.recipients["<branch>"]`
2. `email.recipients["<github login>"]` (the PR author / branch owner)
3. `<github login>@<email.domain>` (the PR author / branch owner)
4. earliest commit author unique to `origin/<branch>` (a branch with no PR; approximates its creator; bot addresses ignored)
5. last commit author of `origin/<branch>` (bot addresses such as `github-actions[bot]` are ignored)
6. `email.defaultRecipient`

GitHub does not record the literal branch creator, so the script uses the **PR author** as the stable branch owner. A branch without a PR (prefix-only mode) falls back to the person who made its first unique commit, then to the last commit author, and finally to `email.defaultRecipient`. With `defaultRecipient` set, there is always a recipient, even for a branch with no PR.

Settings are resolved dynamically when left empty, so nothing has to be hardcoded:

1. `from` — `email.from`, then `BRANCH_SYNC_EMAIL_FROM`, then `email.credentialUser`, then the repo's `git config user.email` (bot addresses ignored).
2. `credentialUser` — `email.credentialUser`, then the resolved `from`.
3. `smtpHost` — `email.smtpHost`, then `BRANCH_SYNC_SMTP_HOST`, then the sender domain's MX record (for example Microsoft 365 MX → `smtp.office365.com`).
4. `domain` — `email.domain`, then the sender address domain.
5. Recipients — dynamic as described above; `recipients`, `domain`, and `defaultRecipient` are optional.

**Extra recipients (`email.cc`):** `email.defaultRecipient` holds exactly one address. To notify several people in addition to the developer, set `email.cc` to a JSON array of individual addresses, for example `"cc": ["lead@company.com", "qa@company.com"]`. These addresses are CC'd on **every** conflict email and **every** run-summary email, next to the resolved developer/owner; duplicates and addresses already in the `To` list are removed automatically, and invalid entries are ignored (logged as `branch-sync:email-cc=...` when loaded). A single distribution/group address in `defaultRecipient` also reaches many people without listing them.

The password is never derived; it is read from the environment variable named by `credentialPasswordEnv` (default `BRANCH_SYNC_SMTP_PASSWORD`). In GitHub Actions that value comes from the `BRANCH_SYNC_SMTP_PASSWORD` repository secret, and the optional sender/host overrides come from the `BRANCH_SYNC_EMAIL_FROM` / `BRANCH_SYNC_SMTP_HOST` repository variables.

**No-password fallback (local Windows only):** when SMTP has no usable host/sender or no password, the script sends through the signed-in **Outlook** profile via COM. It uses Outlook's default account as the sender, so no SMTP host, user, or password is needed. Outlook may show a security prompt ("A program is trying to send an email on your behalf"); if it blocks the send, the failure is logged as a warning. This path is not available in GitHub Actions.

Rules:

- Dry-run never sends email.
- A failed send is a warning only: it never fails the run, never changes the branch result, and never blocks other branches.
- Duplicate conflict emails are suppressed per branch/source on resume. Duplicate summary emails are suppressed per run and status. Successful sends are recorded in `.opencode/branch-sync/state/run-state.json`.
- `email.attachReport: false` sends only the conflict log for a conflict; the summary email is sent without attachment (its body still contains the full summary).
- The summary email is skipped when the run handled no branches (nothing to sync), so a no-op trigger does not send mail.

**Optional override — `targets` (no-PR / test runs):** when `targets` is set in `.opencode/branch-sync/config/branch-sync.json`, the plan comes **only** from that list. PR discovery is ignored, so real PRs are never touched, and no comments are posted because children have no PR number. Use it for testing or repositories where PR metadata cannot be used; leave `targets` empty for normal PR-driven operation. Two target-list forms are supported:

- **Explicit:** a list of `{ "release": "...", "children": ["..."] }` — you name release and children directly.
- **Flat (no-PR auto-inference):** a plain list of branch names, e.g. `["Release_X", "Child1", "Grandchild1"]`. The script figures out the parent–child relation itself from git history (`merge-base` ancestry): top-level branches (no listed ancestor) become roots, and every other branch is assigned to its nearest listed ancestor. The recursive sync then updates each level from its direct parent. Branches that don't exist on the remote are skipped; `mainBranch` itself is refused from the list.

---

## Two steps

**Step 1.** For each top-level in-progress parent: merge `mainBranch` → test → push.

**Step 2.** For each successfully updated parent, process its direct children in parallel: merge parent → test → push. Repeat recursively for each successful child.

Skip if already up to date. No empty merge commits.

If a release fails, do not update its children. Then continue with the next release.

---

## `mainBranch` is permission-only (two layers)

This script **reads** `mainBranch` so it can update release and child branches with that code. It never **writes** `mainBranch`.

**Two layers** means two locks. One mistake must not be enough to change production.

- **Layer 1 — the script.** It will not merge into or push any target whose name equals `mainBranch`.
- **Layer 2 — GitHub.** `mainBranch` stays protected: a PR and an approval are required. The person running the script **cannot** push `mainBranch` directly, and neither can the script. Even if the script had a bug, GitHub would still block it.
- The script pushes only to release branches and to children that currently have an open PR into a release. It never targets `mainBranch`.
- The only way `mainBranch` changes is what we already do: a person opens a PR **into `mainBranch`**, and a person approves it.
- The current automatic configuration sets `promptBeforeRun` and `promptBeforePush` to `false`, so no terminal interaction is required. The script still never targets `mainBranch`.

---

## When a merge conflicts

When a merge conflicts, the script resolves it only when no change from either side is lost:

- Only one side really changed the file (or both made the same change): that version is kept.
- Both sides changed the same file but on different lines (including neighbouring lines Git reports as a conflict): both changes are combined.

Everything else is **never** picked automatically: the same line changed differently on both sides, add/add with different content, modify/delete, rename/rename, rename/delete, and file/folder name clashes. The merge for that branch is aborted, the branch is left unchanged (and its child branches are skipped), and the run continues with unrelated branches.

Every conflict, resolved or not, is written to a date-wise log: `.opencode/branch-sync/conflict-logs/<YYYY-MM-DD>/conflicts-<HH-mm-ss>.log` (one file per run). Each entry has a timestamp, the branch and source, the type of each conflicted file, and for content conflicts the line number and the branch / source / original text of each conflicting block, plus the commands to fix it by hand. No conflict popup is shown. The normal test and push-approval steps apply after successful resolution; dry-run does not push. When `email.enabled` is true, an unresolved conflict also emails the developer (see **Conflict email**).

## When it must stop (do not push that branch)

- Merge **conflict** that cannot be resolved automatically
- **Tests fail** (the configured `testCommand`; this repository uses `npm run build`)
- Remote branch moved since fetch
- Push rejected (including branch protection)
- Child belongs to two releases

Then: leave that branch unchanged, **fail the sync run** (red) if any branch failed, **comment on the existing PR** (unless `skipComments` is true), and **continue the other branches**. A conflict on one branch does not stop unrelated branches. When email is enabled, the developer is also emailed about the conflict, and the run summary report is emailed to the developers involved at the end of the run.

If **listing PRs fails**: stop the whole run. Do not update releases while children cannot be found.

If the **pre-run prompt is declined**: clean exit, zero branch changes, declined run recorded in the report.

If the script **times out**: the run is red. Next run continues (already-updated branches are skipped).

**Interrupted or crashed runs (safe to stop at any time):**

- A release that already contains its source counts as OK (not a failure), so its children still sync on the next run. Example: a run pushed the release, then died before the children; the next run skips the release and updates the children.
- An **unexpected error** on one branch is recorded as `ERROR` (with the message in the report), that branch is left unchanged, and the other branches keep syncing. The run is red.
- Your uncommitted work is protected. When the script stashes your changes it saves the original branch and stash to `.opencode/branch-sync/state/recovery.json`. A clean exit or Ctrl+C restores everything. If the process was killed, the **next run restores your branch and stash first**.

**Resume (continue where it stopped):**

- Progress is saved to `.opencode/branch-sync/state/run-state.json` (written atomically) after each step of each branch: merged, tested, approved, pushed. Each finished merge is also kept as a git ref `refs/branch-sync/<runId>/<branch>`, so a merge (and any conflict resolution) is never redone.
- Start the script again after a stop, crash or kill. If a saved run exists it asks "resume?". Use `-Resume` to answer yes without the question, or `-Fresh` to discard the saved run and start over.
- On resume the saved base and source commits are checked against `origin/*`. If the remote moved, that branch's saved work is dropped and it is merged again.
- Tests that already passed are reused only if the tested commit is exactly the current merge commit. A saved push approval is reused only on `-Resume` and only for that same commit (`reuseApprovalOnResume`, default `true`; set `false` to always ask again).
- A branch that was skipped at a conflict is asked again on resume.
- Branches resume independently. One branch that fails, errors, or times out never stops the others.

**Run lock:** `.opencode/branch-sync/state/run.lock` stops two runs from working at once (exit code 3). A lock whose process is gone is taken over automatically.

**Timeouts (stuck steps):**

- Tests: `testTimeoutMinutes` (default 30). The whole process tree is killed and the branch is reported as test-failed.
- Merges: `mergeTimeoutMinutes` (default 10). The merge and everything it started (hooks, drivers) are killed; the branch is reported as an error and left unchanged.
- Git network calls abort when the transfer stalls, and GitHub API calls time out after 60 seconds.
- `npm ci` has no timeout.

**Exit codes:** 0 ok, 7 one or more branches failed, 1 crash or guard, 3 another run is active.

**Known limits:** there is no separate heartbeat (liveness is process id plus start time). Temp worktrees (`%TEMP%\branch-sync-wt-*`) can remain after a hard kill and can be deleted by hand. Ctrl+C is covered by cleanup code that was not run automatically; test it by hand.

---

## Automated resume tests

`.opencode/branch-sync/tests/run-resume-tests.ps1` runs the real script against a throw-away local bare remote and clone (no GitHub, no network; the temp folder is deleted afterwards).

```powershell
powershell -NoProfile -File .opencode\branch-sync\tests\run-resume-tests.ps1            # all 40 scenarios
powershell -NoProfile -File .opencode\branch-sync\tests\run-resume-tests.ps1 -List      # list them
powershell -NoProfile -File .opencode\branch-sync\tests\run-resume-tests.ps1 -Only crash-,stuck-merge
```

Scenarios cover: a hard kill at each step (after merge, after test, before/after approval, after push, a child branch), a moved remote, the run lock, a stuck test and a stuck merge, an uncommitted-work recovery, one branch throwing or failing tests while others continue, conflict resume, a corrupt state file, `-Fresh`, the resume question, a declined plan, dry-run, the `mainBranch` guard, and a real process kill. Each checks that the remote ends correct, nothing is pushed twice, and no stash, merge, lock, state file or stray process is left.

Test hooks (environment variables, for the test runner only): `BRANCH_SYNC_OFFLINE`, `BRANCH_SYNC_TEST_CMD`, `BRANCH_SYNC_ANSWERS`, `BRANCH_SYNC_CRASH_AT`, `BRANCH_SYNC_THROW_AT`, `BRANCH_SYNC_TEST_TIMEOUT_SEC`, `BRANCH_SYNC_MERGE_TIMEOUT_SEC`.

**Manual checks the runner cannot do:** (1) press Ctrl+C mid-run, then confirm your branch and stash are restored and a rerun resumes; (2) kill the PowerShell window mid-run and rerun; (3) one real run against GitHub on a disposable `Release_TestSync`.

---

## Guardrails

1. Never push, merge into, or rewrite `mainBranch`. Protection + script.
2. Never force-push to a release or child. Merge commit only.
3. Auto resolve uses git 3-way / `git merge-file`. If any overlap remains, abort the merge, log the conflict, and leave that branch unchanged; never pick one side. Never push a merge that is still in progress.
4. Push only after tests pass on that merge.
5. The workflow processes only updates to `mainBranch`. Updates to release or child branches are ignored, and pushes made with `GITHUB_TOKEN` do not create a trigger loop.
6. This script only updates git branches. It does not deploy.
7. Fail the run if anything conflicted, failed tests, or failed to push. Comment on the existing child PR, or on the release PR to `mainBranch`.
8. Run summary and report on **every run**, success or failure: merged/pushed, skipped, conflicts (with file list), tests failed (with output), push failed (with reason), wrong PR base, bad name.
9. Pause switch. Dry-run first. One real release, then the rest. **`dryRun` is the person's switch, not the agent's:** never change it to enable or disable a run. With `"dryRun": true` in the config the script forces a preview (no tests, no pushes) and the agent cannot override that from the command line; a real run needs the person to set `"dryRun": false` themselves. A request for a real run while the config says `true` is answered with "the config is in dry-run — change it if you want the real run", not by editing the file.
10. **No automation prompts:** `promptBeforeRun=false` prints the plan without stopping, and `promptBeforePush=false` pushes automatically after tests pass.
11. No secrets in the script. The person runs it with their own GitHub credentials, and protected `mainBranch` blocks any direct push.
12. **Tracked report:** every run updates a single "Branch Sync Report" issue (or local `branch-sync-report.md` when `reportFile` is set) visible to the whole team (last N runs). Successes and failures are shown: which branches were merged/pushed, which conflicted (file list), which failed tests (output), and which failed to push (reason) — so nobody misses a failed branch. In addition, every run is **appended** to an append-only local session report (`branch-sync-session-report.md`, configurable via `sessionReportFile`; set it to an empty string to disable) that keeps the full history of all runs — successes, failures, declined prompts, and crashes — beyond the tracked report's last-N window. **Live summary:** `.opencode/branch-sync/branch-sync-live-summary.md` is rewritten as each branch finishes (pushed, skipped, conflict, test fail, crash). If the agent dies mid-run, that file still shows what already completed.
13. **Conflict and summary email are opt-in.** The agent never enables `email.enabled`, edits SMTP settings/recipients, or invents addresses; a person configures them. When enabled, an unresolved conflict emails the developer immediately, and every run that handled a branch also emails the run summary report to the developers involved (`email.sendSummaryReport`, default `true`). The SMTP password is read from the environment secret, never stored in the script or config.

---

## Automatic and manual runners

GitHub Actions runs `.opencode/branch-sync/scripts/branch-sync-supervised.ps1` automatically. A person can still run the same script from a local clone when needed.

- **When:** automatically after each update to `mainBranch`, or manually through `workflow_dispatch`
- **What:** run `.opencode/branch-sync/scripts/branch-sync-supervised.ps1` in Actions or locally
- **Permissions:** the workflow `GITHUB_TOKEN` reads PRs and pushes release/child branches; repository rules can still reject those pushes
- **Loop:** the workflow ignores updates whose branch is not the configured `mainBranch`

GitHub Actions uses its repository token; a local run uses the person's credentials. `mainBranch` stays protected, and the script also refuses to target it. A denied child-branch push must be red, not silent.

---

## What this includes

1. Tiny config — pause switch, discovery mode (`syncMode`), exclusions (`exclude`, `excludePatterns`, `excludePRs`, plus `exclude-branches.txt` / `exclude-prs.txt`), `mainBranch`, `releasePrefix`, test command (`testCommand`; set `useTestCommand: true` to run it instead of the built-in Jest 29 runner), prompt switches (`promptBeforeRun`, `promptBeforePush`), report options (`reportDateWise` for per-run date folders), optional conflict and run-summary email (`email`; disabled by default)
2. `.opencode/branch-sync/scripts/branch-sync.ps1` — discover, merge, test, push, comment, summary, tracked report
3. GitHub Actions trigger after a PR merge to `mainBranch`, plus a manual workflow trigger
4. GitHub protection on `mainBranch` so the script cannot push it
5. A "Branch Sync Report" issue that is created once and updated on every run

**Portable to other repos:** branch naming is fully config-driven. Set `mainBranch`, `releasePrefix`, `skipPrefixes`, `allowBranchRelation`, and `exclude` in `.opencode/branch-sync/config/branch-sync.json`. The name-warning check is derived from `releasePrefix`, and the skip prefixes replace the old hard-coded `Backup*` pattern, so the script contains no project-specific branch names.

---

## What this will not do

- Push to `mainBranch`
- Open extra PRs
- Leave a merge in progress on the remote
- Skip the rest of the wave because one branch conflicted
- Push when tests fail
- Update a child with no open PR into its release
- Update a finished release with no open PRs
- Replace human review of feature PRs (unit tests are not full QA)

---

## Limits that remain

- Developers with local unpushed commits must **pull** after a sync. They must not force-push over the merge.
- `npm run build` and unit tests can pass while a feature is still wrong. Feature PRs still need a person.
- A child PR aimed at the wrong base is only **reported**. A person must retarget it.

---

## Testing before it is enabled

1. Disposable release (for example `Release_TestSync`) and two children with **open PRs into that release**. Dry-run first.
2. Commit on the source branch: reaches the release, then both children. No new PR.
3. Run again: no extra merge commits.
4. Existing child PR gets new commits and a comment. No second PR.
5. Conflict: automatic three-way resolution runs without prompts. If it still cannot resolve, the branch remains unchanged, the failure is logged, and unrelated branches continue.
6. Test failure: that branch is not pushed; the Action is red.
7. Confirm the job **cannot** push `mainBranch`.
8. Confirm release/child pushes do not start the Action again.
9. Confirm PR-list failure stops the job with no branch changes.
10. Confirm a child with two release PRs is skipped.
11. Confirm the automatic run shows no plan, push, conflict, or resume prompts.
12. Then one real non-critical release. Enable the rest after that works.

---

## Success

- In-progress releases get `mainBranch`; in-progress children get that release.
- `mainBranch` is never pushed by this sync (script + GitHub protection).
- No extra PRs. Existing PRs update and get a comment.
- Conflict skipped or not resolvable: that branch unchanged, run is red, PR commented. Other branches in the wave still continue.
- Other releases still continue.
- Repeat runs are safe. Only updates to `mainBranch` are processed, so child updates do not create a trigger loop.
- Cannot list PRs: nothing is pushed.
