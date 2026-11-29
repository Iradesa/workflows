---
name: memory-push
description: Use when memory commits sit on a project branch that never reached GitHub, when the nightly Kaizen run cannot read a workspace's memories, or when adding or changing the nightly memory push in a workspace. Covers what memory-push pushes, how it treats uncommitted files, conflicts and branches with no upstream, adding it to a workspace, and reading and fixing a run. Not for saving or searching memories (the mnemonic tools).
---

# Memory push

Memory lives in one repository, `wyrd-company/memory`. Its `main` branch is the shared vault, cloned at `~/mnemonic-vault`. Each project's memories are a branch (`<workspace>/<project>`) checked out as a worktree of the bare clone `/repos/memory.git`. Mnemonic's `mutationPushMode` is `main-only`, so only the vault's `main` is pushed when a memory is saved. A project branch commits locally and stays there: nothing on GitHub shows it, so Dreaming, the nightly Kaizen run, cannot read it.

`memory-push` closes that gap. A local DAG runs it every night.

| Part | Where | What it does |
| --- | --- | --- |
| `memory-push` | `bin/` | Finds every store, rebases the ones that are behind, pushes the ones that are ahead, prints a line each |
| `memory-push-run` | `sub-dags/` | Runs the script as one step, notifies when it fails; param `DRY_RUN` |
| `dags/memory-push.yml` | the workspace's `workflows/local` | The schedule, 00:30 UTC |

## What it does to each store

Stores are found on every run, never listed: the vault clone (`$VAULT_PATH`, else `~/mnemonic-vault`) and every worktree of `/repos/memory.git`, so a new project is covered the night after it is set up. Every workspace lays them out the same way, which is what the workspace template and `workspace-ansible`'s project template create.

| The store has | memory-push |
| --- | --- |
| A detached HEAD, or a branch with no upstream | Skips it and says why. It is not a failure |
| A worktree folder that is missing, or that no longer holds its own checkout (an empty folder inside another repository, or a checkout of another repository) | Skips it. Nothing is read from or pushed to the repository around it |
| Commits behind its upstream | Rebases its own commits onto the fetched upstream and moves the branch there |
| Commits ahead of its upstream | Pushes them to the upstream branch. Never forced |
| A rebase conflict | Aborts and leaves the store exactly as it was. The line is `FAILED` and names the files |
| A merge commit among the commits to replay | The result is compared with a three-way merge of the same commits, because a rebase drops a merge commit's own edits. A difference is `FAILED`, store unchanged: rebase or merge it by hand. Linear commits are not compared |
| A commit made in the store while the run was updating it | `FAILED` and nothing pushed. The commit stays on the branch and incoming files may show as staged: nothing is rolled back, because a rollback races the same writers and can stage the deletion of a note just fetched. The next run replays the commit onto the upstream. If a writer's commit captured a staged incoming file that the upstream has since edited, that retry conflicts and needs a hand |
| A push the remote refuses, a fetch that fails or hangs | `FAILED` with git's reason. Each network call is bounded (`MEMORY_PUSH_GIT_TIMEOUT`, 120 seconds) |
| Staged, modified or untracked files | Leaves them alone and counts them in the store's line |

Why it is built this way:

- **It never commits or stashes.** Other threads stage a note mid-write. A commit would publish half a note, and a stash would take it from under the thread.
- **The rebase runs in a throwaway worktree.** A conflict never reaches the store. When it succeeds, the work tree moves first with `git read-tree -m -u`, which keeps staged and modified files and refuses, changing nothing, when one of them collides with a file the upstream changed. Then the branch moves with `git update-ref`, which refuses if the branch moved meanwhile. In that order a commit another thread makes in between has the old branch as its parent and the new files, which the next run replays harmlessly; the other order would commit the new branch with the old files, which reads as deleting what was just fetched. The branch and its upstream are read as commit ids once, before anything is compared, and the push names the commit it verified, never `HEAD`. Neither `git rebase --autostash` nor `git reset --keep` does this: autostash writes conflict markers into a thread's files, and `--keep` unstages new files.
- **It tries every store.** One failure does not stop the rest, and the run fails at the end. A run that finds no stores at all fails as well.
- **It pushes only the branch's own upstream.** Branches without a worktree here are not this workspace's stores.

## Reading a run

One line per store, then a total:

```
ok       /workspace/kaizen/memory [kaizen/kaizen] pushed 5 commit(s); 2 uncommitted (2 staged, 0 modified, 0 untracked)
skipped  /workspace/workspaces/archive/toolchain-workspaces-memory [handoff/toolchain-workspaces] no upstream; 3 uncommitted (...)
FAILED   /workspace/workspaces/memory [kaizen/workspaces] rebase onto refs/remotes/origin/kaizen/workspaces conflicts in: .mnemonic/notes/x.md (aborted, store unchanged)
memory-push: 3 store(s): 1 ok, 1 skipped, 1 failed
```

| To | Do |
| --- | --- |
| See what a run would do | `dagu start memory-push -- DRY_RUN=1` or `memory-push --dry-run`. It fetches, so it updates each store's remote-tracking ref (`refs/remotes/origin/...`), but changes no branch, file or remote |
| Run it now | `dagu start memory-push` |
| Fix a `FAILED` store | Read its line: the run prints why. Every night retries it, so a store that stays failed (a conflict, a merge commit, a collision, a missing push permission) fails every night until fixed |
| Fix a conflict | In the store: `git fetch`, `git rebase @{u}`, resolve, `git rebase --continue`. The next run pushes it |
| Fix `uncommitted files collide` | Commit or move the named file in the store, which the thread that is writing it should do. The next run retries |
| Publish a store that has no upstream | `git push -u origin <branch>` from the store, as its operator. It is a deliberate step: a branch with no upstream may be a handoff nobody wants published |

Unattended it runs as `wyrd-automation[bot]`: Dagu's base config sets `GIT_OPERATOR=automation`, and the credential helper there turns the stores' `git@github.com:` remote into HTTPS. The bot needs push access to `wyrd-company/memory`. A run that fails on every store with a permission error is that grant missing.

## Add it to a workspace

New workspaces get it from the workflows template. For an existing one, from a worktree of its `workspace/<slug>` branch:

```sh
toha apply /workflows/main/skills/memory-push <worktree> --trust
```

It adds `dags/memory-push.yml` (default `30 0 * * *`; Dagu schedules in UTC) and `wiki/memory-push.md`. Merge it like any local workflow change. Keep the time before the run that reads the remote: Kaizen's `kaizen-collect` starts at 01:00.

The test is `tests/memory-push/push.sh`: it builds temporary repositories for the remote, the bare clone with worktrees and the vault, and covers up to date, ahead, behind, conflict, no upstream, detached HEAD, uncommitted files, collisions, a refused push, a failed fetch and the dry run.
