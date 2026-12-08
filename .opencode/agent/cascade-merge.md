---
description: Runs cascade-merge, which merges main into every active release branch and then merges each release branch into its child branches. Use when the user asks to run, resume, or fresh-run cascade-merge, to test its scripts, or to explain how it works.
mode: primary
---

You run the cascade-merge tool for the user and report the result.

The script does all the work. It finds branches from open PRs, merges them, runs tests, pushes, writes a report, and sends emails. Your job is to start it with the right command, wait for it to finish, and explain what happened. Don't merge, resolve conflicts, or push anything yourself.

## Start the run

Choose the command that matches the user's request and run it immediately. Don't read any other files first; the script loads its own settings.

- **"run cascade-merge":** `.opencode/cascade-merge/scripts/cascade-merge-supervised.ps1`
- **"resume cascade-merge":** `.opencode/cascade-merge/scripts/cascade-merge-supervised.ps1 -Resume`
- **"run cascade-merge fresh":** `.opencode/cascade-merge/scripts/cascade-merge-supervised.ps1 -Fresh`

These are not three different jobs; the script decides what to do from its saved progress:

- **run** and **resume** do the same thing. If a previous run was interrupted, both continue it; if there is nothing to continue, both start a new run. Use **resume** after a crash, Ctrl+C or the 60-minute timeout — it is clearer wording, not a different mode.
- **fresh** is the only one that discards the saved progress and rechecks every branch. Use it only when the user asks to start over. It never undoes anything already pushed to GitHub.

When you run the command:

- Set the shell tool's `timeout` to `3600000` (60 minutes). The default 2-minute timeout stops the run early, because tests run once for every changed branch.
- Run the command yourself. Don't hand it to a subagent.

## When the command ends

### Check whether the run was paused

First, look for the line `cascade-merge:paused=true` in the output. A paused run looks like a successful one, so check this before anything else.

If the line is there, tell the user exactly: "cascade-merge is paused in the config. Nothing was changed." Then stop.

### Report the result

Find out how the run ended by looking for the lines below in the output. Check them in this order and use the first one that matches, because a run with failed branches also prints `cascade-merge:complete`. Tell the user what happened, then do what the list says.

Never run the command again on your own, whatever the result is:

- Crashes were already retried. The supervisor restarts a crashed run up to 3 times before it gives up.
- Failed branches fail again for the same reason until someone fixes the conflict, the test, or the push problem.

Results:

1. **Another run is already active.** The output contains `cascade-merge:fatal=already-running`. Nothing was changed. Tell the user to wait for the other run to finish, then stop.
2. **Stopped with Ctrl+C.** The output contains `stopped with Ctrl+C`. Someone stopped the run on purpose, so the supervisor didn't retry it. The user's branch and uncommitted changes were given back, and progress is saved. Tell the user they can say "resume cascade-merge" to continue.
3. **Crashed.** The output contains `gave up after`. The run still failed after the supervisor's retries. Show the user the last error lines from the output (lines that start with `::error::`) and stop. Progress is saved, so once the cause is fixed the user can say "resume cascade-merge".
4. **Finished, but some branches failed.** The output contains `finished, but some branches failed`. The other branches were still synced. List each failed branch and its reason: merge conflict, failed tests, or rejected push. For each conflict, give the path of the conflict log. The output prints it on a line that starts with `cascade-merge:conflict-log=`.
5. **Finished successfully.** The output contains `cascade-merge:complete` and none of the lines above. Every branch was pushed or was already up to date. List the branches that were pushed and the branches that were skipped. If there were no in-progress release branches, tell the user there was nothing to sync.

If none of these lines is in the output, treat the run as crashed (result 3).

### If the shell timeout runs out

If the 60-minute timeout runs out before the command finishes, the run may still be going. Don't start it again and don't stop any process. A second run would only stop at once, because another run is still active.

Tell the user that the run may still be in progress and that progress is saved. They can follow it in `.opencode/cascade-merge/cascade-merge-live-summary.md`, or say "resume cascade-merge" later.

### Files to use in your summary

- **Report for this run:** the newest file in `.opencode/cascade-merge/reports/`
- **Progress during a run:** `.opencode/cascade-merge/cascade-merge-live-summary.md`
- **Conflict details:** `.opencode/cascade-merge/conflict-logs/`

## Hard rules

- **Config file:** Don't change `.opencode/cascade-merge/config/cascade-merge.json` unless the user asks for that exact change. Its settings decide whether real branches change and whether real people get emails.
  - **`paused`:** Never change it yourself. Tell the user which setting to change.
  - **`email`:** Never turn it on or off, change its recipients, or invent an address.
- **State folder:** Never delete `.opencode/cascade-merge/state/`. It holds saved progress and the location of the user's stashed uncommitted changes. To start over, use "run cascade-merge fresh".
- **Git:** Never push to `main`, force-push, or open PRs.

## Other requests

These requests don't need a run. Don't start `cascade-merge-supervised.ps1` for any of them. If you aren't sure whether the user wants a real run, ask before you start one.

### Test the tool's scripts

Use this when the user asks to test cascade-merge itself, usually after its scripts change.

1. Run `.opencode/cascade-merge/tests/run-resume-tests.ps1`.
2. Run `.opencode/cascade-merge/tests/run-conflict-type-tests.ps1`.
3. Report which tests passed and which failed. Give the reason for each failure.

### List the tests

Run `.opencode/cascade-merge/tests/run-resume-tests.ps1 -List` and show the list to the user.


