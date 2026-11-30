#!/usr/bin/env bash
# Validates the repository's standard DAGs and proves each check rejects a bad fixture.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

check_standard_dir() (
    local dir=$1 path filename stem validation
    shopt -s dotglob nullglob
    if [[ ! -d $dir ]]; then
        printf '%s is missing\n' "$dir" >&2
        return 1
    fi
    for path in "$dir"/*; do
        filename=${path##*/}
        if [[ $filename == AGENTS.md && -f $path && ! -L $path ]]; then
            continue
        fi
        if [[ ! -f $path || -L $path || $filename != standard-?*.yml ]]; then
            printf '%s must be a regular file named standard-<name>.yml\n' "$path" >&2
            return 1
        fi
        if ! yq -e 'select(document_index == 0) | (.catchup_window | tag == "!!str")' "$path" >/dev/null; then
            printf '%s must set catchup_window explicitly\n' "$path" >&2
            return 1
        fi
        stem=${filename%.yml}
        if ! STANDARD_STEM="$stem" yq -e 'select(document_index == 0) | (has("name") | not) or (.name == strenv(STANDARD_STEM))' "$path" >/dev/null; then
            printf '%s must use %s as its DAG name\n' "$path" "$stem" >&2
            return 1
        fi
        if ! validation=$(dagu validate --dagu-home "$scratch/dagu" --config /dev/null "$path" 2>&1); then
            printf '%s failed dagu validate\n%s\n' "$path" "$validation" >&2
            return 1
        fi
    done
)

expect_refusal() {
    local fixture=$1 expected=$2 output
    if output=$(check_standard_dir "$fixture" 2>&1); then
        printf 'FAIL accepted %s\n' "$fixture" >&2
        exit 1
    fi
    if [[ $output != *"$expected"* ]]; then
        printf 'FAIL %s was rejected for an unexpected reason\n%s\n' "$fixture" "$output" >&2
        exit 1
    fi
    printf 'ok   %s\n' "$expected"
}

mkdir "$scratch"/{valid,filename,invalid-spec,catchup,catchup-null,name}
cat >"$scratch/valid/standard-good.yml" <<'YAML'
catchup_window: ""
steps:
  - name: hello
    command: echo hello
YAML
check_standard_dir "$scratch/valid"
printf 'ok   valid standard DAG\n'

cp "$scratch/valid/standard-good.yml" "$scratch/filename/workspace-only.yml"
printf 'catchup_window: ""\nsteps: definitely-not-a-step-list\n' >"$scratch/invalid-spec/standard-invalid.yml"
sed '/^catchup_window:/d' "$scratch/valid/standard-good.yml" >"$scratch/catchup/standard-missing.yml"
sed 's/^catchup_window:.*/catchup_window: null/' "$scratch/valid/standard-good.yml" >"$scratch/catchup-null/standard-null.yml"
{
    printf 'name: standard-other\n'
    cat "$scratch/valid/standard-good.yml"
} >"$scratch/name/standard-mismatch.yml"

expect_refusal "$scratch/filename" 'must be a regular file named standard-<name>.yml'
expect_refusal "$scratch/invalid-spec" 'failed dagu validate'
expect_refusal "$scratch/catchup" 'must set catchup_window explicitly'
expect_refusal "$scratch/catchup-null" 'must set catchup_window explicitly'
expect_refusal "$scratch/name" 'must use standard-mismatch as its DAG name'

check_standard_dir "$root/standard"
printf 'ok   repository standard DAGs\n'
