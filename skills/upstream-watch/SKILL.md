---
name: upstream-watch
description: Use when an issue, comment or pull request we posted to a repository outside Wyrd Company should be watched for replies, reviews, checks, labels and state changes, or when such a watch needs adding, removing or fixing. Covers the watch list, what counts as a change, the thread a change starts, when a watch ends, and troubleshooting. Not for how to raise or answer an outside issue (the `upstream` skill), our own repositories (T3's pull request watcher), or releases (release-watch).
---

# Upstream watch

A workspace lists the outside issues and pull requests it raised in `/workflows/local/upstream-watches.yml`. Every 15 minutes the standard workflow `standard-upstream-watch` runs `upstream-watch poll`. For each item that changed, it starts `upstream-watch-handle` once. That opens or reuses one T3 thread per item, titled `Upstream: <owner>/<repo>#<number>`, in the watch's project, and tells it what changed. What the thread does then is in the `upstream` skill.

| Part | Where | What it does |
| --- | --- | --- |
| `upstream-watch` | `bin/` | `add`, `remove`, `list`, `check`, `poll [--dry-run]` |
| `standard-upstream-watch` | `standard/` | The 15-minute schedule; notifies when a poll fails |
| `upstream-watch-handle` | `sub-dags/` | `t3-thread-start` and `t3-thread-wait` for one item; notifies when the thread fails |

## Add a watch

Right after posting, from the project that raised it:

```sh
upstream-watch add <issue, pull request or comment URL> --project <absolute project path> [--operator <github login>] [--note <text>]
```

Then commit `/workflows/local/upstream-watches.yml` to the workspace branch. `--operator` is the GitHub account that posted. It defaults to `$UPSTREAM_WATCH_OPERATOR`, then to the login of `gh --as-user`. A comment URL watches the issue it is on. `add` records everything already on the item as seen, so only what comes after starts a thread. Repositories in our own organisations are refused: the workspace's `org`, and on a fork its `upstream_org`, from `/etc/workspace/config.yml`, or `$ORG` when there is no config.

| Field | Meaning |
| --- | --- |
| `url` | The issue or pull request |
| `project` | Where the thread opens |
| `operator` | The GitHub login that posted for us. Its own activity is never a change |
| `added` | The date of `add` |
| `note` | Optional, for people |

## What counts as a change

`add` records whether we opened the item (`author`) or only commented on it (`commenter`), and the role stays fixed.

- **On an item we opened:** comments and their edits, description edits, closed, reopened or merged (with the close reason), labels, assignees, milestones, renames, locks, transfers, cross-references, duplicates. Pull requests add reviews, review comments and replies, reviewer requests, draft and ready, base branch changes, new commits on the head, a merge conflict, and one change when every check and status on the head commit has finished. GitHub does not say who pushed, so the head commit's committer stands in. It is the operator's own push when they committed it, even as a cherry-pick of someone else's work. A commit made in the browser counts as its author's.
- **On an item we only commented on:** comments that mention the operator, quote one of our comments, or come from a repository owner, member or collaborator, plus closed, reopened, merged and label changes. A busy issue's "+1"s start nothing.
- **Never:** anything the operator did.

All the changes one poll finds for an item start one run, up to 30, with one line each: the kind, who did it, and a link. Any more go in the next poll's run. The run passes no text from GitHub, and label names are reduced to safe characters. The thread reads the change at its link.

## When a watch ends

An open item is read every 15 minutes, and a closed one once a day. After an item has been closed for 14 days with nothing new, the poll ends its watch: `list` shows `ended` and polling stops. `upstream-watch remove <url>` stops a watch early or removes an ended one. Commit the list afterwards.

## Cost and identity

Requests use an installation token from `gh vault-agent-app-token`, minted for `$GH_LOGIN` against the workspace organisation's `workflows` repository. In Dagu, the base env sets `$GH_LOGIN` to the automation app; in an agent's shell, where it may be unset, `gh` infers the agent's app. It reads public repositories outside our installations, with 12,500 requests an hour. Each poll of an unchanged item makes two conditional requests: the item, and the page of its timeline where the next entry would land, where a cross-reference shows without changing the item. After a full page of 100, that is the empty page after it. A pull request adds three more: the pull request, and its head's check runs and commit statuses. GitHub does not count an unchanged answer against the limit. When something changed, the poll reads the item's whole timeline once.

## Running and fixing

| To | Run |
| --- | --- |
| See every watch and its last poll | `upstream-watch list` |
| Check the list | `upstream-watch check` |
| See what a poll would start | `upstream-watch poll --dry-run` |
| Read what a watch has seen | `~/.local/state/upstream-watch/<owner>_<repo>_<number>.json` |
| Retry a failed thread | `dagu retry --config /etc/dagu/config.yml --run-id <uw-...> upstream-watch-handle` |

- A run's changes are saved as `pending` before Dagu is asked to start it. Every poll starts `pending` again under the same run ID until Dagu has it, so a failed enqueue or a crash between the two neither loses the run nor starts it twice. A new failure fails the poll and notifies. The same failure again is only logged, and `list` shows it.
- A watch whose state is lost, such as after a container rebuild, records what is on the item when it is next polled, and changes since the last poll are missed. Look at the item by hand when that happens.
- The run ID is fixed by the item and its set of changes, so two polls never start the same run twice.

## Tests

`tests/upstream-watch/watch.py` runs `upstream-watch` against a fake GitHub API on localhost, with Dagu stubbed. It covers each kind of change, each request changing on its own, the commenter filter and quotes, own activity and pushes, unsafe text, a repeat poll with no change, an edit back to an earlier text, more than 30 changes, including a push and an edit, a change on a later timeline page and one that starts a new page, failed enqueues and a crash after Dagu accepts a run, the daily poll of closed items, a watch ending and an item reopening, and pull request reviews, checks, statuses and conflicts. `UPSTREAM_WATCH_BIN` runs the tests against another copy of the script. Each case works in a folder under one `/tmp/uw-*` folder, which is removed when the run ends, pass or fail. `UPSTREAM_WATCH_KEEP_TMP=1` keeps it for debugging and prints its path.
