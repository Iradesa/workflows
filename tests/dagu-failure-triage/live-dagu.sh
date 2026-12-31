#!/usr/bin/env bash
# End-to-end verification against an isolated local Dagu 2.27 instance.
#
# Exercises:
# - parent DAG calling shared sub-dags `notify` and `t3-thread-start` via `call:`
# - failed DAG with custom handler_on -> 1 T3 thread
# - partially succeeded DAG (continue_on: failure) -> 1 T3 thread (delivered after Dagu's 2m digest window)
# - clean success DAG -> ignored (0 triage threads)
# - aborted DAG (stopped mid-run) -> ignored (0 triage threads)
# - child-only failure under a passing parent (continue_on mark_success) -> 1 T3 thread with --sub-run-id
# - per-DAG notification override with merged triage subscription -> 1 T3 thread
# - monitor restart catch-up -> pending event delivered after Dagu server restart
#
# Usage: tests/dagu-failure-triage/live-dagu.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d /tmp/agent.XXXXXXXX)"
pid=""
cleanup() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/dags" "$tmp/subdags" "$tmp/home" "$tmp/stubs" "$tmp/stub-state" "$tmp/triage-state"
cp "$root/sub-dags/notify.yml" "$root/sub-dags/t3-thread-start.yml" "$tmp/subdags/"

cat >"$tmp/stubs/t3" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
db_file = Path(os.environ["STUB_STATE"]) / "t3.json"
db = json.loads(db_file.read_text()) if db_file.exists() else {"next_id": 1, "threads": []}
args = sys.argv[1:]
if args[:2] == ["thread", "list"]:
    print(json.dumps(db["threads"])); sys.exit(0)
if args[:2] == ["thread", "show"]:
    for t in db["threads"]:
        if t["threadId"] == args[2]:
            print(json.dumps(t)); sys.exit(0)
    sys.exit(1)
if args[:2] == ["thread", "start"]:
    title = ""
    for i, a in enumerate(args):
        if a == "--title": title = args[i+1]
    msg = sys.stdin.read()
    tid = f"live-{db['next_id']}"; db["next_id"] += 1
    t = {"threadId": tid, "title": title, "link": f"https://app.t3.codes/threads/live/{tid}", "status": "running", "settled": False, "initialMessage": msg}
    db["threads"].append(t)
    db_file.write_text(json.dumps(db, indent=2))
    print(json.dumps(t)); sys.exit(0)
sys.exit(2)
PY
chmod +x "$tmp/stubs/t3"

cat >"$tmp/stubs/ntfy" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_STATE}/ntfy.log"
SH
chmod +x "$tmp/stubs/ntfy"

cat >"$tmp/base.yml" <<YAML
env:
  - HOST_PATH: \${PATH}
  - PATH: "$tmp/stubs:$root/bin:\${HOST_PATH}"
  - STUB_STATE: "$tmp/stub-state"
  # Or t3-thread-start writes to the workspace's own state, and asks the workspace's own Broam
  - XDG_STATE_HOME: "$tmp/state"
  - BROAM_HOOK_CONFIG: /dev/null
  - NTFY_TOPIC: "fixture-topic"
YAML

cat >"$tmp/config.yml" <<YAML
skip_examples: true
auth:
  mode: none
paths:
  base_config: $tmp/base.yml
  dags_dir: $tmp/dags
  alt_dags_dir: $tmp/subdags
YAML

cat >"$tmp/triage.json" <<JSON
{
  "enabled": true,
  "workspace": "fixture",
  "dagu_config": "$tmp/config.yml",
  "dagu_public_url": "https://workflows.fixture.wyrd.internal",
  "dagu_data_dir": "$tmp/home/data",
  "dagu_log_roots": ["$tmp/home/logs"],
  "t3_project": "/workflows/local",
  "t3_provider": "antigravity",
  "t3_model": "gemini-4-neon",
  "t3_options": ["thought_level=high"],
  "state_dir": "$tmp/triage-state",
  "escalation_target": "boblangley",
  "max_threads_per_hour": 10,
  "excluded_dags": ["dagu-triage-recover"]
}
JSON

cat >"$tmp/hook.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
export PATH="$tmp/stubs:$root/bin:\$PATH"
export STUB_STATE="$tmp/stub-state"
export XDG_STATE_HOME="$tmp/state" BROAM_HOOK_CONFIG=/dev/null
export NTFY_TOPIC="fixture-topic"
exec "$root/bin/dagu-failure-triage" handle --config "$tmp/triage.json"
SH
chmod +x "$tmp/hook.sh"

# 1. Parent DAG exercising `call:` on both shared sub-DAGs under Dagu's default shell setup.
cat >"$tmp/dags/call-shared-subdags.yml" <<'YAML'
steps:
  - name: call-notify
    call: notify
    params:
      TITLE: "Shared notify test"
      MESSAGE: "hello from parent"
      PRIORITY: "default"
  - name: call-thread
    depends: [call-notify]
    call: t3-thread-start
    params:
      PROJECT: "/workflows/local"
      TITLE: "Shared sub-dag test thread"
      MESSAGE: "hello from t3-thread-start sub-dag"
      PROVIDER: "antigravity"
      MODEL: "gemini-4-neon"
      OPTIONS: "thought_level=high"
YAML

# 2. Clean success DAG
cat >"$tmp/dags/ok-dag.yml" <<'YAML'
steps:
  - name: pass
    run: "echo ok"
YAML

# 3. Aborted DAG (stopped mid-run)
cat >"$tmp/dags/abort-dag.yml" <<'YAML'
steps:
  - name: wait-forever
    run: "sleep 30"
YAML

# 4. Partial success DAG
cat >"$tmp/dags/partial-dag.yml" <<'YAML'
steps:
  - name: soft-fail
    run: "echo partial && exit 1"
    continue_on:
      failure: true
  - name: finish-ok
    depends: [soft-fail]
    run: "echo ok"
YAML

# 5. Failure with custom handler_on
cat >"$tmp/dags/fail-custom-handlers.yml" <<'YAML'
steps:
  - name: fail-step
    run: "echo fail && exit 1"
handler_on:
  failure:
    run: "echo custom-failure-handler"
  exit:
    run: "echo custom-exit-handler"
YAML

# 6. Child-only failure under passing parent
cat >"$tmp/subdags/child-fail.yml" <<'YAML'
steps:
  - name: child-boom
    run: "echo child && exit 1"
YAML

cat >"$tmp/dags/parent-passing-child-fail.yml" <<'YAML'
steps:
  - name: call-child
    call: child-fail
    continue_on:
      failure: true
      mark_success: true
  - name: finish
    depends: [call-child]
    run: "echo done"
YAML

# 7. Per-DAG notification override
cat >"$tmp/dags/dag-with-override.yml" <<'YAML'
steps:
  - name: override-boom
    run: "echo override && exit 1"
YAML

# 8. Restart catch-up DAG
cat >"$tmp/dags/restart-catchup.yml" <<'YAML'
steps:
  - name: catchup-boom
    run: "echo catchup && exit 1"
YAML

port=$((18100 + RANDOM % 1000))
start_dagu() {
    DAGU_COORDINATOR_ENABLED=false DAGU_HOME="$tmp/home" \
        dagu start-all --host 127.0.0.1 --port "$port" --config "$tmp/config.yml" >"$tmp/dagu.log" 2>&1 &
    pid=$!
    for _ in $(seq 1 40); do
        if curl -fsS "http://127.0.0.1:$port/api/v1/health" >/dev/null 2>&1; then return 0; fi
        sleep 0.25
    done
    cat "$tmp/dagu.log" >&2
    return 1
}

stop_dagu() {
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        pid=""
    fi
}

start_dagu

ch_id=$(curl -fsS -X POST "http://127.0.0.1:$port/api/v1/notification-channels" \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"dagu-failure-triage\",\"type\":\"command\",\"enabled\":true,\"command\":{\"command\":\"$tmp/hook.sh\"}}" \
    | jq -r '.id')

curl -fsS -X PUT "http://127.0.0.1:$port/api/v1/notification-routes/global" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"routes\":[{\"id\":\"dagu-failure-triage\",\"channelId\":\"$ch_id\",\"enabled\":true,\"events\":[\"dag.run.failed\",\"dag.run.partially_succeeded\"]}]}" \
    >/dev/null

curl -fsS -X PUT "http://127.0.0.1:$port/api/v1/dags/dag-with-override/notifications" \
    -H 'Content-Type: application/json' \
    -d "{\"enabled\":true,\"events\":[\"dag.run.failed\",\"dag.run.partially_succeeded\"],\"subscriptions\":[{\"id\":\"dagu-failure-triage\",\"channelId\":\"$ch_id\",\"enabled\":true,\"events\":[\"dag.run.failed\",\"dag.run.partially_succeeded\"]}]}" \
    >/dev/null

sleep 1

# Exercise `call:` on both shared sub-DAGs first.
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/call-shared-subdags.yml" >/dev/null 2>&1
grep -Fq "hello from parent" "$tmp/stub-state/ntfy.log" || { echo "FAIL: notify sub-dag call did not fire" >&2; exit 1; }
jq -e '.threads[] | select(.title == "Shared sub-dag test thread")' "$tmp/stub-state/t3.json" >/dev/null || { echo "FAIL: t3-thread-start sub-dag call did not create thread" >&2; exit 1; }

# Start partial-dag early so its 2-minute Dagu success-digest window runs in parallel with the rest.
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/partial-dag.yml" >/dev/null 2>&1 || true

# Clean success
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/ok-dag.yml" >/dev/null 2>&1

# Real aborted run (wait until running, stop cleanly, and assert terminal Aborted status)
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" --run-id abort_run_1 "$tmp/dags/abort-dag.yml" >/dev/null 2>&1 &
abort_pid=$!
for _ in $(seq 1 20); do
    if DAGU_HOME="$tmp/home" dagu status -c "$tmp/config.yml" --run-id abort_run_1 abort-dag 2>/dev/null | grep -qi 'running'; then
        break
    fi
    sleep 0.25
done
DAGU_HOME="$tmp/home" dagu stop -c "$tmp/config.yml" --run-id abort_run_1 abort-dag >/dev/null
wait "$abort_pid" 2>/dev/null || true
abort_status=$(DAGU_HOME="$tmp/home" dagu status -c "$tmp/config.yml" --run-id abort_run_1 abort-dag 2>&1)
grep -qi 'aborted' <<<"$abort_status" || { echo "FAIL: abort-dag did not reach Aborted state: $abort_status" >&2; exit 1; }

# Failure cases
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/fail-custom-handlers.yml" >/dev/null 2>&1 || true
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/parent-passing-child-fail.yml" >/dev/null 2>&1 || true
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/dag-with-override.yml" >/dev/null 2>&1 || true

# Wait for the 3 urgent failure threads (+1 shared sub-dag thread = 4 total).
for _ in $(seq 1 40); do
    count=$(jq '.threads | length' "$tmp/stub-state/t3.json" 2>/dev/null || echo 0)
    if [ "$count" -ge 4 ]; then break; fi
    sleep 1
done

# Stop Dagu (also tests monitor shutdown flush & restart catch-up!).
# NOTE: Dagu's DrainAndStop flushes buffered batches (including partial-dag!) on graceful SIGTERM!
stop_dagu
DAGU_HOME="$tmp/home" dagu start -c "$tmp/config.yml" "$tmp/dags/restart-catchup.yml" >/dev/null 2>&1 || true
start_dagu

# Wait for restart-catchup + partial-dag (total 6 threads: 1 shared sub-dag + 5 triage threads).
for _ in $(seq 1 135); do
    count=$(jq '.threads | length' "$tmp/stub-state/t3.json" 2>/dev/null || echo 0)
    if [ "$count" -ge 6 ]; then break; fi
    sleep 1
done

titles=$(jq -r '.threads[].title' "$tmp/stub-state/t3.json" 2>/dev/null || true)
total=$(jq '.threads | length' "$tmp/stub-state/t3.json" 2>/dev/null || echo 0)
echo "Created threads ($total):"
echo "$titles"

check_title() {
    grep -Fq "$1" <<<"$titles" || { echo "FAIL: missing expected thread for $1" >&2; exit 1; }
}
check_title "Shared sub-dag test thread"
check_title "fail-custom-handlers"
check_title "parent-passing-child-fail"
check_title "dag-with-override"
check_title "restart-catchup"
check_title "partial-dag"

for forbidden in ok-dag abort-dag call-shared-subdags; do
    if grep -Fq "$forbidden" <<<"$titles"; then
        echo "FAIL: $forbidden must not open a triage thread" >&2
        exit 1
    fi
done
[ "$total" -eq 6 ] || { echo "FAIL: expected exactly 6 threads total, got $total" >&2; exit 1; }

child_msg=$(jq -r '.threads[] | select(.title | contains("parent-passing-child-fail")) | .initialMessage' "$tmp/stub-state/t3.json")
grep -Fq -- "--sub-run-id" <<<"$child_msg" || { echo "FAIL: child failure missing --sub-run-id" >&2; exit 1; }
grep -Fq -- "$tmp/home/logs/" <<<"$child_msg" || { echo "FAIL: child failure missing durable log path" >&2; exit 1; }

partial_msg=$(jq -r '.threads[] | select(.title | contains("partial-dag")) | .initialMessage' "$tmp/stub-state/t3.json")
grep -Fq "dag.run.partially_succeeded" <<<"$partial_msg" || { echo "FAIL: partial-dag prompt missing dag.run.partially_succeeded" >&2; exit 1; }

echo "PASSED: live Dagu 2.27 integration test (6 exact threads: shared sub-dags, failure, partial-success, child-only failure, override, restart catch-up; 0 false positives on success/abort)"
