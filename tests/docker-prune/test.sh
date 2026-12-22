#!/usr/bin/env bash
# Exercises bin/docker-prune and standard/standard-docker-prune.yml with a stubbed docker
# binary and scratch config/s6 paths, including isolated Dagu runs for DinD, non-DinD, and failure cases.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

stub_bin="$scratch/stub-bin"
mkdir -p "$stub_bin"
cat > "$stub_bin/docker" <<'SH'
#!/usr/bin/env bash
# Record any ambient DOCKER_HOST/DOCKER_CONTEXT alongside the arguments to catch leaks.
if [ -n "${DOCKER_HOST:-}" ] || [ -n "${DOCKER_CONTEXT:-}" ]; then
    printf 'LEAKED_ENV DOCKER_HOST=%s DOCKER_CONTEXT=%s\n' "${DOCKER_HOST:-}" "${DOCKER_CONTEXT:-}" >> "${DOCKER_LOG:?}"
fi
printf '%s\n' "$*" >> "${DOCKER_LOG:?}"
sub="$1"
if [ "$sub" = "--host" ]; then
    sub="${3:-}"
    arg2="${4:-}"
else
    arg2="${2:-}"
fi
if [ "$sub" = "info" ]; then
    [ "${DOCKER_INFO_FAIL:-0}" = "1" ] && exit 1
    echo "Server Version: stub"
    exit 0
fi
if [ "$sub" = "system" ] && [ "$arg2" = "df" ]; then
    echo "TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE"
    exit 0
fi
exit 0
SH
cat > "$stub_bin/notify-send" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${NOTIFY_LOG:?}"
SH
chmod 0755 "$stub_bin/docker" "$stub_bin/notify-send"

export PATH="$root/bin:$stub_bin:$PATH"

# 1. docker: docker-in-docker binds every docker call to unix:///var/run/docker.sock even when
# ambient DOCKER_HOST/DOCKER_CONTEXT point elsewhere, and never passes --volumes.
c1="$scratch/c1"
mkdir -p "$c1"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c1/config.yml"
DOCKER_PRUNE_CONFIG="$c1/config.yml" DOCKER_PRUNE_S6_RC_DIR="$c1/absent" docker-prune --check \
    || fail "c1: --check should pass for docker-in-docker"
DOCKER_HOST="tcp://127.0.0.1:2375" DOCKER_CONTEXT="external-prod" DOCKER_PRUNE_HOST="tcp://127.0.0.1:2375" \
    DOCKER_LOG="$c1/docker.log" DOCKER_PRUNE_CONFIG="$c1/config.yml" DOCKER_PRUNE_S6_RC_DIR="$c1/absent" \
    docker-prune >/dev/null
expected_c1=$(cat <<'EOF'
--host unix:///var/run/docker.sock info
--host unix:///var/run/docker.sock system df
--host unix:///var/run/docker.sock container prune --force --filter until=168h
--host unix:///var/run/docker.sock network prune --force --filter until=168h
--host unix:///var/run/docker.sock image prune --all --force --filter until=168h
--host unix:///var/run/docker.sock builder prune --all --force --filter until=168h
--host unix:///var/run/docker.sock system df
EOF
)
[ "$(cat "$c1/docker.log")" = "$expected_c1" ] || fail "c1: unexpected docker calls:\n$(cat "$c1/docker.log")"
! grep -q "LEAKED_ENV" "$c1/docker.log" || fail "c1: DOCKER_HOST or DOCKER_CONTEXT leaked into docker"
! grep -q -- "--volumes" "$c1/docker.log" || fail "c1: must never pass --volumes"
printf 'ok   docker-in-docker prune pinned to local socket\n'

# 2. docker: none and docker-outside-of-docker fail --check and never call docker, even with s6 dir present.
for mode in none docker-outside-of-docker; do
    cm="$scratch/c-$mode"
    mkdir -p "$cm/s6-dind"
    printf 'workspace: ws\ndocker: %s\n' "$mode" > "$cm/config.yml"
    if DOCKER_PRUNE_CONFIG="$cm/config.yml" DOCKER_PRUNE_S6_RC_DIR="$cm/s6-dind" docker-prune --check; then
        fail "$mode: --check should fail"
    fi
    DOCKER_LOG="$cm/docker.log" DOCKER_PRUNE_CONFIG="$cm/config.yml" DOCKER_PRUNE_S6_RC_DIR="$cm/s6-dind" \
        docker-prune >/dev/null
    [ ! -e "$cm/docker.log" ] || fail "$mode: docker should not be called"
    printf 'ok   %s skipped\n' "$mode"
done

# 3. Pre-rebuild fallback when config.yml omits docker key.
c3_yes="$scratch/c3-yes"
mkdir -p "$c3_yes/s6-dind"
printf 'workspace: ws\n' > "$c3_yes/config.yml"
DOCKER_PRUNE_CONFIG="$c3_yes/config.yml" DOCKER_PRUNE_S6_RC_DIR="$c3_yes/s6-dind" docker-prune --check \
    || fail "c3-yes: pre-rebuild DinD fallback should pass"

c3_no="$scratch/c3-no"
mkdir -p "$c3_no"
printf 'workspace: ws\n' > "$c3_no/config.yml"
if DOCKER_PRUNE_CONFIG="$c3_no/config.yml" DOCKER_PRUNE_S6_RC_DIR="$c3_no/absent" docker-prune --check; then
    fail "c3-no: pre-rebuild non-DinD should fail"
fi
printf 'ok   pre-rebuild fallback\n'

# 3b. No-yq fallback reads only top-level `docker:` (nested block cannot shadow top-level DooD).
no_yq_bin="$scratch/no-yq-bin"
mkdir -p "$no_yq_bin"
for cmd in awk bash env grep sed tr; do
    ln -sf "$(command -v "$cmd")" "$no_yq_bin/$cmd"
done
c3b="$scratch/c3b"
mkdir -p "$c3b/s6-dind"
cat > "$c3b/config.yml" <<'YAML'
workspace: ws
local:
  docker: docker-in-docker
docker: docker-outside-of-docker
YAML
if PATH="$root/bin:$no_yq_bin" DOCKER_PRUNE_CONFIG="$c3b/config.yml" DOCKER_PRUNE_S6_RC_DIR="$c3b/s6-dind" \
    docker-prune --check; then
    fail "c3b: nested docker key must not override top-level docker-outside-of-docker without yq"
fi
printf 'workspace: ws\nlocal:\n  docker: none\ndocker: docker-in-docker\n' > "$c3b/config-dind.yml"
PATH="$root/bin:$no_yq_bin" DOCKER_PRUNE_CONFIG="$c3b/config-dind.yml" DOCKER_PRUNE_S6_RC_DIR="$c3b/absent" \
    docker-prune --check || fail "c3b: top-level docker-in-docker should pass without yq"
printf 'ok   no-yq top-level detection\n'

# 3c. Malformed config.yml fails closed instead of falling back to the s6 marker.
c3c="$scratch/c3c"
mkdir -p "$c3c/s6-dind"
printf 'docker: [unclosed\n' > "$c3c/config.yml"
if DOCKER_PRUNE_CONFIG="$c3c/config.yml" DOCKER_PRUNE_S6_RC_DIR="$c3c/s6-dind" docker-prune --check 2>/dev/null; then
    fail "c3c: malformed YAML must fail closed even with s6 marker present"
fi
printf 'ok   malformed config fails closed\n'

# 4. Dry run and custom --until.
c4="$scratch/c4"
mkdir -p "$c4"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c4/config.yml"
DOCKER_LOG="$c4/docker.log" DOCKER_PRUNE_CONFIG="$c4/config.yml" \
    docker-prune --dry-run --until 72h > "$c4/out.log"
expected_dry=$(printf -- '--host unix:///var/run/docker.sock info\n--host unix:///var/run/docker.sock system df')
[ "$(cat "$c4/docker.log")" = "$expected_dry" ] || fail "c4: dry-run invoked prune:\n$(cat "$c4/docker.log")"
grep -q "until=72h" "$c4/out.log" || fail "c4: dry-run output missing until=72h"
printf 'ok   dry-run and --until\n'

# 5. Unreachable daemon fails loudly on a DinD workspace.
c5="$scratch/c5"
mkdir -p "$c5"
printf 'workspace: ws\ndocker: docker-in-docker\n' > "$c5/config.yml"
if DOCKER_INFO_FAIL=1 DOCKER_LOG="$c5/docker.log" DOCKER_PRUNE_CONFIG="$c5/config.yml" docker-prune >/dev/null 2>&1; then
    fail "c5: expected failure when docker info fails"
fi
printf 'ok   unreachable daemon fails\n'

# Helper to run the unmodified standard/standard-docker-prune.yml under an isolated Dagu config.
run_dagu_case() {
    local case_dir=$1 docker_mode=$2 info_fail=${3:-0}
    shift 3
    mkdir -p "$case_dir/bin" "$case_dir/dags" "$case_dir/home"
    printf 'workspace: ws\ndocker: %s\n' "$docker_mode" > "$case_dir/workspace-config.yml"
    cat > "$case_dir/bin/docker-prune" <<SH
#!/usr/bin/env bash
export PATH="$stub_bin:\$PATH"
export DOCKER_LOG="$case_dir/docker.log"
export DOCKER_INFO_FAIL="$info_fail"
export DOCKER_PRUNE_CONFIG="$case_dir/workspace-config.yml"
export DOCKER_PRUNE_S6_RC_DIR="$case_dir/absent"
exec "$root/bin/docker-prune" "\$@"
SH
    cat > "$case_dir/bin/notify-send" <<SH
#!/usr/bin/env bash
export NOTIFY_LOG="$case_dir/notify.log"
exec "$stub_bin/notify-send" "\$@"
SH
    chmod 0755 "$case_dir/bin/docker-prune" "$case_dir/bin/notify-send"
    cat > "$case_dir/base.yml" <<YAML
env:
  - HOST_PATH: \${PATH}
  - PATH: $case_dir/bin:\${HOST_PATH}
YAML
    cat > "$case_dir/dagu-config.yml" <<YAML
skip_examples: true
paths:
  base_config: $case_dir/base.yml
  dags_dir: $case_dir/dags
YAML
    cp "$root/standard/standard-docker-prune.yml" "$case_dir/dags/"
    DAGU_HOME="$case_dir/home" dagu start --config "$case_dir/dagu-config.yml" \
        "$case_dir/dags/standard-docker-prune.yml" "$@"
}

# 6. Isolated Dagu run on non-DinD workspace: step skipped, DAG Succeeded, no failure alert.
dagu_non="$scratch/dagu-non"
out_non=$(run_dagu_case "$dagu_non" none 0 2>&1)
printf '%s\n' "$out_non" | grep -q "Result: Succeeded" || fail "dagu-non: expected Succeeded:\n$out_non"
printf '%s\n' "$out_non" | grep -q "prune \[skipped\]" || fail "dagu-non: expected prune step skipped:\n$out_non"
[ ! -e "$dagu_non/docker.log" ] || fail "dagu-non: docker should not have run"
[ ! -e "$dagu_non/notify.log" ] || fail "dagu-non: failure notification should not have fired"
printf 'ok   dagu run skips non-DinD cleanly\n'

# 7. Isolated Dagu run on DinD workspace with custom UNTIL param: prunes cleanly and succeeds.
dagu_dind="$scratch/dagu-dind"
out_dind=$(run_dagu_case "$dagu_dind" docker-in-docker 0 -- UNTIL=48h 2>&1)
printf '%s\n' "$out_dind" | grep -q "Result: Succeeded" || fail "dagu-dind: expected Succeeded:\n$out_dind"
grep -qx -- "--host unix:///var/run/docker.sock builder prune --all --force --filter until=48h" "$dagu_dind/docker.log" \
    || fail "dagu-dind: expected until=48h prune:\n$(cat "$dagu_dind/docker.log")"
[ ! -e "$dagu_dind/notify.log" ] || fail "dagu-dind: failure notification should not have fired"
printf 'ok   dagu run prunes DinD with UNTIL param\n'

# 8. Isolated Dagu run on DinD workspace with unreachable daemon: fails and notifies.
dagu_fail="$scratch/dagu-fail"
if out_fail=$(run_dagu_case "$dagu_fail" docker-in-docker 1 2>&1); then
    fail "dagu-fail: expected DAG failure when daemon is unreachable"
fi
grep -q "docker-prune failed" "$dagu_fail/notify.log" || fail "dagu-fail: failure notification missing"
printf 'ok   dagu run notifies on DinD failure\n'
