---
name: release-watch
description: Use when a workspace should react to a GitHub release or tag, first or third party, or a Dagu DAG needs to run a GitHub workflow and wait, start a T3 thread, wait for an image or package, or send a notification. Covers the watch list, sources, matching, the event a handler gets, writing a handler from the shared steps, replaying, and troubleshooting. Not for version bumps Renovate already makes, or issues and pull requests we raised elsewhere (upstream-watch).
---

# Release watch

A workspace lists the repositories it cares about in `/workflows/local/release-watches.yml`. Shared Dagu parts in workflows main notice each new release or tag that matches and start the workspace's own handler DAG once. The handler is built from shared steps that also work on their own.

| Part | Where | What it does |
| --- | --- | --- |
| `standard-release-watch` | `standard/` | Schedules polling every 15 minutes in every workspace |
| `release-watch-poll` | `sub-dags/` | Reads each feed-sourced watch's Atom feed, starts handlers for new matches, rewrites the Trowel snippet |
| `release-watch-route` | `sub-dags/` | Routes one `release.published` webhook to webhook-sourced watches |
| `release-watch` | `bin/` | Both of the above, plus `check`, `replay`, `newer`, `run-id` and `--dry-run` |
| `gh-workflow-run` | `sub-dags/`, `bin/` | Dispatches a GitHub workflow and waits; outputs `CONCLUSION`, `RUN_URL` |
| `t3-thread-start` | `sub-dags/`, `bin/` | Shared with Dagu failure triage: starts a thread in a local project, or reuses the open one with the same title; registers `THREAD_OPERATOR` for it when given; asks for its budget in a workspace that has Broam ([skills/broam](../broam/SKILL.md)); outputs `THREAD_ID`, `LINK`, `CREATED` |
| `t3-thread-wait` | `sub-dags/`, `bin/` | Waits for a thread's run to end; fails if it ended failed, interrupted, cancelled or rolled back, or is still going at `TIMEOUT_SEC` [3600]; outputs `STATUS`, `CREATED_AT`, `REPLY_FILE` (the thread's latest message); with `READ_RESULT: "true"`, also checks the agent's `RESULT:` line and outputs `RESULT_FILE` |
| `artifact-wait` | `sub-dags/`, `bin/` | Waits for `oci:`, `npm:` or `asset:` to exist |
| `notify` | `sub-dags/`, `bin/notify-send` | Shared with Dagu failure triage: sends to the workspace's ntfy topic |

## Add release watching to a workspace

Once per workspace, from a worktree of its `workspace/<slug>` branch:

```sh
toha apply /workflows/main/skills/release-watch <worktree> --trust
```

The template adds an empty `release-watches.yml` and `wiki/release-watch.md`. Merge them like any local workflow change. When the watch list is absent, the standard scheduler skips polling and Trowel updates, and webhook routing does nothing. A malformed watch list fails the run. To remove an existing Trowel relay, keep the file and set `watches: []`.

## Add a watch

1. Add an entry to `release-watches.yml` and run `release-watch check`.
2. Copy [references/handler.yml](references/handler.yml) to `dags/<run>.yml` and keep the steps you need.
3. Run `release-watch poll --dry-run` to see what would start. The first real poll only records what is already there. To start a handler for a release that is already out, `release-watch replay` it.
4. Add a row to `wiki/release-watch.md`.

| Field | Default | Meaning |
| --- | --- | --- |
| `name` | required | Unique in the workspace: 1–32 of `a-z`, `0-9`, `-`, `_` |
| `repo` | required | `owner/name` |
| `kind` | `release` | `release` or `tag` |
| `source` | `[feed]` | `feed`, `webhook` or both; see below |
| `latest` | `false` | Also follow `/releases/latest`. Use it when the feed is noisy |
| `match.tag` | any | Regular expression the tag must contain (anchor it) |
| `match.exclude` | `[]` | Patterns that drop a tag when they match the tag or title |
| `match.prerelease` | either | `false` for releases only, `true` for prereleases only. Feeds cannot tell, so it costs an API call per matching tag |
| `coalesce` | `all` | `newest`: when several tags arrive at once, start only the newest, and never one older than the last delivered |
| `run` | required | The handler DAG's name in `dags/` |
| `params` | `{}` | Fixed values added to the handler's params. They may not reuse event names |

### Which source

- **`feed`** works for any public repository and needs no token. Each feed holds only the 10 newest entries, and a poll runs every 15 minutes. A busy repository, such as T3 Code with its nightlies and mobile builds, can push a stable release off its feed within a day or two, so set `latest: true` for stable releases. When a full feed holds nothing the watch saw before, the poll backfills from the REST API. The releases listing is only roughly in date order, so it reads back page by page until a whole page was published before a cutoff, and starts every unseen entry published since. The cutoff is the earliest entry it saw last or, if those were all deleted, a day before its last poll. It notifies if it cannot: the API fails, the gap is deeper than `RELEASE_WATCH_API_PAGES` pages of 100 (10 by default), or the whole listing lacks the entries it saw. A state file from before this change records no poll time: with its entries gone, the backfill alerts and starts nothing from the API, rather than the whole archive. The listing pages by offset, so a release deleted or published mid-read can shift entries across a page boundary: the backfill reads the listing, asking caches to revalidate, until two reads in a row agree, and alerts if three never do. It also alerts after any backfill of a `kind: tag` watch, since the tags API lists by name, not date. The API allows 60 unauthenticated requests an hour, and each backfill reads the listing at least twice, so a deep backfill of several watches at once can hit that limit and alert.
- **`webhook`** covers releases of owners whose GitHub webhook the homelab relays to NATS: today only `wyrd-company`. It is immediate, covers private repositories, and NATS keeps 30 days, so a workspace that was off catches up. Tags have no webhook route.
- **Both**: the run ID makes the second source a backstop that never starts a second run.

## The event

Every handler gets these params, plus the watch's `params`:

| Param | Example | Notes |
| --- | --- | --- |
| `WATCH` | `t3code-stable` | |
| `REPO` | `pingdotgg/t3code` | |
| `KIND` | `release` | |
| `TAG`, `VERSION` | `v0.1.14`, `0.1.14` | `VERSION` drops a leading `v` |
| `TITLE`, `URL` | | The release's name and page |
| `PUBLISHED_AT` | `2026-11-28T16:49:40Z` | Empty from the latest link |
| `PRERELEASE` | `false` | `true`, `false` or `unknown` |
| `COMMIT` | | Only from the tags API |
| `SOURCE` | `feed` | `feed`, `webhook`, `api` or `replay` |

Release notes are not a param. Whoever made the release wrote them, so a thread reads them at `URL` as untrusted text. Whether the release is newer than what the workspace uses is the handler's question: `release-watch newer A B` exits 0 when A is newer.

## Writing a handler

- Reference a sub-DAG's outputs through the step's `output:` name: `${TEST.outputs.CONCLUSION}`.
- Gate a step on an output with a precondition, as the skeleton does. To act on anything but success, match `success` with `negate: true`; listing failure values misses `neutral`, `skipped` and any GitHub adds. Dagu's regular expressions have no lookahead.
- A thread from `t3-thread-start` starts with no git operator unless `THREAD_OPERATOR` names one (the README's Agent steps), and its banner marks it as automation reading untrusted input. Say in `MESSAGE` which run started it (`${DAG_NAME}/${DAG_RUN_ID}`; inside the sub-DAG those name the sub-DAG's run) and that it must ask in Discord for an operator to adopt the change before any commit, as the skeleton does. A reaction that changes infrastructure should end in a pull request: merging it is the approval.
- `t3-thread-start` returns once T3 accepts the thread. Follow it with `t3-thread-wait`, as the skeleton does, so a thread that fails or stalls fails the run and alerts. To check the reply, have `MESSAGE` ask for a fixed last line, read it from `REPLY_FILE` in the shell (a path is safe to interpolate; the reply is not), and test it against what the thread was to do, not only what it says it did.
- Keep `handler_on.failure` calling `notify-send`, so a broken handler is never silent.
- Values you put in params are interpolated by Dagu. Inside `run:`, read params as shell variables (`"$TAG"`), which the shell does not re-evaluate.

## Running and fixing

| To | Run |
| --- | --- |
| Check the watch list | `release-watch check` |
| See what a poll would start | `release-watch poll --dry-run` |
| See the Trowel snippet | `release-watch trowel --dry-run` |
| Start a handler again for a tag | `release-watch replay <watch> <tag>` (a new run ID) |
| Retry a failed handler run | `dagu retry --config /etc/dagu/config.yml --run-id <rw-...> <dag>` |
| Find a delivery's run ID | `release-watch run-id <watch> <tag>` |
| Read what a watch has seen | `~/.local/state/release-watch/<watch>.json` |

- A tag is recorded as delivered only after Dagu accepts its run, or already has it. A failed enqueue, or a prerelease check that cannot reach the API, puts the tag in the state's `pending` list, oldest first, with the error. Every poll retries `pending` first: after the tag has fallen off the feed, while the feed is down, and for webhook-only watches. A later observation of a pending tag only fills in what it did not know.
- A new failure fails the poll, which notifies. The same failure again is only logged, so a broken handler alerts once and not every 15 minutes; read `pending` in the state file to see what is waiting.
- The Trowel snippet is validated with `trowel -validate` against the whole configuration before it replaces the live one, because one bad snippet stops every relay. Removing every webhook watch removes the snippet, but not the durable NATS consumer, `relay-<workspace>-release-watch-<owner>-dagu`. Delete that by hand if the owner will not come back.
- The API calls are anonymous: 60 an hour per address. The gh shim cannot mint tokens for owners outside our GitHub App's installations.

## Trying the steps by hand

```sh
dagu start --config /etc/dagu/config.yml /workflows/main/sub-dags/artifact-wait.yml -- ARTIFACT=npm:typescript@5.0.4 TIMEOUT_SEC=0
release-watch newer v0.1.14 v0.1.13 && echo newer
```

The tests stub every external call: `tests/release-watch/watch.sh` and `tests/reactions/reactions.sh`.
