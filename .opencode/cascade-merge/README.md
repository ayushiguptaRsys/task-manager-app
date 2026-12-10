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

When new code goes into `main`, this tool copies it into every release branch that people are still working on. Then it copies each release branch into its child branches.

You start it with one command, and it does all the merging, testing and pushing for you. It never asks you any questions while it runs. See [section 5.1](#51-when-it-runs) for how to start it.

The tool is careful. It never changes `main`, and it tests every branch before it pushes it to GitHub. See [section 14](#14-safety-rules) for all the safety rules.

### What you need on your computer

You don't need to change any Windows setting, and you don't need admin rights. You need:

| What | Why | How to get it |
| ---- | --- | ------------- |
| Windows | The tool is written in Windows PowerShell, which comes with Windows. | Already there. |
| Git, signed in to GitHub | To merge and push the branches. | Install [Git for Windows](https://git-scm.com/download/win). Then run `git pull` once in this repo and sign in when asked. |
| Node.js (includes npm) | To run the test command on each branch. | Install it from [nodejs.org](https://nodejs.org). |
| OpenCode | To start the tool by asking the agent. Optional: you can run the command in [section 3.1](#31-what-to-run) yourself. | Your team's normal setup. |
| Outlook, signed in | Only for emails. Without it, the run still works and only the emails are skipped. | Your normal work Outlook. |

You don't need to check these yourself. At the start of every run, the tool checks Git, Node.js/npm and the GitHub login. If something is missing, it stops before it changes anything and tells you what to install (end code `8`).

---

## 2. Words used here

| Word               | Meaning                                                                           |
| ------------------ | --------------------------------------------------------------------------------- |
| **Repo**           | The project folder with all the code and its history.                             |
| **Branch**         | A separate copy of the code, where people can work without changing other copies. |
| **`main`**         | The main branch. It has the final, live code.                                     |
| **Release branch** | A branch for one module. It is made from `main`.                                  |
| **Child branch**   | A branch made from another branch.                                                |
| **Parent branch**  | A branch that has child branches.                                                 |
| **Commit**         | One saved change in a branch.                                                     |
| **PR**             | Pull request. A request to add the changes from one branch into another branch.   |
| **Draft PR**       | A PR that is not ready for review yet.                                            |
| **Merge**          | Add the changes from one branch into another branch.                              |
| **Push**           | Send a branch from your computer to GitHub.                                       |
| **Pull**           | Get the newest version of a branch from GitHub.                                   |
| **Force-push**     | A push that deletes the other changes on GitHub. It is dangerous.                 |
| **Conflict**       | Two branches changed the same line in different ways.                             |
| **Run**            | One full use of the tool, from start to end. One run updates many branches.       |
| **Agent**          | The AI helper (OpenCode) that starts the tool for you.                            |
| **Workflow**       | A list of steps that GitHub runs by itself.                                       |

---

## 3. Rules for the agent

The OpenCode agent's instructions are in `.opencode/agent/cascade-merge.md`. In short:

### 3.1 What to run

| If the person says          | The agent runs                                                                                                            |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| **run cascade-merge**       | `powershell -NoProfile -ExecutionPolicy Bypass -File .opencode/cascade-merge/scripts/cascade-merge-supervised.ps1`         |
| **resume cascade-merge**    | `powershell -NoProfile -ExecutionPolicy Bypass -File .opencode/cascade-merge/scripts/cascade-merge-supervised.ps1 -Resume` |
| **run cascade-merge fresh** | `powershell -NoProfile -ExecutionPolicy Bypass -File .opencode/cascade-merge/scripts/cascade-merge-supervised.ps1 -Fresh`  |

`-ExecutionPolicy Bypass` lets the scripts run on computers where Windows blocks PowerShell scripts by default. It applies only to that one command and changes no setting on the computer.

These are not three different jobs. The tool decides what to do from its saved progress:

- **run** and **resume** do the same thing. If a previous run was interrupted, both continue it; if there is nothing to continue, both start a new run. Use **resume** after a crash, Ctrl+C or the 60-minute timeout; it is the clearer wording, not a different mode.
- **fresh** is the only one that ignores the saved progress. Use it only when you want the tool to recheck every branch instead of reusing what the last run finished. It never undoes anything already pushed to GitHub.

The agent never runs it again by itself after it ends. If the 60-minute shell timeout runs out, it asks you to say **resume cascade-merge**.

### 3.2 Don't change the settings

The agent doesn't change `.opencode/cascade-merge/config/cascade-merge.json` unless you clearly ask for that exact change. Only a person turns `email` on or off. These settings decide whether real branches change and whether real people get emails.

---

## 4. Our branches

1. `main` has the live code. Nobody can push to it directly. Every change needs a PR, and someone must approve the PR.
2. For a new module, someone makes a **release branch** from `main`.
3. Developers make **child branches** from the release branch. Each child branch has a PR into the release branch. A draft PR is fine.
4. When the release is ready, someone merges it into `main` with a PR.

A child branch can have its own child branches too.

---

## 5. How it works

### 5.1 When it runs

**Right now:** start it by hand on your computer. Ask the agent to **run cascade-merge** (see [section 3](#3-rules-for-the-agent)).

**Later (not working yet):** GitHub will start the tool by itself every time a PR is merged into `main`. You won't need to type or click anything. The workflow file is ready, but GitHub runs a workflow only when the file is on `main`. To turn it on:

1. Merge these into `main`:
   - `.github/workflows/cascade-merge.yml` (the workflow)
   - `.opencode/cascade-merge/` (the scripts, the settings and the skip lists)
2. Set up email for GitHub runs (see [section 12.3](#123-how-emails-are-sent)). Without this, GitHub runs send no emails.

After that, you can also start it by hand on the GitHub website: open the repository, click the **Actions** tab, click **Cascade merge** in the left list, then click **Run workflow**. Only people who can push to the repository see this button.

### 5.2 Steps

1. Ask GitHub for the list of open PRs. The tool does this in every `syncMode` (`pr-only`, `prefix-only` and `both`):
   - In `pr-only` and `both`, it uses the list to find branches.
   - In `prefix-only`, it uses the list to skip branches that have a PR.

   If GitHub doesn't send the list, the tool stops and changes nothing.
2. Find the branches to update. See [section 6](#6-how-it-finds-branches).
3. Show the list of branches it will update, in order. You can see this list in the terminal, or on the GitHub Actions page.
4. Update each release branch: **merge** `main` into it, **test** it, then **push** it.
5. Update each child branch in the same way, but merge its parent branch instead of `main`. Keep going down, one level at a time.
6. Write a report and send the emails.

If a branch already has the newest code, the tool skips it.

If a branch fails, see [section 9](#9-when-something-goes-wrong).

### 5.3 Picture

```mermaid
flowchart TD
  start[A person starts it, or a PR is merged into main]
  find[Find branches, using syncMode]
  stop[GitHub didn't send the PR list. Stop. Change nothing]
  merge[Merge]
  test[Test]
  push[Push]
  children[Go to its child branches]
  fail[Keep this branch as it was. Skip its child branches]
  report[Write report and send emails]

  start --> find
  find -- failed --> stop
  find -- ok --> merge
  merge -- conflict --> fail
  merge -- ok --> test
  test -- failed --> fail
  test -- passed --> push
  push -- failed --> fail
  push -- ok --> children
  children --> merge
  fail --> report
```

---

## 6. How it finds branches

You don't need to keep a list of branches. The tool finds them by itself.

### 6.1 Using PRs (what we use)

The tool looks at each open PR. A PR goes **from** one branch **into** another branch. That tells the tool which branch is the parent and which is the child.

| What the tool sees | What it means |
| ------------------ | ------------- |
| Branch `A` has an open PR into `main`. | `A` is a **release branch**. |
| Branch `B` has an open PR into `A`. | `B` is a **child branch** of `A`. `A` is its **parent branch**. |
| Other PRs go into branch `A`, but `A` has no PR of its own. | `A` is still a **parent branch**, and it is updated. |
| Branch `C` has no PR, and no PR goes into it. | The tool doesn't know about `C`. It is **not changed**. |
| Branch `A` had a PR, but that PR was closed or merged. | The work on `A` is finished. `A` and its child branches are **skipped**. |

**One branch with two PRs:**

Each branch must have **only one** parent, so the tool knows where to take the new code from.

Example: branch `B` has one PR into `Release-1` and another PR into `Release-2`. Now the tool doesn't know which one is the real parent of `B`. If it picks the wrong one, it would copy the wrong code into `B`.

So the tool doesn't guess:

- It doesn't change `B`.
- It writes `B` in the report, so a person can see it.
- A person must fix it: close one of the two PRs, or change it to point to the right branch. On the next run, `B` is updated as normal.

### 6.2 Other ways (`syncMode` setting)

| Value         | Which branches it updates                                                                                                                                                       |
| ------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `pr-only`     | Only branches found through open PRs ([section 6.1](#61-using-prs-what-we-use)). **This is what we use.**                                                                       |
| `prefix-only` | Only branches whose name starts with `releasePrefix` (for example `Release-`) **and that have no open PR**. Branches with an open PR, and the branches under them, are skipped. |
| `both`        | Branches found through open PRs, **plus** branches whose name starts with `releasePrefix` and have no open PR.                                                                  |

In `prefix-only` mode, the tool uses the list of open PRs to know which branches to leave alone.

For branches found by name, the tool looks at the git history to find the parent branch.

### 6.3 Your own list (`targets` setting)

For testing, you can write the branch names yourself in `targets`. Then the tool uses only those branches and doesn't look at PRs.

```json
"targets": ["Release_X", "Child1", "Grandchild1"]
```

---

## 7. Branches you want to skip

If you don't want the tool to change a branch, add it to one of these settings in `config/cascade-merge.json`. The tool will never change it.

| Setting           | What to write                                             |
| ----------------- | --------------------------------------------------------- |
| `skipPrefixes`    | How the branch name starts. We use `["Backup"]`.          |
| `exclude`         | The full branch name.                                     |
| `excludePatterns` | A name pattern. `*` means "any text". Example: `"WIP-*"`. |
| `excludePRs`      | The PR number.                                            |

```json
"exclude": ["Release-5", "Release-6"],
"excludePatterns": ["WIP-*", "*-temp"],
"excludePRs": [123]
```

---

## 8. Conflicts

**The tool fixes the conflict itself** when no change is lost:

- Only one branch changed the file.
- Both branches changed the file, but on different lines. The tool keeps both changes.

**The tool doesn't fix the conflict** when:

- Both branches changed the **same line** in different ways.
- One branch changed a file and the other branch deleted it.
- Both branches renamed the same file.

The tool never guesses which change is right. When it can't fix a conflict:

1. It keeps the branch as it was.
2. It skips that branch's child branches.
3. It continues with the other branches.
4. It sends an email to the developer of that branch.

Every conflict is written in a log in `.opencode/cascade-merge/conflict-logs/`. The log shows the files, the lines, and the steps to fix it by hand.

---

## 9. When something goes wrong

### 9.1 One branch fails

The tool **doesn't push** a branch when:

- it has a conflict that the tool can't fix,
- the tests fail,
- someone else pushed to the same branch during the run,
- GitHub doesn't accept the push,
- any other error happens.

The branch stays as it was. Its child branches are skipped. All other branches continue. At the end, the run is marked as **failed** (red), and the report shows the problem.

### 9.2 The whole run stops

The tool stops right away, and changes nothing, when:

- it can't get the list of PRs,
- an earlier run is still working (code `3`). The tool allows only one run at a time.

### 9.3 Time limits

| What                    | Limit                      | What happens                                                 |
| ----------------------- | -------------------------- | ------------------------------------------------------------ |
| Tests                   | 30 minutes for each branch | That branch fails. Other branches continue.                  |
| Merge                   | 10 minutes for each branch | That branch fails. Other branches continue.                  |
| The whole run on GitHub | 90 minutes                 | The run stops. The next run continues from where it stopped. |

### 9.4 End codes

When the tool finishes, it gives a number:

| Code | Meaning                                |
| ---- | -------------------------------------- |
| `0`  | Everything worked.                     |
| `7`  | It finished, but some branches failed. |
| `3`  | An earlier run is still working.       |
| `8`  | This computer is missing something the tool needs (Git, Node.js/npm, or a GitHub login). Nothing was changed. |
| `1`  | The tool crashed.                      |

If the tool crashes, it starts again by itself. It tries up to 3 times in total. It does not retry code `8`: install what the error message names, then run it again.

---

## 10. Stopping and starting again

You can stop a run at any time. Nothing breaks.

- The tool saves its progress after every step.
- To continue: say **run cascade-merge** or **resume cascade-merge**. Both continue from where it stopped.
- You do not need **fresh** just because a run stopped. A normal stop, a crash, or a push made while it was stopped are all handled by **run**/**resume**.
- To start again from the beginning: say **run cascade-merge fresh**. The tool forgets which steps the last run finished, and checks every branch again. It doesn't undo anything on GitHub: branches that were already updated stay updated, and the tool skips them.
- When it continues, it doesn't repeat work that is already done.
- If someone pushed to a branch while the tool was stopped, the tool does that branch again.

**Your branch and files:** the tool never touches them. It does all its work in separate temporary folders, so you stay on your own branch with your uncommitted changes the whole time, even if you stop the run in the middle. You can keep working while it runs.

---

## 11. Reports

Every run writes a report, even when it fails. The report shows which branches were pushed, which were skipped, and which had problems.

**In this repo**, each run makes a new report file:

```text
.opencode/cascade-merge/reports/<date>/cascade-merge-report-<time>.md
```

While a run is going, you can open `.opencode/cascade-merge/cascade-merge-live-summary.md` to see what is done so far. It changes after each branch.

---

## 12. Emails

Email is **on** in this repo. The same emails are sent when you start the tool by hand and when GitHub starts it.

### 12.1 Two kinds of email

| Email              | When it is sent                                 | Who gets it                                                | What is attached                 |
| ------------------ | ----------------------------------------------- | ---------------------------------------------------------- | -------------------------------- |
| **Conflict email** | Right away, when the tool can't fix a conflict. | The developer of that branch, and the person who started the run. | The conflict log and the report. |
| **Summary email**  | Once, at the end of the run.                    | Every developer whose branch was updated or had a problem, and the person who started the run. | The report. |

If the run had no branches to update, no summary email is sent.

### 12.2 Who gets the emails

**The developer of the branch:**

1. The person who opened the PR for that branch.
2. If there is no PR: the first person who made a commit on that branch.
3. If it still finds nobody: the address in `email.defaultRecipient`.

**The person who started the run:**

- Started by hand: the email in your git settings (`git config user.email`).
- Started by GitHub: the person who merged the PR into `main`, or who clicked **Run workflow**.

**How a GitHub user becomes an email address:** the tool joins the GitHub username and the company domain. For example, `ravi` becomes `ravi@company.com`. If someone's GitHub username is different from their email name, add them to `email.recipients`:

```json
"recipients": { "ravi-gh": "ravi.kumar@company.com" }
```

**Send a copy to more people:** add their addresses to `email.cc`. They get a copy of every email.

```json
"cc": ["lead@company.com", "qa@company.com"]
```

### 12.3 How emails are sent

People get the emails in their Outlook inbox in both cases. Only the way the tool sends them is different:

| Started by | How the tool sends the email | What you need |
| ---------- | ---------------------------- | ------------- |
| **You, on your computer** | Through your Outlook. | Outlook must be open and signed in. No password. |
| **GitHub** | Through the company mail server. GitHub's computers have no Outlook, so the tool must log in to the mail server. | The 3 values below, added once on GitHub. |

**Set up email for GitHub runs (one time).** One person with admin access to the repository does this once. Nobody else needs to do anything: the tool finds each developer's email address by itself (see [section 12.2](#122-who-gets-the-emails)), and all emails from GitHub runs are sent from this one mailbox.

On GitHub, open the repository, then **Settings** → **Secrets and variables** → **Actions**, and add:

| Name | Add it as | Value |
| ---- | --------- | ----- |
| `CASCADE_MERGE_EMAIL_FROM` | Variable | The mailbox that sends the emails, for example a team mailbox. The tool also logs in with this address. |
| `CASCADE_MERGE_SMTP_HOST` | Variable | The company mail server. For Microsoft 365, this is `smtp.office365.com`. |
| `CASCADE_MERGE_SMTP_PASSWORD` | Secret | The password of that mailbox. |

- The password is never written in any file. GitHub keeps it secret and hides it in the log.
- The mail server must allow this login. With Microsoft 365, your IT team may need to turn on "SMTP AUTH" for that mailbox.
- If an email can't be sent, the run still continues.

---

## 13. Settings

All settings are in `.opencode/cascade-merge/config/cascade-merge.json`. Only a person changes this file, not the agent.

| Setting               | Value in this repo        | What it does                                                                                                                 |
| --------------------- | ------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `skipPush`            | `false`                   | `true` = merge and test, but don't push.                                                                                     |
| `skipComments`        | `true`                    | `true` = don't write comments on PRs.                                                                                        |
| `mainBranch`          | `main`                    | The name of the main branch.                                                                                                 |
| `releasePrefix`       | `Release-*`               | How release branch names start.                                                                                              |
| `syncMode`            | `pr-only`                 | How to find branches. See [section 6](#6-how-it-finds-branches).                                                             |
| `skipPrefixes`        | `["Backup"]`              | Skip branches whose name starts with this.                                                                                   |
| `exclude`             | `[]`                      | Skip these branches.                                                                                                         |
| `excludePatterns`     | `[]`                      | Skip branches that match these patterns.                                                                                     |
| `excludePRs`          | `[]`                      | Skip the branches of these PRs.                                                                                              |
| `targets`             | `[]`                      | Your own list of branches, for testing.                                                                                      |
| `testCommand`         | `npm run build`           | The test that runs on each branch.                                                                                           |
| `useTestCommand`      | `true`                    | `true` = run `testCommand`. `false` = run the built-in Jest tests.                                                           |
| `testParallel`        | `4`                       | Inside one run, how many branches are tested at the same time.                                                               |
| `testTimeoutMinutes`  | `30`                      | Time limit for the tests of one branch.                                                                                      |
| `mergeTimeoutMinutes` | `10`                      | Time limit for the merge of one branch.                                                                                      |
| `reportFile`          | `cascade-merge-report.md` | Name of the report file. If empty, the report goes into a GitHub issue.                                                      |
| `reportDateWise`      | `true`                    | `true` = make a new report file for every run.                                                                               |
| `reportHistory`       | not set (`20`)            | How many runs to keep in one report. Not used when `reportDateWise` is `true`.                                               |
| `email`               | on                        | Email settings. See [section 12](#12-emails).                                                                                |

---

## 14. Safety rules

1. **`main` is never changed.** The tool refuses to push to `main`, and GitHub also blocks it.
2. **No force-push.** The tool never deletes anyone's work.
3. **No new PRs.** The open PRs get the new code by themselves.
4. **No guessing.** If a conflict can't be fixed safely, the branch is not changed.
5. **Test first.** A branch is pushed only after its tests pass.
6. **It doesn't start by mistake.** Only a person can start it. Later, a PR merged into `main` will also start it. Changes to other branches never start it.
7. **Problems are always shown** in the report.
8. **It only updates branches.** It never puts code live.
9. **No passwords in files.**
10. **The agent doesn't change settings.** See [section 3.2](#32-dont-change-the-settings).

---

## 15. Testing

### 15.1 Automatic tests

Run these only after you change the tool's scripts. They use a temporary copy of a repo, and don't touch GitHub.

You can ask the agent to run them, or type them in any terminal.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-resume-tests.ps1           # run all tests
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-resume-tests.ps1 -List     # show the list of tests
powershell -NoProfile -ExecutionPolicy Bypass -File .opencode\cascade-merge\tests\run-conflict-type-tests.ps1    # run the conflict tests
```

### 15.2 Check by hand

**Goal:** if a run stops in the middle, you are still on your own branch, with your uncommitted changes.

**Why by hand:** the automatic tests can't press Esc or close OpenCode.

**Steps:**

1. Go to your branch.
2. Add one line to any file, and save it. Don't commit it.
3. Ask the agent to **run cascade-merge**.
4. While it runs, stop it: press **Esc**, or close OpenCode.
5. Check right away, before running anything else: you are still on your branch, and your new line is still in the file.
6. Open OpenCode again, and ask the agent to **resume cascade-merge**.
7. Wait for the run to end.

**Expected result:**

- At step 5 and at the end, you are on your branch, and your new line is still in the file.
- The run continued from where it stopped. It didn't start from the beginning.

Do this check two times: once with **Esc**, and once by closing OpenCode.

### 15.3 Using the tool in a new repo

1. Make a test release branch, for example `Release_TestSync`. Make two child branches, each with a PR into it.
2. Set `skipPush` to `true` and run the tool. Check the list of branches it merges and tests.
3. Set `skipPush` to `false`. Add a commit to `main`. Check that the change reaches all three branches.
4. Run it again. Check that nothing new happens.
5. Make a conflict and a failing test. Check that those branches are not pushed.
6. Check that the tool can't push to `main`.
7. Try it on one real release branch. If it works, use it for all of them.

---

## 16. Things to know

- When the tool updates your branch, it changes only the copy on GitHub. Before you push your own work, run `git pull` to get the tool's changes. Never force-push: it would delete the tool's changes.
- Passing tests doesn't mean the feature is right. Every PR still needs a review by a person.
- The tool follows the PRs. If a PR points to the wrong branch, fix the PR first. If you don't, the tool copies code into the wrong branch.
- If the tool is stopped suddenly, some temporary folders (`%TEMP%\cascade-merge-wt-*`) may be left behind. You can delete them.
