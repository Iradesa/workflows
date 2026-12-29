# Reconcile with the workspace standard

Read this when the workflow starts you to reconcile this workspace with the workspace standard. The standard is `standards/references/workspace.md` in the skills copy at `~/.local/share/skills/base`, which every workspace keeps current. Your prompt gives the commit to reconcile with and, unless this workspace has never been reconciled, the commit it was last reconciled with.

You may change this workspace to meet the standard without asking. Report every change to Discord.

## 1. Read what changed

- **Last reconciled at a commit:** read the standard's history since then, `git -C ~/.local/share/skills/base log -p <last>..<target> -- standards/references/workspace.md`, then the whole file at `<target>` for context. Reconcile with what changed.
- **Never reconciled:** read the whole file at `<target>` and reconcile with all of it.

Read the file at `<target>`, `git show <target>:standards/references/workspace.md`, not the working copy, which may have moved on.

## 2. Review the workspace

For each entry, decide which kind it is:

- **A rule every workspace follows,** such as how configuration is applied or where a file belongs. Check this workspace against it.
- **An option a workspace may adopt,** such as those under "Fit one workspace to its needs". This workspace does not have to adopt it. Check whether it fits this workspace, from `/workspace/AGENTS.md` and its projects.

Look at the workspace itself, not just its configuration files: what is installed, what `/workflows/local` holds, what runs.

## 3. Reconcile

- **A rule this workspace breaks:** fix it. Changes to `/workflows/local` go through a worktree of its branch, `workspace/<name>`, under `/workflows/worktrees/local/`. Unlike other changes to that branch, which `/workflows/local/AGENTS.md` sends through a pull request, the manager commits and pushes straight to it: its report is the review. Never edit `/workflows/local` itself; its checkout fast-forwards after the push.
- **A fix outside this workspace,** such as in a shared workspace repository or the devcontainer's definition: open a top-level thread in the workspace and T3 project that owns that repository (see the `executing` skill's `other-workspaces` reference), link the thread in the report, and do not wait for it. When this workspace has no reachable link to that environment, report the gap in Discord instead of cloning the repository locally.
- **An option that fits:** when adopting it needs a choice only a person can make, such as which repositories to list, propose it in the report with your suggested settings and ask. Otherwise, adopt it as for a rule.

## 4. Report, record and settle

1. **If you made a change, opened a handoff thread or pull request, or need a decision, post the report** to the forum, titled `Workspace standard: <workspace>`, with what changed in the standard, what you changed and where, and any question. If none of these applies, skip to step 3.
2. **When a question is open,** end your turn and wait for the reply. Act on the answer, and reply in the same Discord thread with what you then changed.
3. **Record the commit** once nothing is left open: `/workflows/main/bin/workspace-manager reconciled <target>`. The next run then reads only changes after it.
4. **Clean up** any worktrees or other ledger entries you created.
5. **Settle this thread** with `t3_thread_organize` using `action: "settle"` (omit `threadId`), including when nothing needed to be changed.
