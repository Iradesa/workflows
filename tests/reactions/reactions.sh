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
trap 'rm -rf "$scratch"' EXIT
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
for dag in gh-workflow-run artifact-wait release-watch-poll release-watch-route; do
    check "$dag.yml loads" dagu dry --config /dev/null "$root/sub-dags/$dag.yml"
done

echo "$checks checks, $failures failed"
[ "$failures" -eq 0 ]
