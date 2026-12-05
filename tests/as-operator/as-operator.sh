#!/usr/bin/env bash
# Exercises bin/as-operator, which runs a workflow step's git as the operator its
# configuration names. Runs it with Dagu's automation identity in the environment, as in
# a Dagu step, and with the workspace's git shim (workspace-dotfiles) against a scratch
# HOME and a local remote, so no real identity or repository is touched.
# Usage: tests/as-operator/as-operator.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d)"
trap '[ -n "${KEEP_SCRATCH:-}" ] || rm -rf "$scratch"' EXIT
export PATH="$root/bin:$PATH"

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
new_case() { case_name=$1; state="$scratch/$1"; mkdir -p "$state"; }
is() { [ "$1" = "$2" ]; }
has() { grep -Fq -- "$2" <<<"$1"; }
not() { ! "$@"; }
run() { # run COMMAND...: leaves status in rc, stdout in out, stderr in $state/stderr
    rc=0
    out=$("$@" 2>"$state/stderr") || rc=$?
}

home="$scratch/home"
mkdir -p "$home/.config/git/operators"
printf 'OP_NAME="Op tester"\nOP_PUBKEY="/dev/null"\nOP_EMAIL_DEFAULT="tester@example.test"\n' \
    >"$home/.config/git/operators/tester"
# as_dagu COMMAND...: as a Dagu step does, with base.yml's automation identity, outside any thread
as_dagu() {
    env -u T3CODE_THREAD_ID -u OPERATOR -u SSH_AUTH_SOCK HOME="$home" GH_LOGIN="wyrd-automation[bot]" \
        GIT_OPERATOR=automation GIT_CONFIG_COUNT=3 \
        GIT_CONFIG_KEY_0=credential.https://github.com.helper GIT_CONFIG_VALUE_0=/usr/local/bin/git-credential-automation \
        GIT_CONFIG_KEY_1=credential.https://github.com.useHttpPath GIT_CONFIG_VALUE_1=true \
        GIT_CONFIG_KEY_2=url.https://github.com/.insteadOf GIT_CONFIG_VALUE_2=git@github.com: \
        GIT_AUTHOR_NAME="wyrd-automation[bot]" GIT_AUTHOR_EMAIL=bot@example.test \
        GIT_COMMITTER_NAME="wyrd-automation[bot]" GIT_COMMITTER_EMAIL=bot@example.test "$@"
}

new_case tools
check "the workspace's git shim is first on PATH" grep -q 'git shim' "$(command -v git)"

new_case environment
run as_dagu as-operator tester env
check "runs the command" is "$rc" 0
check "selects the operator for the git shim" has "$out" "OPERATOR=tester"
check "drops Dagu's git config: the App's credential and the HTTPS rewrite" bash -c '! grep -q "^GIT_CONFIG" <<<"$1"' _ "$out"
check "drops the automation selector" bash -c '! grep -q "^GIT_OPERATOR=" <<<"$1"' _ "$out"
check "and the App's author and committer" bash -c '! grep -Eq "^GIT_(AUTHOR|COMMITTER)_" <<<"$1"' _ "$out"
check "reaches the Wyrwood SSH agent, which Dagu does not pass" has "$out" "SSH_AUTH_SOCK=/run/wyrwood/ssh-agent.sock"
check "leaves gh as the App" has "$out" "GH_LOGIN=wyrd-automation[bot]"
run as_dagu env SSH_AUTH_SOCK=/tmp/agent.sock as-operator tester env
check "keeps an SSH agent the step set" has "$out" "SSH_AUTH_SOCK=/tmp/agent.sock"

new_case refused
run as_dagu env T3CODE_THREAD_ID=thread-1 as-operator tester true
check "inside a T3 thread" is "$rc" 2
check "saying the thread's operator commits there" has "$(cat "$state/stderr")" "refused inside a T3 thread"
for h in automation nobody ../tester ''; do
    run as_dagu as-operator "$h" true
    check "the handle '$h'" is "$rc" 2
done
run as_dagu as-operator tester
check "with no command" is "$rc" 2
run as_dagu env PATH="$root/bin:/usr/bin:/bin" as-operator tester git --version
check "when the first git on PATH is not the shim" is "$rc" 2
check "saying so" has "$(cat "$state/stderr")" "is not the workspace's git shim"

new_case git
git init -q --bare "$state/remote.git"
git init -q -b main "$state/repo"
git -C "$state/repo" remote add origin git@github.com:o/r.git
git -C "$state/repo" remote set-url --push origin "$state/remote.git"
echo one >"$state/repo/f"
git -C "$state/repo" add f
check "a Dagu step's own git sends GitHub remotes over HTTPS" \
    is "$(as_dagu git -C "$state/repo" ls-remote --get-url origin)" "https://github.com/o/r.git"
check "with the operator they stay SSH, for the operator's key" \
    is "$(as_dagu as-operator tester git -C "$state/repo" ls-remote --get-url origin)" "git@github.com:o/r.git"
check "and carry no App credential" \
    not as_dagu as-operator tester git -C "$state/repo" config --get credential.https://github.com.helper
check "the step commits" as_dagu as-operator tester git -C "$state/repo" commit -qm one
check "as the operator, author and committer" is "$(git -C "$state/repo" log -1 --format='%an <%ae>|%cn <%ce>')" \
    "Op tester <tester@example.test>|Op tester <tester@example.test>"
check "and pushes" as_dagu as-operator tester git -C "$state/repo" push -q origin HEAD:refs/heads/scratch/t
check "to the remote" is "$(git -C "$state/remote.git" rev-parse refs/heads/scratch/t)" "$(git -C "$state/repo" rev-parse HEAD)"

echo "$checks checks, $failures failed"
[ "$failures" -eq 0 ]
