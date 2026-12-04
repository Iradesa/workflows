---
name: upstream-watch
description: Use when an issue, comment or pull request we posted to a repository outside Wyrd Company should be watched for replies, reviews, checks, labels and state changes, or when such a watch needs adding, removing or fixing. Covers the watch list, what counts as a change, the thread a change starts, when a watch ends, and troubleshooting. Not for how to raise or answer an outside issue (the `upstream` skill), our own repositories (T3's pull request watcher), or releases (release-watch).
---

# Upstream watch

A workspace lists the outside issues and pull requests it raised in `/workflows/local/upstream-watches.yml`. Every 15 minutes `standard-upstream-watch` runs `upstream-watch poll`. For each item that changed, `upstream-watch-handle` sends the item's link and a summary of what changed to T3. By default, it opens or reuses a thread titled `Upstream: <owner>/<repo>#<number>` in the watch's project. The `upstream` skill supplies the default handling instructions.

| Part | Where | What it does |
| --- | --- | --- |
| `upstream-watch` | `bin/` | `add`, `update`, `remove`, `list`, `check`, `poll [--dry-run]` |
| `standard-upstream-watch` | `standard/` | The 15-minute schedule; notifies when a poll fails |
| `upstream-watch-handle` | `sub-dags/` | `t3-thread-start` and `t3-thread-wait` for one item; notifies when the thread fails |

## Add a watch

Right after posting, from the project that raised it:

```sh
upstream-watch add <url> --project <absolute-project-path> [--operator <github-login>] [--note <text>] [--thread-id <id>] [--prompt <text>]
```

Then commit `/workflows/local/upstream-watches.yml` to the workspace branch. `--operator` is the GitHub account that posted. It defaults to `$UPSTREAM_WATCH_OPERATOR`, then to the login of `gh --as-user`. A comment URL watches the issue it is on. `add` records everything already on the item as seen, so only what comes after starts a thread. Repositories in our own organisations are refused: the workspace's `org`, and on a fork its `upstream_org`, from `/etc/workspace/config.yml`, or `$ORG` when there is no config.

| Field | Meaning |
| --- | --- |
| `url` | The issue or pull request |
| `project` | The project used to find or open the thread when `thread_id` is absent |
| `operator` | The GitHub login that posted for us. Its own activity is never a change |
| `added` | The date of `add` |
| `note` | Optional, for people |
| `thread_id` | Optional ID of an open T3 thread in this workspace. A run fails and alerts if the thread is missing, archived or settled. See [Recover a failed destination](#recover-a-failed-destination). |
| `prompt` | Optional handling instructions sent after the item link and event summary. Replaces the default instructions. Use a YAML block scalar for multiline text. |

## Update delivery for an existing watch

Copy the ID of the T3 thread that already has the context and pass it with the instructions for future events.

```sh
upstream-watch update "$url" --thread-id "$thread_id" --prompt 'Use the standing instructions in this thread to handle this update.'
upstream-watch check
upstream-watch list
```

Set `url` to the watched issue, pull request or comment URL and `thread_id` to the destination thread ID. Omit a flag to keep its value. Pass `--thread-id ''` to return to project and title routing or `--prompt ''` to restore the default handling instructions. Commit the updated watch list to the workspace branch. The update preserves the watch's seen events and applies to new batches. Batches already saved for delivery keep the settings they were created with.

## What counts as a change

`add` records whether we opened the item (`author`) or only commented on it (`commenter`), and the role stays fixed.

- **On an item we opened:** comments and their edits, description edits, closed, reopened or merged (with the close reason), labels, assignees, milestones, renames, locks, transfers, cross-references, duplicates. Pull requests add reviews, review comments and replies, reviewer requests, draft and ready, base branch changes, new commits on the head, a merge conflict, and one change when every check and status on the head commit has finished. GitHub does not say who pushed, so the head commit's committer stands in. It is the operator's own push when they committed it, even as a cherry-pick of someone else's work. A commit made in the browser counts as its author's.
- **On an item we only commented on:** comments that mention the operator, quote one of our comments, or come from a repository owner, member or collaborator, plus closed, reopened, merged and label changes. A busy issue's "+1"s start nothing.
- **Never:** anything the operator did, or cross-references from issues and pull requests in the workspace's `org` or `upstream_org`.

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
| Retry a failed thread with the same run parameters | `dagu retry --config /etc/dagu/config.yml --run-id <uw-...> upstream-watch-handle` |

- A run's changes are saved as `pending` before Dagu is asked to start it. Every poll starts `pending` again under the same run ID until Dagu has it, so a failed enqueue or a crash between the two neither loses the run nor starts it twice. A new failure fails the poll and notifies. The same failure again is only logged, and `list` shows it.
- A watch whose state is lost, such as after a container rebuild, records what is on the item when it is next polled, and changes since the last poll are missed. Look at the item by hand when that happens.
- The run ID is fixed by the item and its set of changes, so two polls never start the same run twice.

### Recover a failed destination

If the handler reports that the destination thread is missing or closed, update the watch to route future changes to an open thread. The failed batch is already marked seen. To deliver it, start a fresh handler run using the original batch and the corrected `THREAD_ID`. A retry uses the original run's destination.

Run `dagu config --config /etc/dagu/config.yml` to find the `DAG runs` directory. Set `status_file` to the `status.jsonl` file in the failed attempt under `upstream-watch-handle/dag-runs`, matching the run ID from the alert. Set `thread_id` to the corrected ID, or an empty string to use the project's generated title. Run this only for a batch the launcher failed to deliver.

```sh
params=$(jq -ecs --arg id "$thread_id" '
  last.paramsList
  | map(split("=") | {key: .[0], value: (.[1:] | join("="))})
  | from_entries | .THREAD_ID = $id
' "$status_file") &&
  printf '%s\n' "$params" | dagu start --config /etc/dagu/config.yml --params-stdin \
    /workflows/main/sub-dags/upstream-watch-handle.yml
```

## Tests

`tests/upstream-watch/watch.py` runs `upstream-watch` against a fake GitHub API on localhost. It covers change detection, filtering, batching, enqueue recovery and the lifecycle of a watch. It also runs the Dagu delivery workflow with T3 stubbed to check that the first event opens a thread, later events reach the same thread, and explicit routing delivers the custom prompt with the item link and summary. `UPSTREAM_WATCH_BIN` selects another copy of the watcher. `UPSTREAM_WATCH_KEEP_TMP=1` keeps the test folder and prints its path.
