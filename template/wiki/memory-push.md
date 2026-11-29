# memory-push

Pushes every memory store in this workspace to GitHub each night, so the nightly Kaizen run can read every project's memories from the remote.

Mnemonic's `mutationPushMode` is `main-only`: only the shared vault's `main` branch is pushed when a memory is saved. Every project's branch commits locally and stays there until this runs.

- What it covers, how it treats uncommitted files and conflicts, and how to run it by hand: `/workflows/main/skills/memory-push/SKILL.md`
- Schedule: nightly at 00:30 UTC (Dagu schedules in UTC), ahead of the 01:00 Kaizen collection
- Preview: `dagu start memory-push -- DRY_RUN=1` fetches (updating each store's remote-tracking ref) and reports what it would rebase and push; no branch, file or remote changes
- Read a run: one line per store (`ok`, `skipped` or `FAILED`) and a total. The run fails when any store failed
- A `FAILED` store is retried every night and stays failed until someone fixes it (a conflict, a collision with an uncommitted file, missing push permission). The skill's "Reading a run" table says how
