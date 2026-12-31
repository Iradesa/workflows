# Wryd Company Dagu Workflows

This is the `main` branch of the `workflows` repo. It contains:

- re-useable sub-dags
- re-useable scripts
- standard workflows for every workspace
- a [toha](https://github.com/wyrd-company/toha) template for initializing new workspace branches
- sub-dag tests

## Inspect run history

In a standard workspace, run this as the workspace user to inspect a copy of the Dagu service's history without changing its run index:

```sh
(
  set -eu
  snapshot=$(mktemp -d /tmp/dagu-history.XXXXXXXX)
  trap 'rm -rf "$snapshot"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  mkdir -p "$snapshot/data"
  cp -RL /home/vscode/.local/share/dagu/data/dag-runs "$snapshot/data/"
  printf 'skip_examples: true\nauth:\n  mode: none\n' > "$snapshot/config.yml"
  env -i HOME="$snapshot" PATH="$PATH" dagu --context local history --dagu-home "$snapshot" --config "$snapshot/config.yml"
)
```

By default, Dagu shows at most 100 runs from the last 30 days. Add a DAG name or filters such as `--last 24h` and `--status failed` to the `dagu` command to narrow the results; `dagu history --help` lists the filters and limits. The copy needs enough space in `/tmp` for the service's run history, and runs changing during the copy may not appear consistently. If the service uses a custom data directory, replace the source path with its `dag-runs` directory.

## Standard workflows

Complete workflows for every workspace live in [`standard/`](standard/). [`bin/workspace-standard`](bin/workspace-standard) installs copies under `/workflows/local/dags/_standard/` and records the source commit in `.commit`. Edit the source workflow in `main` to change a copy.

To check the copies against GitHub's `main`, run:

```sh
/workflows/main/bin/workspace-standard status
```

Status prints both commit IDs and whether each DAG is copied, missing, or skipped for a clash with a workspace DAG. It exits 0 when current, 1 for differences, local errors, or invalid usage, and 2 when it cannot determine the remote state.

To install the DAGs by hand while the scheduled run is idle, enqueue the workspace's job by its full path (Dagu 2.27 does not find DAGs in subfolders by name):

```sh
dagu enqueue --config /etc/dagu/config.yml /workflows/local/dags/_managed/workspace-standard.yml
```

The job fetches `main` into its own ref, `refs/workspace-standard/main`, and leaves `origin/main` to the legacy `workspace-update-workflows` fetch. See [`the-job`](docs/technical-designs/standard-workflows.yml) in the design. Do not fetch or sync `origin/main` by hand.

`workspace-standard sync` also accepts a commit ID already in `/repos/workflows.git`. It reports clashes by filename stem or declared DAG name and exits 1 until the workspace resolves the clash.

`tests/workspace-standard/validate.sh` checks the source DAGs with Dagu and exercises each validation rule against scratch fixtures. `tests/workspace-standard/sync-status.py` exercises the commands with scratch Git repositories and workspace DAGs.

## Workspace updates

Every workspace keeps itself current with its shared repositories. Its Trowel (configured by workspace-ansible's `templates/etc/trowel/config.yml.j2`) takes each push GitHub reports for them and enqueues a DAG in `sub-dags/`:

| Push to | DAG | Runs |
| --- | --- | --- |
| `workspace-ansible` | `workspace-update-ansible` | `sudo ansible-sync`: pulls the playbook and reapplies it |
| `workspace-dotfiles`, `skills` | `workspace-update-dotfiles` | `chezmoi update --init`: pulls the dotfiles and applies them; every apply fast-forwards the skills clone |
| `workflows` | `workspace-update-workflows` | fast-forwards `/workflows/main` (`git merge --ff-only --no-overwrite-ignore --no-autostash`) |

Trowel passes the push's `REF` and `SHA` as params. Pushes carry no branch in their NATS subject, so each DAG's step skips any `REF` but `refs/heads/main`: the run succeeds with the step skipped. The DAGs share the `workspace-update` queue, so they never run at once.

`workspace-update-dotfiles` and `workspace-update-workflows` fail rather than update when their checkout is not a clean `main`, so local work is never rebased or merged.

Run one by hand from the Dagu UI, or:

```sh
dagu enqueue --config /etc/dagu/config.yml /workflows/main/sub-dags/workspace-update-dotfiles.yml
```

Test: `tests/workspace-update/preconditions.sh` dry-runs the DAGs and checks which refs run the step. `tests/workspace-update/pull-main.sh` runs `workspace-update-workflows`' script in a temporary clone and checks that it never overwrites an ignored file, passes over a hidden untracked one, or autostashes a change made while it fetches.

## Checkout updates

`sub-dags/workspace-update-checkouts.yml` updates the workspace's own Git checkouts when the branch they track is pushed, so an agent working in one sees merged changes without pulling first. `/workflows/main` and `/workflows/local` (the workspace's `workspace/<name>` branch) are always included; `/workflows/local/checkouts.yml` adds more by path or glob, such as `/workspace/*/*/main`. Each checkout's repository and branch are read from the checkout itself, so the registry cannot disagree with Git.

`bin/workspace-checkouts` does the work:

- `route` matches each checkout whose tracked repository and branch match the push's `REPO` and `REF` and updates it from the verified tracking remote URL. A checkout that is on another branch is not matched, and a registered folder must be a checkout's root. By default it fast-forwards with `git merge --ff-only --no-overwrite-ignore --no-autostash` (not `git pull`), so ignored files, local edits, and in-progress Git operations (such as `MERGE_HEAD`) are protected by Git itself and `merge.autostash` is never triggered. A checkout is left alone and reported, and the run fails after trying the others, when it has uncommitted or untracked changes (whatever `status.showUntrackedFiles` says), an operation in progress, has diverged, changed branch, remote URL, or commit while updating, or would have an ignored file overwritten by the update. Already-current checkouts keep `ORIG_HEAD` and fetches use `--no-write-fetch-head` so `FETCH_HEAD` is untouched.
- On a forked workspace (`upstream_org` set in `/etc/workspace/config.yml` and different from `org`), `route` automatically recognizes checkouts of the four [fork-synced](#fork-sync) workspace repositories (`<org>/workspace-ansible`, `<org>/workspace-dotfiles`, `<org>/skills`, `<org>/workflows`) when checked out on `refs/heads/main` tracking `refs/heads/main`. A divergent rewrite is followed only when the verified tracking remote itself advertises both the fetched `refs/heads/main` tip and a `fork-sync/backup-<YYYYMMDDTHHMMSSZ>` tag pointing to the checkout's exact current commit. The updater switches the working tree through a temporary branch with `git switch --no-overwrite-ignore`, verifies the transition without `@{-1}`, atomically moves `refs/heads/main` and reattaches `HEAD` via `git update-ref --stdin`, leaves `ORIG_HEAD` untouched, and saves the previous tip locally at `refs/workspace-checkouts/fork-sync/<old-tip>`. If an interrupted update leaves a fork-synced checkout on a temporary fork-sync branch or detached (and no other non-prunable worktree has `refs/heads/main` checked out; note a detached sibling worktree can still match if `main` is not checked out anywhere), its Trowel subscription is kept and `route` fails visibly with recovery instructions. Non-forked workspaces and all other repositories and branches remain fast-forward-only.
- `trowel` writes `/etc/trowel/conf.d/50-workspace-checkouts.yml` with one subscription per push subject, `github.<owner>.<repo>.push.none`, for the registered checkouts. The homelab webhook relay replaces dots in owner and repository names with `_dot_` in the subject. If two names encode to the same subject, they share a subscription and `route` uses the original name from the push payload to select the checkout. The script validates the whole Trowel configuration and keeps the live snippet if validation fails, the registry cannot be read or is not a list of strings under `checkouts`, or `/etc/workspace/config.yml` cannot be parsed.

Each run does both, so a change to the registry takes effect at the next push to a registered repository. To apply one at once, or to set up a new workspace, enqueue the DAG with no params:

```sh
dagu enqueue --config /etc/dagu/config.yml /workflows/main/sub-dags/workspace-update-checkouts.yml
```

Test: `tests/workspace-update-checkouts/route.sh` runs `workspace-checkouts` against local bare repositories, and the DAG with the script stubbed.

## Fork sync

A workspace may run on forks of the workspace repositories (`upstream_org` set in `/etc/workspace/config.yml`). Its Trowel then also takes each push to an upstream repository and enqueues `sub-dags/fork-sync.yml` with `UPSTREAM` and `FORK` (`owner/repo`), `REF` and `SHA`. The step skips any `REF` but `refs/heads/main`, as the workspace-update DAGs do, and runs `fork-sync-run`:

1. **Compare** upstream's `main` with the fork's through the GitHub API. When the fork is not behind, the run succeeds with nothing to do.
2. **No commits of its own:** `POST repos/{FORK}/merge-upstream` with `branch=main` fast-forwards the fork on the server: no clone, no force-push.
3. **Commits of its own:** `fork-sync-rebase` fetches both into a cached clone, rebases the fork's commits onto upstream's `main` and, once that succeeds, pushes a backup tag `fork-sync/backup-<UTC timestamp>` of the fork's old head, then pushes with `--force-with-lease=main:<old head>`.
4. **Conflict:** the rebase is aborted and nothing is pushed. `fork-sync-alert` opens an issue on the fork labelled `fork-sync`, titled `fork-sync: main conflicts with <UPSTREAM>`, or comments on the open one. It gives the upstream SHA, the fork commits being replayed and the conflicting files. It notifies `https://ntfy.sh/$NTFY_TOPIC` with a link to the issue, and the run fails. Each alert records the upstream and fork SHAs in the issue; while they match the current ones, later runs fail without alerting again. The next sync that succeeds closes the issue (`fork-sync-resolve`).

The fork's push then triggers the fork's own `workspace-update-*` DAG, which applies it like any other push.

**Rebase, not merge.** The fork carries a small patch stack on top of upstream. Rebasing keeps that stack linear and on top, where it is easy to read (`git log upstream/main..main`) and easy to send upstream as pull requests; a patch upstream takes drops out of the stack on its own. Merging would bury the fork's commits under a merge per upstream push. The cost is a force-push, which two things make recoverable: the backup tag holds every head a sync replaced, and the lease means a sync only replaces the head it rebased. A lease failure means someone pushed to the fork meanwhile: the run fails with exit status 3, overwrites nothing, and a rerun or the next upstream push retries.

The rebase linearises the fork's own non-merge commits, so merge commits in the fork's history, such as those from GitHub's "Sync fork" button, are dropped. That is intended. To restore a replaced head, fetch its tag and push it back: `git fetch origin tag fork-sync/backup-<timestamp>`, then `git push --force-with-lease=main origin fork-sync/backup-<timestamp>:refs/heads/main`.

**Cache.** The clone is a bare repository at `/repos/fork-sync/<owner>/<repo>.git`, beside the workspace's other bare clones in `/repos`, which is bind-mounted from the workspace folder and survives restarts. Each run checks out a throwaway worktree from it and removes it on exit. Delete the cache freely: the next rebase clones it again. `fork-sync-rebase` also takes `<repo>.git.lock` with `flock`.

**Queue.** The DAG has its own `fork-sync` queue, which no config defines, so runs execute one at a time and never overlap for a fork. It is not the `workspace-update` queue: the sync's push enqueues the fork's own `workspace-update-*` DAG, which then neither waits behind nor blocks the next sync.

**Permissions.** `wyrd-automation[bot]` needs contents:write on the fork, for merge-upstream and the pushes, and issues:write for the conflict issue. GitHub disables issues on a new fork: enable them in the fork's settings. Without them, the notification carries the conflict details, and reruns notify again. An upstream change under `.github/workflows/` also needs the App's workflows permission to push.

Run one by hand from the Dagu UI, or:

```sh
dagu enqueue --config /etc/dagu/config.yml /workflows/main/sub-dags/fork-sync.yml -- \
    UPSTREAM=wyrd-company/workflows FORK=boblangley/workflows
```

Test: `tests/fork-sync/sync.sh` dry-runs the DAG for the precondition, then runs `fork-sync-run` against local bare repositories standing in for upstream and the fork, with `gh` and `ntfy` stubbed on PATH. It covers the skip, not behind, the fast-forward, the rebase, dropped merge commits, a conflict, duplicate-alert suppression, issues disabled and a lease failure.

## Shared notification & thread helpers

Two shared commands live in `bin/` and are wrapped by matching sub-DAGs in `sub-dags/` so both normal workflows and out-of-band handlers share one implementation:

- **`bin/notify-send` / `sub-dags/notify.yml`:** sends an `ntfy` alert using `NTFY_TOPIC` or an on-demand OpenBao/Wyrwood read (`kv/workspace/ntfy`, field `topic`) without printing the topic.
- **`bin/t3-thread-start` / `sub-dags/t3-thread-start.yml`:** starts or reuses a local T3 Code thread with a fixed automation banner, model options (`--option`), reuse by stored ID or exact unsettled title, post-timeout reconciliation, and stripped Git operator environment variables. A lock per title keeps concurrent callers from starting two threads. A thread has no Git operator unless `--operator` (`THREAD_OPERATOR`) names one, and `--output-schema` (`OUTPUT_SCHEMA`) asks for a result: see [Agent steps](#agent-steps). In a workspace that has [Broam](#broam), it asks for the thread's budget first and waits for it. Prints `THREAD_ID`, `LINK`, and `CREATED` (or JSON with `--json`).
- **`bin/t3-thread-wait` / `sub-dags/t3-thread-wait.yml`:** waits for a thread's run to end. Fails when it ended failed, interrupted, cancelled or rolled back, when it is still idle, pending, running or waiting at the timeout, or when `t3 thread show` fails three times in a row. Prints `STATUS`, `CREATED_AT` and `REPLY_FILE`, a file holding its latest message, so Dagu never trims or expands the reply. `--result` (`READ_RESULT: "true"`) also reads and checks the agent's result: see [Agent steps](#agent-steps).
- **`bin/as-operator`:** runs a workflow step's command with its git commits and pushes made as the operator the workflow's configuration names, in place of the automation App: see [Agent steps](#agent-steps).

### Agent steps

A workflow runs an agent step by starting a thread with `t3-thread-start` and waiting for it with `t3-thread-wait`. Whom the work acts as is the workflow's configuration: the operator who reviewed and merged it named their handle there, and that is their authorization for the work it starts. An agent never registers an operator itself.

- **Commits and pushes from the thread.** `THREAD_OPERATOR: <handle>` registers that operator for the new thread, with `git-operator` and without Dagu's automation identity, which the git shim refuses inside a thread. T3 Code starts a thread's run as it creates it, so the registration lands a moment after the agent starts: the prompt tells it to wait until `git operator` names the operator before its first git command. A reused thread is registered before the message is sent, and one already registered to someone else fails the step. `t3-thread-start` records each registration it makes, in [a folder that outlives a rebuild](#broam), writing the record before it registers and holding a lock per thread id from the ownership check through the send. A thread it registered for a workflow's operator is never reused by a call that names another operator or none: that call fails before anything is sent. A registration that was interrupted or failed leaves the thread the workflow's (fail closed). A record that no longer matches the registration, because the thread was unregistered or given to another operator by hand, is cleared. A thread registered by hand is reused as before. Without `THREAD_OPERATOR` the thread has no operator, and the git shim refuses its commits and pushes.
- **Commits and pushes as the agent's bot.** [`t3-thread-bot <thread-id> <harness>`](bin/t3-thread-bot) lets a thread commit and push as the GitHub App of its agent, for work that no person directs, in the repositories of the workspace's own organisation (`org` in `/etc/workspace/config.yml`). A fork's workspaces have the fork's organisation and bots, and need tokens that the fork's operators sign. The authority is the Kynes token an operator signed for the workflow, by its DAG name (`dagu-workflow:<name>`), with the grant `commit-as-bot=<org>` that may be passed on. It is in the field `token` of `kv/workspace/kynes/<org>/<name>`, with the organisation in lower case, which the workspace's Wyrwood policy has to let it read. The script gives the thread its own copy for 30 days, and the agent never sees a token. The git shim checks the copy on every commit and push, so revoking the workflow's token stops all its threads. Run `t3-thread-bot check [<owner>]` before starting a thread, so that a missing or revoked token, one signed by somebody who is no operator of the workspace, or a repository of another owner fails the step first. It prints `SIGNED_BY=<handle>`, the operator who answers for the work. It never registers a person instead. It takes the address of the Kynes service from the container's environment. `dependency-updates-handle` and `standard-workspace-manager` use it.
- **Commits and pushes from the workflow's own steps.** `as-operator <handle> <command>` runs the command with Dagu's automation identity removed (`GIT_OPERATOR`, the App's author and committer, and the `GIT_CONFIG_*` that send GitHub remotes over HTTPS with the App's credential) and the operator selected, so the git shim commits with their name and email and pushes over SSH with their key from the Wyrwood SSH agent (`SSH_AUTH_SOCK` defaults to `/run/wyrwood/ssh-agent.sock`, which Dagu does not pass to steps). `gh` stays the workspace's App. It is refused inside a T3 thread, and when the first `git` on `PATH` is not the workspace's git shim, which is what applies the operator: a DAG that sets its own `PATH` builds it from `HOST_PATH` and keeps `~/.local/bin`, as `base.yml` does, since `${PATH}` in a DAG's `env` is Dagu's own. Never name the workflow's parameter `OPERATOR`: Dagu exports parameters to every step, and the git shim would then commit as that handle in all of them.
- **The result.** `OUTPUT_SCHEMA: <file>` passes a JSON Schema to `t3 thread start --output-schema` and asks the agent to end its reply with the same object on one line, `RESULT: <json>`. `t3 thread show` does not return the schema output, so the `RESULT:` line is the result. Write the schema for one line of JSON.
- **The wait.** `READ_RESULT: "true"` on `t3-thread-wait` ends the step on the first of: the thread ended failed, interrupted, cancelled or rolled back; it waits on a person (a pending request, even once the thread has completed); `TIMEOUT_SEC` ran out; the reply's last line is not `RESULT: ` followed by exactly one JSON object; the agent reported a failure; or a commit or pull request it reported is not on GitHub as reported. `RESULT_FILE` holds the result object, as one line of JSON, whenever one was read, even when the wait then fails on it; the sub-DAG still fails. Poll as the design asks, such as `INTERVAL_SEC: "15"`. Each read (the polls and the GitHub checks) writes to a file, not a pipe, under `timeout --foreground`, with SIGKILL 0.25 s after SIGTERM. So a read that ignores SIGTERM, or a child of it that keeps its output open, cannot hold it: the read ends within `TIMEOUT_SEC` + 0.25 s. The deadline bounds the read, not the copying of its diagnostics to the wait's stderr afterwards. A caller that leaves that stderr unread can hold the wait; a Dagu step's output goes to log files, which do not. A read's output is what is in its file after it exits, so the verdict assumes the reading command wrote its whole reply before exiting, as `t3` and `gh` do. At the wait's own deadline the read is killed, and a child it started in the step's process group may run on until the step ends. On a Dagu cancellation or step timeout, Dagu's SIGKILL of the step's group ends both. A child in a session of its own survives either, and outside Dagu nothing ends it. Without `READ_RESULT` the wait runs exactly as before, with the same outputs and no `RESULT_FILE`.

The wait reads these fields of the result, so a schema that uses them must give them this shape; any other field, and any other `status`, is the caller's. A list that is present must be a list of objects, even when empty; an absent one counts as empty:

| Field | Shape | The wait fails when |
| --- | --- | --- |
| `status` | string | it is `failed`; `reason` says why |
| `commits` | list of `{"repository": "owner/name", "sha": "<40 hex>", "branch": "<name>"}`, `branch` optional | a commit is not in the repository; or the branch named is not a valid branch name, has no `refs/heads/<name>` ref (a tag or a sha does not count), or its tip is neither the commit nor a descendant of it |
| `pull_requests` | list of `{"repository": "owner/name", "number": <n>, "branch": "<name>", "sha": "<40 hex>"}`, `branch` and `sha` optional | a pull request does not exist, or its head is not the branch or sha named |

The claims are read with the workspace's `gh`, as its GitHub App. A check on what a claim means beyond that, such as who authored the commit, is the caller's.

```yaml
- id: start
  action: dag.run
  with:
    dag: t3-thread-start
    params:
      PROJECT: /workspace/kaizen/kaizen
      TITLE: "<what the step does> (${DAG_RUN_ID})"
      MESSAGE_B64: ${MESSAGE_B64}
      PROVIDER: codex
      MODEL: gpt-6.1-terra
      OPTIONS: reasoningEffort=medium
      THREAD_OPERATOR: ${COMMIT_AS}   # from the workflow's configuration
      OUTPUT_SCHEMA: /path/to/result.schema.json
  output: START
- id: wait
  depends: [start]
  action: dag.run
  with:
    dag: t3-thread-wait
    params:
      THREAD_ID: ${START.outputs.THREAD_ID}
      TIMEOUT_SEC: "1800"
      INTERVAL_SEC: "15"
      READ_RESULT: "true"
  output: WAIT
- id: use
  depends: [wait]
  env:
    - RESULT_FILE: ${WAIT.outputs.RESULT_FILE}
  run: jq . "$RESULT_FILE"
```

## Broam

[Broam](https://github.com/wyrd-company/broam) divides the weekly limits of our coding-agent subscriptions into budgets for projects and epics. In a workspace that joined it, which `~/.config/broam/hook.yml` shows, `t3-thread-start` asks it for each run. The start waits while its budget is closed and begins with the model that Broam names, among those that the caller lists. When Broam cannot be reached, it begins anyway. A repeat with the same request ID starts no second thread or turn. In a workspace without that file nothing asks, and every caller works as if Broam did not exist.

- **For a caller:** pass `WORKFLOW` and the model, and list other models in `ALSO_MODELS` when they may do the work too. Give the calling DAG a `timeout_sec` that allows for the wait.
- **For a workspace:** a person sets on Broam's budget page what each T3 Code project counts in, and no caller repeats it. `/workflows/local/broam.yml` turns on what [`bin/broam-events`](bin/broam-events) does with Broam's events: tell people of gates that change and of held resets that are worth claiming, and queue the DAG of work that Broam releases to use up what would expire. It claims no reset itself. Nothing of this is on by default.
- **Its login:** a start that asked Broam is sent with `t3c`, and `t3-thread-start` has a login of its own for that in `~/.local/state/t3-thread-start/t3c/`, which it makes with `t3 auth pairing create` when there is none, or ahead of time with `--prepare`. The profile that is current in the workspace is left alone, as other tools make read-only ones. Without such a login nothing starts, since only `t3c` can repeat a start safely.
- **Where the state is:** `t3-thread-start` keeps the operators it registered, what it claimed and what it sent in `operators/`, `claimed/` and `begun/` of `~/.local/state/t3-thread-start/`, and `broam-events` what people were told in `~/.local/state/broam-events/`. A rebuild of the container empties most of `~/.local/state`, so each file has a copy in a folder of the same name in `~/.local/share/dagu`, which is a mount. The next start, or event, brings the copies back, and `t3-thread-start --prepare`, which failure triage runs every few minutes, takes over what a script of before wrote: what was claimed before a rebuild is given back or begun after it. A folder that `XDG_STATE_HOME` or `BROAM_EVENTS_STATE` names has no copies.

[skills/broam](skills/broam/SKILL.md) has the steps, the options, a DAG for ready work and what each message means. `tests/broam/test.py` runs the scripts against stand-ins for Broam, T3 Code and Dagu.

## Dagu failure triage

`bin/dagu-failure-triage` handles `dag.run.failed` and `dag.run.partially_succeeded` events delivered by Dagu's built-in notification command channel (`dagu-failure-triage handle --config /etc/dagu/triage.json`), and drains queued incidents after T3 outages or rate-limit deferrals via `sub-dags/dagu-triage-recover.yml` (`dagu-failure-triage recover`). It runs under `/usr/bin/python3 -I` to use Debian's `python3-jinja2` and renders its thread launch prompt and follow-up messages from templates under `prompts/dagu-failure-triage/` (including the static `release-lookup-instructions.md` for `standard-release-watch`).

- Triage verifies recovery from transient failures and retries only when replay is side-effect-free. For persistent or uncertain failures it delegates implementation and testing to `gpt-6.2-sol` at high effort. After verifying recovery, triage starts an independent top-level thread in the owning project if a concrete change can prevent recurrence, then settles its own thread. Commits and pushes require operator adoption. Release lookups follow the watcher’s scheduled retries.
- Deduplicates events under an exclusive file lock (`triage.lock`) with atomic state writes, coalesces parent/child failures for the same root run, resolves durable log paths from persisted Dagu status (never `EXECUTION_LOG`) inside configured log roots, and never includes raw output, params, or secrets in prompts or alerts.
- Enforces storm control: one open thread per DAG, at most one repeat digest every 6 hours, at least 6 hours between threads for the same DAG, and at most 5 new triage threads per workspace per hour. Recovery opens a follow-up for undelivered failures when a thread settles and for new failures during its cooldown.
- Sends newly identified release-watch lookup failures to the open thread without waiting for the repeat digest. When a later child log cannot be read, recovery batches those runs for inspection after the digest interval, even if no further failure occurs. The batch retains up to 64 runs and reports any overflow.
- With [Broam](#broam), a launch whose budget is closed stays queued, and each recovery run asks again for every launch that waits. That is no outage: it holds up no other incident, uses none of the five threads per hour, and has an alert of its own, at most every 6 hours.
- A try through Broam that comes to nothing, whether Broam, its token or the login for its starts is at fault, sends the outage alert with the reason, and the next try of that launch goes by plain `t3`, without either. A try that was cut off or ran out of time is first repeated once through Broam, as the same request, which begins nothing twice. It finds by its title a thread that the first try began after all; in the rare case that it does not, a second triage thread is better than none. The next launch goes through Broam again.
- Falls back to a single rate-limited `ntfy` alert (at most every 6 hours) when T3 is unavailable, and excludes `dagu-triage-recover` (and any configured helpers, including child runs of excluded roots) to prevent recursion.

Tests:

- `tests/dagu-failure-triage/test.py` exercises `notify-send`, `t3-thread-start`, and `dagu-failure-triage` across deduplication, concurrency, storm control, outages, recursion, prompt-injection hygiene, and Git operator stripping.
- `tests/dagu-failure-triage/live-dagu.sh` runs an isolated Dagu 2.27 instance to verify command-channel delivery for failures, partial successes, child-only failures under passing parents, per-DAG overrides, custom `handler_on` hooks, and monitor restart catch-up.

## Release watch

A workspace reacts to GitHub releases and tags of any repository it lists in `/workflows/local/release-watches.yml`. [`standard-release-watch`](standard/standard-release-watch.yml) runs `release-watch-poll` every 15 minutes when that file exists. Webhooks for `wyrd-company` repositories arrive through a Trowel snippet that the poll writes and route through `release-watch-route`. Either way the watch's handler DAG starts once per tag: its run ID is fixed per watch, repository and tag, and Dagu refuses an ID it already has.

Handlers are built from shared steps, each usable from any DAG:

| Sub-DAG | Does |
| --- | --- |
| `gh-workflow-run` | Dispatches a GitHub workflow and waits; outputs `CONCLUSION` and `RUN_URL` |
| `artifact-wait` | Waits for an image, npm version or release asset to exist |
| `t3-thread-start`, `t3-thread-wait`, `notify` | The shared helpers above |

[skills/release-watch](skills/release-watch/SKILL.md) covers the watch list, the event a handler receives, a handler skeleton, replaying and troubleshooting. Its Toha template adds the watch list and a wiki page to a workspace:

```sh
toha apply /workflows/main/skills/release-watch <worktree of workspace/<slug>> --trust
```

Tests: `tests/release-watch/watch.sh` runs `release-watch` against `file://` fixtures (recorded T3 Code feeds and generated ones) with `dagu` and `notify-send` stubbed. It covers parsing, first polls, the latest link, prereleases, coalescing, the feed gap, failed and duplicate enqueues and their pending retries, replay, webhook routing and the Trowel snippet. `tests/release-watch/standard-dag.sh` verifies the standard schedule with an older shared script in an isolated Dagu run. `tests/reactions/reactions.sh` runs `gh-workflow-run` and `artifact-wait` with `gh`, `curl` and `npm` stubbed, checks `t3-thread-start`'s per-title lock, operator registration and output schema and each ending of `t3-thread-wait`, with and without `--result`, with `t3` and `gh` stubbed and the workspace's git shim against a scratch home, runs the `t3-thread` sub-DAGs in a scratch Dagu with the new parameters and with an existing caller's, and dry-runs the release-watch sub-DAGs. `tests/as-operator/as-operator.sh` runs `as-operator` with Dagu's automation identity in the environment and checks that a step's commit and push are the operator's.

## Upstream watch

Issues and pull requests we raise in repositories outside Wyrd Company are listed in `/workflows/local/upstream-watches.yml`. The standard workflow `standard-upstream-watch` polls them every 15 minutes, and closed ones once a day. For each item that changed, `upstream-watch-handle` sends the item link and summary to T3. It uses the configured thread ID when supplied and otherwise opens or reuses a thread in the watch's project. Add a watch with `upstream-watch add <url> --project <path>` right after posting. [skills/upstream-watch](skills/upstream-watch/SKILL.md) covers how to update a watch's destination or handling prompt, what counts as a change and when a watch ends. The procedure for raising and answering outside issues is the `upstream` skill in the skills repository.

Run `tests/upstream-watch/watch.py` to exercise a fake GitHub API and the Dagu delivery workflow with T3 stubbed.

## Memory push

Mnemonic commits a project's memories to that project's branch of the `memory` repository and never pushes it (`mutationPushMode: main-only`), so the nightly Kaizen run could read only the vault's `main`. `bin/memory-push`, run by `sub-dags/memory-push-run.yml`, pushes every store in a workspace: the vault clone and each worktree of `/repos/memory.git`, found on every run. A store behind its upstream is rebased in a throwaway worktree, so a conflict is aborted with the store untouched; a store ahead is pushed, never forced; staged and uncommitted files are counted and never committed. A detached HEAD or a branch with no upstream is skipped and reported; a rebase that would lose a change (a merge commit's own edits) fails the store instead of moving it. One line per store, and the run fails when any store failed.

[`standard-memory-push`](standard/standard-memory-push.yml) runs in every workspace nightly at 00:30 UTC. [skills/memory-push](skills/memory-push/SKILL.md) has the details.

`tests/memory-push/push.sh` exercises synchronization, skipped stores, conflicts, uncommitted files, refused and concurrent pushes, multiple push destinations, failed fetches, corrupt Git objects and dry runs in temporary repositories. It wraps Git to verify that pushes are never forced.

## Dependency updates

A workspace that lists repositories in `/workflows/local/dependency-updates.yml` reviews their Renovate pull requests. An agent reads each update's release notes before it merges, and a fixer takes any update with findings, or one that needs a rebase Renovate does not make. Without the file, nothing runs. [Setting up a workspace](skills/dependency-updates/references/setup.md) has the steps and what to check first.

```yaml
operator: <handle>              # whom the threads contact when they need a decision
repos:                          # the repositories whose updates are reviewed
  <owner>/<name>: <project>      # the T3 project its review threads open in: a path in it, or its ID
project: <project>              # optional: for a repository mapped to nothing
```

Map each repository to the T3 project that holds its checkout, so its reviewer opens beside the code: the repository's own folder, such as `/workspace/<project>/<name>`, when it is a T3 project, as T3 resolves a path to the most specific project that contains it. `repos` may also be a plain list, each using `project`. A repository whose project T3 does not have fails its handle run before the run takes the review slot, so it holds back no other repository. A thread already started stays in its project when the map changes.

The review Apps come from `harnesses.antigravity` and `harnesses.claude` in `/etc/gh-vault-agent-app-token/config.yml`, which workspace-ansible renders for the workspace's organisation. Handle and merge runs fail if either login is missing or invalid or has no entry under `apps`.

- [`standard-dependency-updates`](standard/standard-dependency-updates.yml) runs daily. It writes a Trowel snippet that sends the owner's `workflow_run.completed` events to `dependency-updates event`, and queues each listed repository with an open update: for repositories with no CI, and missed events.
- `dependency-updates event` queues [`dependency-updates-handle`](sub-dags/dependency-updates-handle.yml) only for a Renovate branch of a listed repository.
- The handle run reviews the lowest-numbered update whose checks have all finished, and whose head has no review yet. It messages the update's saved thread, or starts a new one titled `Renovate: <owner/repo>#<number> at <head>` on `gemini-4-neon` at medium effort; it never finds a thread by title. Each new thread's title ends with an attempt ID, recorded before the launch, so a run whose launch answer was lost adopts that thread instead of starting a second one. The saved threads can still be lost, such as to a workspace rebuild, so before it reviews a head a reviewer runs `dependency-updates other-reviewer <url>`; when an older reviewer thread for the pull request is still active, it passes that thread the head and settles itself. That holds for an older thread on a previous reviewer provider too, although its approval no longer counts for a merge; once an operator settles it, the next head gets a reviewer on the current one. It lets the thread commit as its agent's bot ([`t3-thread-bot`](#agent-steps)), and holds the review slot until the head has a verdict from either configured review App (an approval, a request for changes, or a comment review beginning `Escalated:`), or the pull request moved on or closed: a finished turn is not enough. A new head sent to a saved thread is marked as being sent; when the send fails, the next run checks the thread's messages for that head, and sends it again when it is not there. Every handle run shares the `dependency-updates` queue and first waits on any slot still held, in any repository, so one review thread runs at a time. A slot is freed when its thread fails, uses another provider, or T3 no longer has it (the head is sent again, to a new thread when T3 lost it or its provider changed), or when an operator settles or archives the thread: that is how to free a stuck slot by hand. If a waited run is cancelled, the handler checks again whether the thread was settled or archived or the review ended; in those cases it keeps the head and does not report a failure.
- The first four-hour wait timeout for an open review fails the handle run and alerts. Later runs keep waiting on that review. If the wait times out again, the run logs that it deferred and exits successfully with the slot still held. Other wait errors still fail the run.
- An agent merges with `dependency-updates merge <url> <head> <base> <base-commit>`, which runs [`dependency-updates-merge`](sub-dags/dependency-updates-merge.yml) with the automation App's token and waits for the outcome. The merge fast-forwards the base through GitHub's API. It refuses unless the repository is listed, the update is Renovate's, still at that head and still on that base, the base branch is at the base commit the assessed diff started from or a later commit the head contains, and the checks and status contexts on that commit passed (a head with no checks must be an hour old). When Actions run history is readable, the latest run of each workflow for the same trigger event and source branch counts. At least one configured review App's latest verdict on that head must approve it, and none may request changes. If GitHub rejects the ref update because it still enforces a request for changes, the workflow reports a refusal.

[skills/dependency-updates](skills/dependency-updates/SKILL.md) is what the agents follow.

Run `tests/dependency-updates/test.py` to exercise the event filter, the handle runs and their failures, the catch-up and every merge refusal, with `gh`, Dagu, T3 and `t3-thread-bot` stubbed.

## Workspace manager

The workspace manager is a kind of job, not one thread: something triggers, and a workflow starts a thread in the workspace that reacts. [`bin/workspace-manager`](bin/workspace-manager) runs the triggers, and [skills/workspace-manager](skills/workspace-manager/SKILL.md) is what the threads follow. Its one job so far keeps each workspace reconciled with the workspace standard, `standards/references/workspace.md` in skills. Every workspace runs it, with no setup.

- [`workspace-update-dotfiles`](sub-dags/workspace-update-dotfiles.yml) queues [`standard-workspace-manager`](standard/standard-workspace-manager.yml) after each push it applies, and that workflow also runs daily. It runs `workspace-manager standard`, which compares the standard in the skills copy (`~/.local/share/skills/base`) with the commit the workspace was last reconciled with. When the file has not changed, it records the new commit and starts nothing.
- When the file changed, or the workspace was never reconciled, it starts a thread in the workspace's own T3 project, `/workspace`, on `gemini-4-neon` at high effort, and lets it commit as its agent's bot ([`t3-thread-bot`](#agent-steps)). It asks the operator who signed that token when it needs a decision. The thread reconciles the workspace, commits straight to its `workspace/<name>` branch, reports what it changed to the workspace's Discord forum, and runs `workspace-manager reconciled <commit>`.
- One thread runs at a time. While it is open, no other starts; it is done when it records its commit, or an operator settles or archives it. A thread open for a day sends one notification. The title ends with an attempt ID recorded before the launch, so a launch whose answer was lost is adopted, not started twice.

`workspace-manager status` prints the job's state, kept in `~/.local/state/workspace-manager/standard.json`. Run `tests/workspace-manager/test.py` to exercise it against a scratch skills repository, with T3, `t3-thread-bot`, `notify-send` and Dagu stubbed.

## Docker prune

[`standard-docker-prune`](standard/standard-docker-prune.yml) runs daily at `04:15` and calls [`bin/docker-prune`](bin/docker-prune) to prune stopped containers, unused networks, unused images, and BuildKit build cache older than `168h` (overrideable with `UNTIL`, or previewed with `DRY_RUN=1`) while leaving volumes untouched. The step's precondition calls `docker-prune --check`, which reads `docker` from `/etc/workspace/config.yml` (falling back to `/etc/s6-overlay/s6-rc.d/docker-in-docker` on pre-rebuild workspaces) so only `docker-in-docker` workspaces run it and `none` or `docker-outside-of-docker` workspaces skip cleanly without touching a host Docker socket. Run `tests/docker-prune/test.sh` to exercise detection, prune commands, dry runs, failure handling, and isolated Dagu runs.
