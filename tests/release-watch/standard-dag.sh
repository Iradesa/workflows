#!/usr/bin/env bash
# Runs the standard schedule with Dagu and the shared files from before the migration.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d /tmp/release-watch.XXXXXXXX)"
trap 'rm -rf "$scratch"' EXIT

before=8b0af9bad9c54b28fc08da544cbe6082b347223b
mkdir -p "$scratch"/{bin,sub-dags,dags,stub,trowel/conf.d,web/wyrd-company/fixture}
git -C "$root" show "$before:bin/release-watch" >"$scratch/pinned-release-watch"
chmod +x "$scratch/pinned-release-watch"
export DAGU_HOME="$scratch/dagu"
watches_dag="$scratch/sub-dags/release-watch-poll.yml"
watch_wrapper="$scratch/bin/release-watch"
notify_wrapper="$scratch/bin/notify-send"
watches="$scratch/release-watches.yml"
state="$scratch/state"
snippet="$scratch/trowel/conf.d/50-release-watch.yml"
printf 'subjects: []\n' >"$scratch/trowel/config.yml"

# Bind each pinned step and its failure handler to the scratch executables.
git -C "$root" show "$before:sub-dags/release-watch-poll.yml" |
    sed -e "s|run: release-watch |run: $watch_wrapper |" \
        -e "s|run: notify-send |run: $notify_wrapper |" >"$watches_dag"
WATCH_WRAPPER="$watch_wrapper" NOTIFY_WRAPPER="$notify_wrapper" yq -e '
    ((.steps | length) == 2) and
    (.steps[0].run == (strenv(WATCH_WRAPPER) + " poll")) and
    (.steps[1].run == (strenv(WATCH_WRAPPER) + " trowel")) and
    ((.handler_on.failure.run | split(" ") | .[0]) == strenv(NOTIFY_WRAPPER))
' "$watches_dag" >/dev/null

# Dagu builds a step environment of its own. Run the pinned command only after
# verifying the sub-DAG passed the fixture watch list, and isolate its I/O here.
cat >"$watch_wrapper" <<SH
#!/usr/bin/env bash
set -euo pipefail
if [[ \${RELEASE_WATCHES:-} != "$watches" ]]; then
    echo "release-watch was given the wrong watch list" >&2
    exit 2
fi
export STUB_STATE="$scratch/stub"
export PATH="$scratch/bin:\$PATH"
export RELEASE_WATCH_STATE="$state"
export RELEASE_WATCH_DAGS="$scratch/dags"
export RELEASE_WATCH_GITHUB="file://$scratch/web" RELEASE_WATCH_API="file://$scratch/api"
export RELEASE_WATCH_DAGU="$root/tests/release-watch/stubs/dagu"
export RELEASE_WATCH_DAGU_CONFIG=/dev/null
export RELEASE_WATCH_TROWEL_CONFIG="$scratch/trowel/config.yml"
export RELEASE_WATCH_TROWEL=/usr/bin/true RELEASE_WATCH_WORKSPACE=fixture
exec "$scratch/pinned-release-watch" "\$@"
SH
cat >"$notify_wrapper" <<SH
#!/usr/bin/env bash
STUB_STATE="$scratch/stub" exec "$root/tests/release-watch/stubs/notify-send" "\$@"
SH
chmod +x "$watch_wrapper" "$notify_wrapper"
printf '{}\n' >"$scratch/base.yml"
cat >"$scratch/config.yml" <<YAML
skip_examples: true
paths:
  base_config: $scratch/base.yml
  dags_dir: $scratch/dags
  alt_dags_dir: $scratch/sub-dags
YAML
cp "$root/standard/standard-release-watch.yml" "$scratch/dags/"

fail() {
    printf 'FAIL %s\n%s\n' "$1" "${out:-}" >&2
    exit 1
}

run_standard() {
    dagu start --config "$scratch/config.yml" --recursive-output \
        "$scratch/dags/standard-release-watch.yml" -- "WATCHES=$watches"
}

for step in poll trowel; do
    rc=0
    out=$(RELEASE_WATCHES="$watches" "$watch_wrapper" "$step" 2>&1) || rc=$?
    [[ $rc == 1 && $out == *"no watch list at $watches"* ]] ||
        fail "pinned release-watch $step must fail without the file"
done

out=$(run_standard 2>&1) || fail "standard DAG must succeed without a watch list"
[[ $out == *'poll [skipped]'* && $out == *'Result: Succeeded'* ]] ||
    fail "standard DAG must skip the polling sub-DAG"
[[ ! -e $state && ! -e $snippet && ! -e $scratch/stub/notify.log ]] ||
    fail "a skipped run must leave state, relays and notifications alone"
echo "ok   missing watch list skips both commands with the pinned shared files"

cat >"$watches" <<'YAML'
watches:
  - {name: fixture, repo: wyrd-company/fixture, source: [feed, webhook], run: handler}
YAML
printf 'steps: [{command: "echo fixture"}]\n' >"$scratch/dags/handler.yml"
cp "$root/tests/release-watch/fixtures/t3code-releases.atom" "$scratch/web/wyrd-company/fixture/releases.atom"
out=$(run_standard 2>&1) || fail "standard DAG must succeed with a valid watch list"
[[ -s $state/fixture.json && -s $snippet ]] ||
    fail "a valid list must create poll state and the Trowel snippet"
echo "ok   valid watch list runs both commands"

printf 'watches: [\n' >"$watches"
if out=$(run_standard 2>&1); then
    fail "standard DAG must fail with a malformed watch list"
fi
[[ $out == *"release-watch: $watches:"* && $out == *'Result: Failed'* ]] ||
    fail "the run must fail because the watch list is malformed"
grep -Fq 'notify --title release-watch-poll failed' "$scratch/stub/notify.log" ||
    fail "a failed run must call the scratch notification stub"
echo "ok   malformed watch list fails the standard run"
