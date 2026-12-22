---
name: memory-push
description: Use when memory commits sit on a project branch that never reached GitHub or when the nightly Kaizen run cannot read a workspace's memories. Covers the standard nightly schedule, what memory-push pushes, how it treats uncommitted files, conflicts and branches with no upstream, and reading and fixing a run. Not for saving or searching memories (the mnemonic tools).
---

# Memory push

Memory lives in one repository, `wyrd-company/memory`. Its `main` branch is the shared vault, cloned at `~/mnemonic-vault`. Each project's memories are a branch (`<workspace>/<project>`) checked out as a worktree of the bare clone `/repos/memory.git`. Mnemonic's `mutationPushMode` is `main-only`, so only the vault's `main` is pushed when a memory is saved. A project branch commits locally and stays there: nothing on GitHub shows it, so Dreaming, the nightly Kaizen run, cannot read it.

`standard-memory-push` runs in every workspace at 00:30 UTC, ahead of the 01:00 Kaizen collection.

| Part | Where | What it does |
| --- | --- | --- |
| `memory-push` | `bin/` | Finds every store, rebases the ones that are behind, pushes the ones that are ahead, prints a line each |
| `memory-push-run` | `sub-dags/` | Runs the script as one step, notifies when it fails; param `DRY_RUN` |
| `standard-memory-push` | `standard/` | Schedules the nightly push |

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
| A push that fails | Checks the branch at each push destination. If every tip matches the intended commit, reports `ok` with `intended commit already on <remote>`. Otherwise, reports `FAILED` with the original Git error |
| A fetch that fails or hangs | `FAILED` with Git's reason |
| Git cannot read the worktree status | `FAILED` with Git's reason before any fetch, rebase or push for that store. Other stores are still processed |
| Staged, modified or untracked files | Leaves them alone and counts them in the store's line |

Each network call is bounded by `MEMORY_PUSH_GIT_TIMEOUT` (120 seconds by default).

Why it is built this way:

- **It never commits or stashes.** Other threads stage a note mid-write. A commit would publish half a note, and a stash would take it from under the thread.
- **The rebase runs in a throwaway worktree.** A conflict never reaches the store. When it succeeds, the work tree moves first with `git read-tree -m -u`, which keeps staged and modified files and refuses, changing nothing, when one of them collides with a file the upstream changed. Then the branch moves with `git update-ref`, which refuses if the branch moved meanwhile. In that order a commit another thread makes in between has the old branch as its parent and the new files, which the next run replays harmlessly; the other order would commit the new branch with the old files, which reads as deleting what was just fetched. The branch and its upstream are read as commit ids once, before anything is compared, and the push names the commit it verified, never `HEAD`. Neither `git rebase --autostash` nor `git reset --keep` does this: autostash writes conflict markers into a thread's files, and `--keep` unstages new files.
- **It tries every store.** One failure does not stop the rest, and the run fails at the end. A run that finds no stores at all fails as well.
- **It pushes only the branch's own upstream.** Branches without a worktree here are not this workspace's stores.

## Reading a run

One line per store, then a total:

```
ok       /workspace/kaizen/memory [kaizen/kaizen] pushed 5 commit(s); 2 uncommitted (2 staged, 0 modified, 0 untracked)
ok       /home/vscode/mnemonic-vault [main] intended commit already on origin; clean
skipped  /workspace/workspaces/archive/toolchain-workspaces-memory [handoff/toolchain-workspaces] no upstream; 3 uncommitted (...)
FAILED   /workspace/workspaces/memory [kaizen/workspaces] rebase onto refs/remotes/origin/kaizen/workspaces conflicts in: .mnemonic/notes/x.md (aborted, store unchanged)
memory-push: 4 store(s): 2 ok, 1 skipped, 1 failed
```

| To | Do |
| --- | --- |
| See what a run would do | `dagu start standard-memory-push -- DRY_RUN=1` or `memory-push --dry-run`. It fetches, so it updates each store's remote-tracking ref (`refs/remotes/origin/...`), but changes no branch, file or remote |
| Run it now | `dagu start standard-memory-push` |
| Fix a `FAILED` store | Read its line: the run prints why. Every night retries it, so a store that stays failed (a conflict, a merge commit, a collision, a missing push permission) fails every night until fixed |
| Fix an empty or corrupt loose Git object | Follow [Recover a corrupt loose Git object](#recover-a-corrupt-loose-git-object) |
| Fix a conflict | In the store: `git fetch`, `git rebase @{u}`, resolve, `git rebase --continue`. The next run pushes it |
| Fix `uncommitted files collide` | Commit or move the named file in the store, which the thread that is writing it should do. The next run retries |
| Publish a store that has no upstream | `git push -u origin <branch>` from the store, as its operator. It is a deliberate step: a branch with no upstream may be a handoff nobody wants published |

Unattended it runs as `wyrd-automation[bot]`. Dagu's base config sets `OPERATOR=automation`, and the credential helper there turns the stores' `git@github.com:` remote into HTTPS. The bot needs push access to `wyrd-company/memory`. A run that fails on every store with a permission error is that grant missing.

The test is `tests/memory-push/push.sh`. It builds temporary repositories for the remote, the bare clone with worktrees and the vault. It covers up to date, ahead, behind, conflict, no upstream, detached HEAD, uncommitted files, collisions, refused and concurrent pushes, multiple push destinations, failed fetches, corrupt Git objects and dry runs.

## Recover a corrupt loose Git object

1. Pause writers to the affected checkout and its common Git directory, including scheduled pushes and writers in other worktrees sharing that directory. Back up the entire affected checkout and its Git metadata, including the common Git directory. Keep the backup intact as a file archive and use a separate copy for all Git checks and recovery.
2. For a linked worktree, point the copy's `.git` file at the copied worktree Git directory, update that directory's `gitdir` back-pointer to the copy's `.git` file, and make sure its `commondir` resolves to the copied common directory. Before changing anything with Git, run `git -C "$copy" rev-parse --path-format=absolute --show-toplevel --git-dir --git-common-dir --git-path index --git-path objects`. Confirm that all five paths and any object alternates are inside the private copy, with independent files.
3. Record the isolated copy's HEAD target or detached object ID, ref names and IDs, and index entries before changing objects. If Git cannot read the metadata, record its file contents directly from the verified paths. Identify corrupt loose files with `git fsck --full`, record their object IDs, and move the files into quarantine. Rerun `git fsck --full` and quarantine further corrupt loose files until it reports none. Import exact replacements from a trusted clone or backup for the missing objects that Git still reports as errors. Keep unreferenced files in quarantine. Repeat the checks after importing replacements, which can reveal further missing objects. If a required replacement is unavailable, leave the live store intact and report the missing object ID to the operator so they can decide when to resume writers.
4. Verify the replacement object IDs, run `git fsck --full` and `git --no-optional-locks status` in the recovered copy, and compare its HEAD, refs and index with the records taken before repair. Compare worktree files directly with the intact archive, excluding `.git`, which may still contain pointers to the live Git directory.
5. With writers still paused, move the corresponding corrupt loose files, including unreferenced ones, out of the live object database into a separate quarantine directory. Install only the verified replacement objects. Repeat the integrity and status checks in the live store and compare its HEAD, refs, index and worktree files with the verified copy. Resume writers and replay the failed run only after those checks pass.
