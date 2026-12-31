---
name: broam
description: Use when a workflow should ask Broam for its budget before it starts a T3 Code thread, when a workspace turns Broam on for its workflows, when a DAG should run as ready work or people should hear of gates and held resets, or when a start waits, is refused or began without asking. Covers what a caller of t3-thread-start passes, /workflows/local/broam.yml, broam-events and troubleshooting. Not for how Broam divides budgets or how an agent asks for a delegate (Broam's own documentation).
---

# Broam

[Broam](https://github.com/wyrd-company/broam) divides the weekly limits of our coding-agent subscriptions into budgets. In a workspace that has it, `t3-thread-start` asks for a start before a run begins, waits while the budget is closed, and begins with the model that Broam names. In any other workspace it works as if Broam did not exist.

| Part | Where | What it does |
| --- | --- | --- |
| `t3-thread-start` | `bin/`, `sub-dags/` | Asks, waits and starts the thread |
| `broam-events` | `bin/` | `trowel`, `check`, `receive`, `handle`: acts on what Broam publishes |
| `broam-event` | `sub-dags/` | The workflow that `broam-events receive` queues for each event |
| `broam_client.py` | `bin/` | Broam's address and token, and the rules for asking it. The scripts share it |

## Turn it on

1. **Starts.** `broam-hook setup <address>` has the workspace join Broam and writes `~/.config/broam/hook.yml` with `broam-url` and `token`. From then on every start asks. Without that file, or `/etc/broam/hook.yml`, none does. `t3c` 0.3.5 or newer has to be signed in to the workspace's T3 Code.
2. **Budgets.** A person sets on Broam's budget page, under **Covers**, which budget each T3 Code project of the workspace counts in. A start names its project or its thread, and Broam goes by that, so no workflow repeats it. What nothing covers counts in Unassigned.
3. **Events,** each only when you want it, in `/workflows/local/broam.yml` on the workspace's branch. Then run `broam-events trowel`, which writes `/etc/trowel/conf.d/50-broam-events.yml`. Run it again after each change here. With none of these keys it removes the snippet.

   ```yaml
   gates: [storefront]                  # tell people when these budgets' gates change, or `all`
   resets: true                         # tell people of a held reset that is worth claiming
   ready:                               # the DAG for each piece of work that a person may mark as ready
     workflows: {accessibility-pass: accessibility-pass}
     owners: {docs-site: docs-site-next}
   ```

   Every workspace hears every event. Turn `gates` and `resets` on in the one workspace whose people should be told, or they are told several times.

## What a caller passes

The names are those of the command. The sub-DAG has the same as params: `WORKFLOW`, `WORK_TYPE`, `BROAM_OWNER`, `ALSO_MODELS`, `REQUEST_ID`, `LAUNCH_ID` and `WAIT_LIMIT_SEC`.

- **`--workflow`, always.** Broam offers the workflows that it has seen by name as ready work, so without it nobody can mark this one.
- **`--provider` and `--model`, always for a new thread.** This is the one model that the work may use. Without them the project's default model is taken, and when it has none, the start does not ask.
- **`--also provider/model,option=value`** for each other model that may do the work, in your order. Name another provider's only when the thread may also move there later, because Broam moves a thread that is held to a provider that its start listed.
- **`--work-type`** for what the work is, such as `review`. Without it, it is what Broam has an existing thread down for, and otherwise the workflow's name.
- **`--owner`** only when the work is for another product or epic than its thread or project, or for `unassigned`. A new thread keeps it as its own then, and no longer follows its project.
- **`--request-id`** when a repeat of the work would not be the same Dagu run. A repeat with the same ID joins the first run and begins nothing, so a script that starts threads keeps the ID until it knows the thread. For the same reason `--retry-failed-turn` tries a turn again only with an ID other than the one that began it. When nobody knows whether the first command arrived, it sends that same command again, with its model, also when Broam is back or the call lists other models by now. The default is this Dagu run's ID, which `dagu retry` keeps.
- **`--wait-limit`** for a caller that cannot wait. It exits 75, and the same request ID keeps the place in the line when it asks again within ten minutes.

A start can wait for days. Give the calling DAG a `timeout_sec` that allows for that, and bound its other steps by themselves. A script that starts threads uses `fail_after` and `no_deadline` of `broam_client.py`.

`--output-schema` still has the agent end with its `RESULT:` line, but `t3c` cannot pass the schema to T3 Code, so an admitted run has no structured output beside that.

## A DAG for ready work

`broam-events` queues it with `LAUNCH_ID` and `WORKFLOW`, which is empty for an owner's work. It hands both to `t3-thread-start`, which begins the work only when Broam admits it, whatever else happens. Otherwise it succeeds with an empty `THREAD_ID` and `CREATED=false`, and what follows needs a precondition:

```yaml
params:
  - LAUNCH_ID: ""                       # empty in a run by schedule or by hand, which then waits like any other
  - WORKFLOW: accessibility-pass
steps:
  - id: start
    action: dag.run
    with:
      dag: t3-thread-start
      params:
        PROJECT: /workspace/storefront/app
        TITLE: "Accessibility pass (${DAG_RUN_ID})"
        MESSAGE: Read and follow docs/accessibility-pass.md.
        PROVIDER: codex
        MODEL: gpt-6.2-sol
        WORKFLOW: ${WORKFLOW}
        LAUNCH_ID: ${LAUNCH_ID}
    output: THREAD
  - id: done
    depends: [start]
    preconditions:
      - condition: "${THREAD.outputs.CREATED}"
        expected: "true"
    action: dag.run
    with:
      dag: t3-thread-wait
      params:
        THREAD_ID: ${THREAD.outputs.THREAD_ID}
```

The DAG's other steps run without an admission, so put nothing before `start` that costs anything or must not happen twice.

## When something is off

| What you see | What it is |
| --- | --- |
| `waits for its budget: …` | A decision, with the reason, and the time when that is known. It goes on by itself |
| `Broam cannot be reached …, so this starts without it` | Broam was silent for five seconds twice, or for two minutes while the start waited. Its first model is used |
| `starts without asking Broam: …` | The model is not known: the caller names none, and the project has no default. Broam's hook still decides the thread's turn when it begins |
| `t3 made no login for t3c`, `t3c auth pair failed`, `starts through Broam need t3c …` | Nothing was asked and nothing began. `t3-thread-start --prepare` tries it again and says what is wrong. Try `t3 auth pairing create --scope orchestration:read --ttl 1m` as the user that owns the server |
| `Broam refuses the start: …` | The request is wrong, such as a provider or a model that T3 Code does not have here. Nothing began. Correct the caller |
| `the start was admitted for …, which this call does not list …` | An earlier call with this request ID listed other models. That start is given back, and this call's models are asked for |
| `nothing begins: …` | Ready work that was not admitted. Broam offers it again |
| `this ready work is still claimed …` | It was given up, and Broam did not answer to take it back. The next start in this workspace gives it back, whatever it is for |
| `… joins the run if it began` | T3 Code gave no clear answer. Retry the Dagu run, or repeat the call with the request ID that it names |
| Exit 75 | The start still waits after `--wait-limit` |

What a start sent, or was about to send, is in `~/.local/state/t3-thread-start/begun/`, a file for each request ID. Ready work that was asked for and not sent is in `claimed/` beside it, until it is sent or given back. What people were told is in `~/.local/state/broam-events/`. Each file has a copy in a folder of the same name in `~/.local/share/dagu`, which a workspace keeps when its container is rebuilt. After a rebuild the next start, or event, brings the copies back. A held reset is told once for each event ID, for ever. Deleting `resets.json` tells people again.

Test: `tests/broam/test.py`, with stand-ins for Broam, T3 Code and Dagu.
