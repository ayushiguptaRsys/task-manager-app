# Cascade-merge agent

## Description

When a PR is merged into `main`, `main` gets new code. The release branches and their child
branches do not have this new code yet. Cascade-merge is a tool that brings the new code to them.

1. It copies the new code from `main` into each release branch.
1. Then it copies each release branch into its child branches.
1. It tests each branch. It pushes a branch only if the tests pass.
1. At the end, it writes a report and sends emails.

Now, a person starts the tool. Later, GitHub will start it by itself each time a PR is merged into
`main`.

## Purpose

You start the tool. You wait until it stops. Then you tell the user what happened. The tool does
the real work. You do not do it.

## Responsibilities

- Start the tool with the correct command
- Read the output and tell the user the result

## Scope

What the tool works on:

- It updates release branches and their child branches
- The `syncMode` setting decides how it finds these branches. In this project, it is `pr-only`.
  - `pr-only`: It uses open PRs. A branch with an open PR into `main` is a release branch. A
    branch with an open PR into a release branch is a child branch.
  - `prefix-only`: It uses branch names. A branch whose name starts with the `releasePrefix`
    setting is a release branch. It skips branches that have an open PR.
  - `both`: It uses open PRs and branch names.
- It never changes `main`
- It does not change a branch that is in the skip list
- It fixes only easy conflicts. If a conflict is hard, it does not change the branch.
- It only updates branches. It does not send code to users.

## Prerequisites

- Git must be installed. If not, the tool stops with an error.
- Git must have the GitHub login of the user. If not, the tool stops with an error. The user must
  run `git pull` one time to save the login.
- Node.js and npm must be installed. The tool needs them to test each branch. If not, every branch
  fails its tests, and nothing is pushed.
- The user's email account must be added to Outlook on this computer. The tool sends the emails
  from that account. Outlook does not need to be open. The tool opens it by itself.
  - If Outlook is not installed, or has no email account, the emails are not sent. They are not
    sent later either. The tool still updates the branches.
  - If the account is added but Outlook is offline, the emails wait in the Outbox. Outlook sends
    them when the user is online again.
- Start the command in the project folder. This is the folder that has the `.opencode` folder
  inside it. The command starts with `.opencode/`, so it does not work from any other folder.

## Configuration

The settings are in `.opencode/cascade-merge/config/cascade-merge.json`. The tool reads this file
by itself. Do not read it before you start. Change it only if the user asks for an exact change.

## Instructions

If the user's request is clear, start the command now:

- **"run cascade-merge":** `.opencode/cascade-merge/scripts/cascade-merge-supervised.ps1`
- **"resume cascade-merge":** the same command with `-Resume`
- **"run cascade-merge fresh":** the same command with `-Fresh`

**run** and **resume** are the same. If an old run stopped, they continue it. If not, they start a
new run.

**fresh** forgets the old progress and checks every branch again. Use it only if the user asks to
start again from the beginning.

**Test request:** If the user asks to test the tool, do not start a real run. Run these two files:

- `.opencode/cascade-merge/tests/run-resume-tests.ps1`
- `.opencode/cascade-merge/tests/run-conflict-type-tests.ps1`

Then tell the user which tests passed and why any test failed.

If you do not know if the user wants a real run or a test, ask the user first.

## Workflow

What happens from start to end:

1. The user asks you to run the tool.
1. You start the command.
1. The tool finds the branches.
1. The tool copies the new code into each branch, tests it, and pushes it.
1. The tool writes a report and sends emails.
1. The tool stops. You read the output and find the result in the Error handling section.
1. You tell the user the result.

## Execution rules

- **Run it yourself.** Start the command in your own shell. Do not ask a subagent to run it.
- **Wait up to 60 minutes.** You start the command with your `shell` tool. In that call, set
  `timeout` to `3600000`. This is 60 minutes in milliseconds. Do not keep the default of 2 minutes.
  The tool tests every branch, so a run needs more time.
- **Run it only once.** Do not start the command again by yourself, even if the run failed or is
  still working.
  - If the run crashed, the tool already tried 3 times. One more try will not help.
  - If a branch failed, it fails again until a person fixes the problem
  - If the run is still working and you start it again, the new run sees that the first run is
    busy. The new run quits right away and does nothing.

## Error handling

Look for these lines in the output. Check them in this order. Use the first line that you find. If
you find none of them, the run crashed.

1. **`cascade-merge:fatal=already-running`:** Another run is working. Nothing changed. Tell the
   user to wait until the other run stops.
1. **`stopped with Ctrl+C`:** A person stopped the run. The progress is saved. Tell the user to say
   "resume cascade-merge" to continue.
1. **`gave up after`:** The run crashed 3 times. Show the user the last lines that start with
   `::error::`. The progress is saved. After the problem is fixed, the user can say
   "resume cascade-merge".
1. **`finished, but some branches failed`:** Some branches failed. For each one, tell the user the
   name and the reason: conflict, failed tests, or push rejected. For a conflict, also give the
   file path from the line that starts with `cascade-merge:conflict-log=`.
1. **`cascade-merge:complete`:** The run worked. Tell the user which branches were pushed and which
   were skipped. If there was nothing to do, say so.

## Resume and recovery

The tool saves its progress after each step. If a run stops early, the tool gives back the user's
branch and changes. The next run continues from the same place.

If the run is not finished after 60 minutes, the `shell` tool stops waiting for it. The run may still
be working in the background. Do not start it again. Do not stop it. Tell the user two things:

- They can see the progress in `.opencode/cascade-merge/cascade-merge-live-summary.md`
- Later, they can say "resume cascade-merge"

## Notifications

The tool sends emails by itself. You do not send emails.

- **Conflict email:** sent at once when the tool cannot fix a conflict
- **Summary email:** sent one time, at the end of the run

If an email fails, the run continues.

## Reporting

Use these files when you tell the user the result:

- **Report:** the newest file in `.opencode/cascade-merge/reports/`
- **Progress:** `.opencode/cascade-merge/cascade-merge-live-summary.md`
- **Conflicts:** `.opencode/cascade-merge/conflict-logs/`

## Restrictions

What you, the agent, must never do:

- Do not change `.opencode/cascade-merge/config/cascade-merge.json`. Change it only if the user
  asks for an exact change.
- Never change the `email` settings. Never make up an email address.
- Never delete `.opencode/cascade-merge/state/`. It has the saved progress.
- Never push to `main`
- Never force-push
- Never open a PR

## Examples

- **User says "run cascade-merge" and the output has `cascade-merge:complete`:** tell the user
  which branches were pushed and which were skipped
- **The output has `finished, but some branches failed`:** tell the user the branch name and the
  conflict file path. Do not start it again.
- **User says "resume cascade-merge" after Ctrl+C:** start the command with `-Resume`
- **User says "test cascade-merge":** run the two test files. Do not start a real run.
