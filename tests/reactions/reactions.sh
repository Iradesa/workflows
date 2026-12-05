#!/usr/bin/env bash
# Exercises the reaction scripts that handler DAGs call: bin/gh-workflow-run with gh
# stubbed on PATH (tests/reactions/stubs), bin/t3-thread-start's per-title lock with t3
# stubbed, and bin/artifact-wait with curl, npm and gh
# stubbed. Also dry-runs the release-watch sub-DAGs. notify-send and t3-thread-start
# are tested under tests/dagu-failure-triage.
# Usage: tests/reactions/reactions.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d)"
trap '[ -n "${KEEP_SCRATCH:-}" ] || rm -rf "$scratch"' EXIT
export DAGU_HOME="$scratch/dagu"
export PATH="$root/tests/reactions/stubs:$root/bin:$PATH"
export GH_WORKFLOW_RUN_INTERVAL=0

failures=0
checks=0
check() { # check DESCRIPTION COMMAND...
    local what=$1; shift
    checks=$((checks + 1))
    if "$@" >/dev/null 2>&1; then
        echo "ok   $case_name: $what"
    else
        echo "FAIL $case_name: $what" >&2
        failures=$((failures + 1))
    fi
}
new_case() {
    case_name=$1
    export STUB_STATE="$scratch/$1"
    mkdir -p "$STUB_STATE"
}
is() { [ "$1" = "$2" ]; }
has() { grep -Fq -- "$2" <<<"$1"; }
logged() { grep -Fq -- "$2" "$STUB_STATE/$1"; }
run() { # run COMMAND...: leaves status in rc, stdout in out
    rc=0
    out=$("$@" 2>"$STUB_STATE/stderr") || rc=$?
}

# --- gh-workflow-run --------------------------------------------------------------

new_case workflow-success
run gh-workflow-run o/r t.yml '{"version":"0.1.14"}'
check "exits 0" is "$rc" 0
check "reports the conclusion" is "$(jq -r .conclusion <<<"$out")" success
check "and the run" is "$(jq -r .run_url <<<"$out")" https://github.com/o/r/actions/runs/42
check "sends the inputs as JSON on stdin" logged gh.log 'stdin {"version":"0.1.14"}'
check "waits for the run to complete" is "$(grep -c '^gh run view 42' "$STUB_STATE/gh.log")" 2

new_case workflow-failure
STUB_GH_CONCLUSION=failure run gh-workflow-run o/r t.yml '{}' main
check "a failed workflow still exits 0" is "$rc" 0
check "and reports failure" is "$(jq -r .conclusion <<<"$out")" failure
check "on the ref asked for" logged gh.log "--ref main"

new_case workflow-dispatch-fails
STUB_GH_DISPATCH_FAIL=1 run gh-workflow-run o/r t.yml
check "a failed dispatch exits 1" is "$rc" 1
check "and says why" logged stderr "Resource not accessible"

new_case workflow-no-url
STUB_GH_NO_URL=1 run timeout 60 gh-workflow-run o/r t.yml
check "without a run URL from GitHub it fails" is "$rc" 1
check "rather than guess which run is its own" bash -c "! grep -q 'gh run' '$STUB_STATE/gh.log'"

new_case workflow-timeout
GH_WORKFLOW_RUN_TIMEOUT=0 run gh-workflow-run o/r t.yml
check "a run that outlasts the wait reports timed_out" is "$(jq -r .conclusion <<<"$out")" timed_out

new_case workflow-bad-inputs
run gh-workflow-run o/r t.yml '[1]'
check "inputs that are not an object are refused" is "$rc" 2

# --- t3-thread-start: one thread per title under concurrency ----------------------

new_case t3-concurrent
export XDG_STATE_HOME="$STUB_STATE/xdg"
for p in /p proj-id; do
    (printf 'Go.\n' | STUB_T3_DELAY=1 t3-thread-start --project "$p" --title "same title" --json >/dev/null 2>&1) &
done
wait
check "concurrent callers with one title start one thread" is "$(wc -l <"$STUB_STATE/starts.log")" 1
unset XDG_STATE_HOME

new_case t3-link
export XDG_STATE_HOME="$STUB_STATE/xdg"
run bash -c 'printf "Go.\n" | t3-thread-start --project /p --title "a title"'
check "a new thread's link comes from thread show" has "$out" "LINK=https://t3/thread-0"
unset XDG_STATE_HOME

# --- t3-thread-wait ---------------------------------------------------------------

export T3_THREAD_WAIT_INTERVAL=0
# started: a thread from the t3 stub, its id in $id
started() { id=$(printf 'Go.\n' | XDG_STATE_HOME="$STUB_STATE/xdg" t3-thread-start --project /p --title "t" --json | jq -r .threadId); }

new_case t3-wait-completed
started
XDG_STATE_HOME="$STUB_STATE/xdg" STUB_T3_RUNNING_SHOWS=2 STUB_T3_REPLY=$'Assessed.\n   Example: ${TIMEOUT_SEC} $(id)\n\n' \
    run t3-thread-wait "$id"
check "a completed thread passes" is "$rc" 0
check "after waiting while it ran" is "$(cat "$STUB_STATE/shows.$id")" 3
check "reports the status" has "$out" "STATUS=completed"
check "when the thread was created" has "$out" "CREATED_AT=2026-11-29T01:00:00.000Z"
reply=$(sed -n 's/^REPLY_FILE=//p' <<<"$out")
check "and saves the reply to a file" test -f "$reply"
check "byte for byte, trailing newlines included" \
    cmp "$reply" <(printf '%s' $'Assessed.\n   Example: ${TIMEOUT_SEC} $(id)\n\n')

new_case t3-wait-dagu
# A parent DAG reads the reply through REPLY_FILE, as callers are told to
started
mkdir -p "$STUB_STATE/dags"
cat >"$STUB_STATE/dags/parent.yml" <<'EOT'
shell: bash
steps:
  - id: w
    action: dag.run
    with:
      dag: t3-thread-wait
      params: {THREAD_ID: thread-0, INTERVAL_SEC: "0"}
    output: W
  - id: read
    depends: [w]
    env:
      - REPLY_FILE: ${W.outputs.REPLY_FILE}
    run: cp "$REPLY_FILE" "$STUB_STATE/received"
EOT
# Through a file, as Dagu would expand it in an env value
printf '%s' '   Example: ${TIMEOUT_SEC}' >"$STUB_STATE/reply"
cat >"$STUB_STATE/base.yml" <<EOT
env:
  - STUB_STATE: $STUB_STATE
  - XDG_STATE_HOME: $STUB_STATE/xdg
  - STUB_T3_REPLY_FILE: $STUB_STATE/reply
  - PATH: $PATH
EOT
printf 'skip_examples: true\npaths:\n  base_config: %s\n  dags_dir: %s\n  alt_dags_dir: %s\n  data_dir: %s\n  log_dir: %s\n' \
    "$STUB_STATE/base.yml" "$STUB_STATE/dags" "$root/sub-dags" "$STUB_STATE/data" "$STUB_STATE/logs" >"$STUB_STATE/config.yml"
event_store=$(dagu config --config "$STUB_STATE/config.yml" --values --format json | jq -r '.[] | select(.key == "paths.event_store_dir") | .value')
if [[ "$event_store" != "$DAGU_HOME/logs/admin/events" ]]; then
    echo "Refusing to run test DAG: event store is outside the test Dagu home: $event_store" >&2
    exit 1
fi
(cd "$STUB_STATE" && dagu start --config "$STUB_STATE/config.yml" "$STUB_STATE/dags/parent.yml" >/dev/null 2>&1) || true
check "the test DAG writes events inside its isolated store" grep -Rq '"dag_name":"parent"' "$event_store"
check "a parent DAG gets the reply verbatim, indented and unexpanded" \
    cmp "$STUB_STATE/received" "$STUB_STATE/reply"

new_case t3-wait-late
started
# Running at the first show, and completed only once the deadline has passed
T3_THREAD_WAIT_TIMEOUT=2 T3_THREAD_WAIT_INTERVAL=5 STUB_T3_RUNNING_SHOWS=1 run t3-thread-wait "$id"
check "a thread that completes after the deadline fails" is "$rc" 1
check "without sleeping past the deadline" is "$(cat "$STUB_STATE/shows.$id")" 1

new_case t3-wait-subsecond
started
T3_THREAD_WAIT_TIMEOUT=1 STUB_T3_SHOW_DELAY=0.6 run t3-thread-wait "$id"
check "a completion seen 0.6 s into a 1 s timeout passes" is "$rc" 0
start=$EPOCHREALTIME
T3_THREAD_WAIT_TIMEOUT=1 T3_THREAD_WAIT_INTERVAL=5 STUB_T3_STATUS=running run t3-thread-wait "$id"
check "and a wait ends at a 1 s timeout, not the next whole second" awk -v a="$start" -v b="$EPOCHREALTIME" 'BEGIN { exit !(b - a < 1.3) }'

new_case t3-wait-clock
check "times the wait by uptime, which a wall-clock change does not move" \
    bash -c 'grep -q /proc/uptime "$1" && ! grep -Eq "EPOCHREALTIME|date \+%s|\\\$SECONDS" "$1"' _ "$root/bin/t3-thread-wait"

new_case t3-wait-overlap
started
for i in $(seq 16); do
    (XDG_STATE_HOME="$STUB_STATE/xdg" STUB_T3_REPLY="$(printf 'waiter %s\n' "$i"; printf 'line %s\n' $(seq 2000))" \
        t3-thread-wait "$id" >"$STUB_STATE/out.$i" 2>&1 || echo "$i" >>"$STUB_STATE/failed") &
done
wait
check "overlapping waits for one thread all pass" test ! -e "$STUB_STATE/failed"
check "each with a reply file of its own, whole" bash -c '
    for i in $(seq 16); do
        f=$(sed -n "s/^REPLY_FILE=//p" "$1/out.$i")
        [ "$(head -n 1 "$f")" = "waiter $i" ] && [ "$(wc -l <"$f")" -eq 2000 ] || exit 1
    done' _ "$STUB_STATE"

new_case t3-wait-slow-show
started
T3_THREAD_WAIT_TIMEOUT=1 STUB_T3_SHOW_DELAY=4 run t3-thread-wait "$id"
check "a show that outlasts the deadline fails" is "$rc" 1

for s in failed interrupted cancelled rolled_back; do
    new_case "t3-wait-$s"
    started
    STUB_T3_STATUS=$s run t3-thread-wait "$id"
    check "a thread that ended $s fails" is "$rc" 1
    check "and says so" logged stderr "ended $s"
done

new_case t3-wait-waiting
started
T3_THREAD_WAIT_TIMEOUT=1 STUB_T3_STATUS=waiting run t3-thread-wait "$id"
check "a thread still waiting at the deadline fails" is "$rc" 1
check "and says how it was left" logged stderr "still waiting after 1s"

new_case t3-wait-down
started
T3_THREAD_WAIT_TIMEOUT=60 STUB_T3_SHOW_FAIL=1 run t3-thread-wait "$id"
check "three failed shows in a row fail" is "$rc" 1
check "and says so" logged stderr "failed 3 times in a row"

new_case t3-wait-unknown
T3_THREAD_WAIT_TIMEOUT=60 run t3-thread-wait thread-404
check "a thread T3 does not know fails" is "$rc" 1
run t3-thread-wait
check "and no thread is a usage error" is "$rc" 2

# --- artifact-wait ----------------------------------------------------------------

export ARTIFACT_WAIT_INTERVAL=0
new_case artifact-oci
touch "$STUB_STATE/oci-owner_image_1.2.0"
run artifact-wait oci:ghcr.io/owner/image:1.2.0
check "an image that exists passes" is "$rc" 0
check "with an anonymous pull token" logged curl.log "https://ghcr.io/token?service=ghcr.io&scope=repository:owner/image:pull"
ARTIFACT_WAIT_TIMEOUT=0 run artifact-wait oci:ghcr.io/owner/image:9.9.9
check "a missing image fails when the wait runs out" is "$rc" 1
check "and says so" logged stderr "did not appear within 0s"

new_case artifact-retry
echo 2 >"$STUB_STATE/asset-tool.tar.gz"
ARTIFACT_WAIT_TIMEOUT=30 run artifact-wait asset:owner/repo@v1.0.0/tool.tar.gz
check "an asset that appears later passes" is "$rc" 0
check "after retrying" is "$(grep -c 'releases/download/v1.0.0/tool.tar.gz' "$STUB_STATE/curl.log")" 3

new_case artifact-npm
touch "$STUB_STATE/npm-@scope_pkg@1.2.3"
run artifact-wait npm:@scope/pkg@1.2.3
check "a scoped npm version that exists passes" is "$rc" 0
ARTIFACT_WAIT_TIMEOUT=0 run artifact-wait npm:@scope/pkg@1.2.4
check "a missing one fails" is "$rc" 1
run artifact-wait ftp:thing
check "an unknown kind is refused" is "$rc" 2

# --- the sub-DAGs parse -----------------------------------------------------------

case_name=sub-dags
for dag in gh-workflow-run artifact-wait t3-thread-wait release-watch-poll release-watch-route; do
    check "$dag.yml loads" dagu dry --config /dev/null "$root/sub-dags/$dag.yml"
done

echo "$checks checks, $failures failed"
[ "$failures" -eq 0 ]
