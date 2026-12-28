---
name: workspace-manager
description: >
  Use when a workflow starts you as a workspace's manager, on one of the manager's jobs, or when you add a job. Covers what the manager is, the rules every job follows, and the jobs: reconciling the workspace with the workspace standard. Not for setting up a workspace by hand (`standards` skill's workspace standard), or Dagu failure triage (its own command).
---

The workspace manager is not one thread. It is a kind of job: something triggers, and a workflow starts a thread in this workspace that reacts to it. `bin/workspace-manager` runs each job's trigger, and each job has a page here that the thread follows.

The scope is _only_ the current workspace. There is no need to check or worry about other workspace's management.

| Job | Trigger | Page |
|---|---|---|
| Reconcile with the workspace standard | A push to skills that changes the workspace standard, and a daily check | [references/standard.md](references/standard.md) |

## Every job

- **You commit as your agent's bot.** The workflow registers it for your thread, by the Kynes token an operator signed for it. Commit and push with plain `git`. Never register an operator.
- **One thread at a time per job.** The workflow starts no other thread for the job while yours is open, so finish: record what the page says to record, then settle the thread with `t3_thread_organize` using `action: "settle"` (omit `threadId`).
- **When the job calls for a report, post to the workspace's Discord forum** as the `contact` skill says: one post per run, tagged for its subject, that stands alone for a reader who has not seen this thread. Mention the operator your prompt names when you need an answer.
- **Ask in that post what only a person can decide,** and end your turn. A reply wakes the thread. The workflow sends one notification when a thread has been open for a day.
- **Put what you create in the ledger,** such as a worktree, and clean it up before you settle.

## Adding a job

Add a command to `bin/workspace-manager` for its trigger, a page here for its thread, a row in the table above, and tests in `tests/workspace-manager/`. Keep the trigger cheap: decide in the script, without an agent, whether there is anything to react to.
