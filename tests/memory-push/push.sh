#!/usr/bin/env bash
# Exercises memory-push against temporary repositories standing in for the
# memory remote, the bare clone with its project worktrees, and the vault clone.
# git is wrapped to log its arguments, so the tests can show nothing is forced.
# No network, and none of the real memory stores is read or changed.
# Usage: tests/memory-push/push.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# The real git, not the workspace's git shim, which needs an operator to commit
real_git=""
while IFS= read -r c; do
    if ! grep -q 'git shim' "$c" 2>/dev/null; then real_git=$c; break; fi
done < <(type -ap git | sed 's/^git is //')
[ -n "$real_git" ] || { echo "no real git on PATH" >&2; exit 1; }

stubs="$scratch/stubs"
mkdir -p "$stubs"
cat >"$stubs/git" <<WRAP
#!/usr/bin/env bash
printf 'git %s\n' "\$*" >>"$scratch/git.log"
# A writer that commits right after memory-push compares a store with its upstream
if [ -n "\${RACE_STORE:-}" ] && [ -e "\${RACE_FLAG:-/nonexistent}" ] && [[ "\$*" == "-C \$RACE_STORE "*"rev-list --left-right --count"* ]]; then
    rm -f "\$RACE_FLAG"
    echo meanwhile >"\$RACE_STORE/.mnemonic/notes/meanwhile.md"
    "$real_git" -C "\$RACE_STORE" add .mnemonic/notes/meanwhile.md
    "$real_git" -C "\$RACE_STORE" commit --quiet -m "remember: written meanwhile"
fi
# A git command that fails, to prove the script stops instead of reading its empty output
if [ -n "\${FAIL_GIT_MATCH:-}" ] && [[ "\$*" == *"\$FAIL_GIT_MATCH"* ]]; then
    echo "fatal: injected failure" >&2
    exit 128
fi
exec "$real_git" "\$@"
WRAP
chmod +x "$stubs/git"

export PATH="$stubs:$root/bin:$PATH"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
unset OPERATOR GIT_OPERATOR GIT_CONFIG_COUNT MEMORY_PUSH_DRY_RUN VAULT_PATH

failures=0
case_name=
check() { # check DESCRIPTION COMMAND...
    local what=$1; shift
    if "$@" >/dev/null 2>&1; then
        echo "ok   $case_name: $what"
    else
        echo "FAIL $case_name: $what" >&2
        failures=$((failures + 1))
    fi
}

# new_case NAME [branch...]: a remote with main and the branches, a vault clone
# of main, and a bare clone with one worktree per branch (dir/<branch>/memory)
new_case() {
    case_name=$1; shift
    dir="$scratch/$case_name"
    remote="$dir/remote.git" bare="$dir/memory.git" vault="$dir/vault"
    mkdir -p "$dir"
    git init --quiet --bare -b main "$remote"
    git clone --quiet "$remote" "$dir/seed" 2>/dev/null
    echo "{}" >"$dir/seed/config.json"
    commit "$dir/seed" config.json "{}" "Initial commit" main
    for b in "$@"; do
        git -C "$dir/seed" checkout --quiet --orphan "$b"
        git -C "$dir/seed" rm -rfq . 2>/dev/null || true
        mkdir -p "$dir/seed/.mnemonic/notes"
        echo "start" >"$dir/seed/.mnemonic/notes/start.md"
        git -C "$dir/seed" add -A
        git -C "$dir/seed" commit --quiet -m "Initialize $b"
        git -C "$dir/seed" push --quiet origin "$b"
    done
    git clone --quiet "$remote" "$vault" 2>/dev/null
    git clone --quiet --bare "$remote" "$bare"
    git -C "$bare" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
    git -C "$bare" fetch --quiet origin
    for b in "$@"; do
        # a bare clone already holds every branch; the worktree checks one out
        git -C "$bare" worktree add --quiet "$dir/$b/memory" "$b"
        git -C "$bare" branch --quiet --set-upstream-to="origin/$b" "$b"
    done
    export MEMORY_PUSH_VAULT="$vault" MEMORY_PUSH_BARE="$bare" MEMORY_PUSH_LOCK="$dir/lock"
    : >"$scratch/git.log"
}
# commit CLONE FILE CONTENT MESSAGE [push-branch]: commit, and push when a branch is named
commit() {
    mkdir -p "$(dirname "$1/$2")"
    printf '%s\n' "$3" >"$1/$2"
    git -C "$1" add "$2"
    git -C "$1" commit --quiet -m "$4"
    [ -z "${5:-}" ] || git -C "$1" push --quiet origin "HEAD:$5"
}
# upstream_commit BRANCH FILE CONTENT MESSAGE: another machine pushes to the branch
upstream_commit() {
    rm -rf "$dir/other"
    git clone --quiet --branch "$1" "$remote" "$dir/other" 2>/dev/null
    commit "$dir/other" "$2" "$3" "$4" "$1"
}
run() { # run [args]: runs memory-push, leaving its status in rc and output in out
    rc=0
    out=$(memory-push "$@" 2>&1) || rc=$?
    printf '%s\n' "$out" >>"$dir/run.log"
}
head_of() { git --git-dir="$1" rev-parse "refs/heads/$2"; }
store_head() { git -C "$1" rev-parse HEAD; }
empty_vault_tip_object() {
    local oid object
    oid=$(store_head "$vault")
    object="$vault/.git/objects/${oid:0:2}/${oid:2}"
    test -s "$object"
    # Unlink first because a local clone can hardlink the remote's loose objects.
    rm -- "$object"
    : >"$object"
}
is() { [ "$1" = "$2" ]; }
has() { grep -Fq -- "$1" <<<"$out"; }
# line_has LINE-PATTERN TEXT: a line of the output with both
line_has() { grep -F -- "$1" <<<"$out" | grep -Fq -- "$2"; }
lacks() { ! grep -Fq -- "$1" <<<"$out"; }
no_error_in_dry() { ! grep -Eqi 'error|invalid' <<<"$dry"; }
# Of the git commands run, no push forces anything (a rebase's worktree cleanup does, harmlessly)
no_force_logged() {
    ! grep -E ' push ' "$scratch/git.log" | grep -Eq -- '--force|--mirror|--delete| -f | \+|:\+'
}
nothing_in_progress() { # no rebase underway and no leftover worktree in the store
    [ ! -d "$(git -C "$1" rev-parse --git-path rebase-merge)" ] \
        && [ ! -d "$(git -C "$1" rev-parse --git-path rebase-apply)" ] \
        && ! git -C "$1" worktree list | grep -Eq '/memory-push\.[A-Za-z0-9]{8}/tree'
}

# --- up to date ---------------------------------------------------------------
new_case up-to-date alpha beta
run
check "exit 0" is "$rc" 0
check "the vault and both worktrees are reported" is "$(grep -c '^ok ' <<<"$out")" 3
check "the bare clone is not a store" lacks "$bare "
check "total line" has "memory-push: 3 store(s): 3 ok, 0 skipped, 0 failed"
check "says up to date and clean" has "up to date; clean"

# --- ahead --------------------------------------------------------------------
new_case ahead alpha beta
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/one.md one "remember: one"
commit "$w" .mnemonic/notes/two.md two "remember: two"
run
check "exit 0" is "$rc" 0
check "the remote has the store's head" is "$(head_of "$remote" alpha)" "$(store_head "$w")"
check "reports two pushed" has "pushed 2 commit(s)"
check "beta is untouched" is "$(head_of "$remote" beta)" "$(store_head "$dir/beta/memory")"
check "nothing was forced" no_force_logged
check "the push names the commit, not HEAD" bash -c "grep -E ' push ' '$scratch/git.log' | grep -Eq ' [0-9a-f]{40}:refs/heads/alpha'"
check "the guard sees pushes" grep -Eq ' push ' "$scratch/git.log"
run
check "a second run has nothing to push" has "up to date"

# --- the vault clone (main) ---------------------------------------------------
new_case vault alpha
commit "$vault" notes/v.md v "remember: vault note"
run
check "the vault's main is pushed" is "$(head_of "$remote" main)" "$(store_head "$vault")"

# --- a zero-byte loose object in the vault ------------------------------------
new_case corrupt-vault alpha
empty_vault_tip_object
cp -a -- "$vault" "$dir/vault-before"
w="$dir/alpha/memory"
commit "$w" notes/healthy.md healthy "remember: healthy project"
run
check "the run exits 1" is "$rc" 1
check "the vault reports the status failure and corrupt object" \
    line_has "FAILED   $vault [main]" "cannot read worktree status: error: object file"
check "the failed vault is not reported as clean" \
    bash -c '! grep -F "FAILED   $1 [main]" <<<"$2" | grep -Fq "; clean"' _ "$vault" "$out"
check "the corrupt vault is left untouched" diff -qr -- "$dir/vault-before" "$vault"
check "the corrupt vault is not fetched" bash -c "! grep -Fq 'git -C $vault fetch ' '$scratch/git.log'"
check "the healthy store reaches its remote" is "$(head_of "$remote" alpha)" "$(store_head "$w")"
check "the total includes both stores" has "2 store(s): 1 ok, 0 skipped, 1 failed"

new_case corrupt-detached
git -C "$vault" checkout --quiet --detach
empty_vault_tip_object
run
check "the run exits 1" is "$rc" 1
check "unreadable status fails even with a detached HEAD" \
    line_has "FAILED   $vault [(detached)]" "cannot read worktree status: error: object file"

# --- behind, then rebase ------------------------------------------------------
new_case behind alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/local.md local "remember: local"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
run
check "exit 0" is "$rc" 0
check "reports the rebase and the push" has "rebased onto 1 new, pushed 1 commit(s)"
check "the remote's head is the store's head" is "$(head_of "$remote" alpha)" "$(store_head "$w")"
check "history is linear: remote's commit, then the local one" \
    is "$(git -C "$w" log --format=%s -3 | paste -sd,)" "remember: local,remember: remote,Initialize alpha"
check "both notes are in the work tree" bash -c "[ -f '$w/.mnemonic/notes/local.md' ] && [ -f '$w/.mnemonic/notes/remote.md' ]"
check "the store is clean" bash -c "[ -z \"\$(git -C '$w' status --porcelain)\" ]"
check "no leftover worktree" nothing_in_progress "$w"
check "nothing was forced" no_force_logged

# --- behind only: the store catches up, nothing to push -----------------------
new_case behind-only alpha
w="$dir/alpha/memory"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
run
check "exit 0" is "$rc" 0
check "reports the catch-up" has "rebased onto 1 new; clean"
check "the store has the remote's head" is "$(store_head "$w")" "$(head_of "$remote" alpha)"

# --- a timestamp change does not block an incoming edit -----------------------
new_case touched-note alpha
w="$dir/alpha/memory"
note=.mnemonic/notes/start.md
upstream_commit alpha "$note" updated "update the existing note"
touch -m -t 200101010000 "$w/$note"
run
check "exit 0" is "$rc" 0
check "the store applies the incoming edit" is "$(cat "$w/$note")" updated
check "reports the catch-up and clean status" has "rebased onto 1 new; clean"

# --- conflict: aborted, store as it was ---------------------------------------
new_case conflict alpha beta
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/start.md "local edit" "update: local edit"
echo "staged" >"$w/.mnemonic/notes/mid-write.md"
git -C "$w" add .mnemonic/notes/mid-write.md
before=$(store_head "$w")
upstream_commit alpha .mnemonic/notes/start.md "remote edit" "update: remote edit"
remote_before=$(head_of "$remote" alpha)
run
check "exit 1" is "$rc" 1
check "the failure names the file" line_has FAILED "conflicts in: .mnemonic/notes/start.md"
check "the store's head is where it was" is "$(store_head "$w")" "$before"
check "the local edit is intact" is "$(cat "$w/.mnemonic/notes/start.md")" "local edit"
check "the staged file is still staged" is "$(git -C "$w" diff --cached --name-only)" ".mnemonic/notes/mid-write.md"
check "no rebase underway and no leftover worktree" nothing_in_progress "$w"
check "the remote did not move" is "$(head_of "$remote" alpha)" "$remote_before"
check "the other store still ran and is ok" line_has "ok       $dir/beta" "up to date"
check "total line counts the failure" has "1 failed"
check "nothing was forced" no_force_logged

# --- no upstream, detached HEAD, missing folder -------------------------------
new_case skipped alpha beta gamma
git -C "$dir/alpha/memory" branch --unset-upstream
commit "$dir/alpha/memory" .mnemonic/notes/n.md n "remember: unpushed"
git -C "$dir/beta/memory" checkout --quiet --detach
rm -rf "$dir/gamma/memory"
run
check "exit 0: skips are not failures" is "$rc" 0
check "no upstream is skipped" line_has "$dir/alpha/memory" "skipped"
check "no upstream is the reason" line_has "$dir/alpha/memory" "no upstream"
check "detached HEAD is skipped" line_has "$dir/beta/memory" "detached HEAD"
check "a missing worktree folder is skipped" line_has "$dir/gamma/memory" "folder is missing"
check "nothing was pushed for the branch without an upstream" \
    bash -c "! git --git-dir='$remote' log alpha --format=%s | grep -Fq 'unpushed'"
check "total line" has "4 store(s): 1 ok, 3 skipped, 0 failed"

# --- uncommitted and staged files are reported and never committed ------------
new_case dirty alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/one.md one "remember: one"
echo "staged" >"$w/.mnemonic/notes/staged.md"
git -C "$w" add .mnemonic/notes/staged.md
echo "changed" >>"$w/.mnemonic/notes/start.md"
echo "untracked" >"$w/.mnemonic/notes/untracked.md"
run
check "exit 0" is "$rc" 0
check "counts them" has "3 uncommitted (1 staged, 1 modified, 1 untracked)"
check "the commit ahead was pushed" is "$(head_of "$remote" alpha)" "$(store_head "$w")"
check "the remote has no staged file" bash -c "! git --git-dir='$remote' ls-tree -r --name-only alpha | grep -Fq staged.md"
check "the staged file is still staged" is "$(git -C "$w" diff --cached --name-only)" ".mnemonic/notes/staged.md"
check "the edit is still unstaged" bash -c "git -C '$w' diff --name-only | grep -Fq start.md"
check "the untracked file is still there" test -f "$w/.mnemonic/notes/untracked.md"
check "no stash was made" bash -c "[ -z \"\$(git -C '$w' stash list)\" ]"

# --- dirty, and behind: the files stay put as the store moves -----------------
new_case dirty-behind alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/local.md local "remember: local"
echo "staged" >"$w/.mnemonic/notes/staged.md"
git -C "$w" add .mnemonic/notes/staged.md
echo "wip" >"$w/.mnemonic/notes/wip.md"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
run
check "exit 0" is "$rc" 0
check "rebased and pushed" has "rebased onto 1 new, pushed 1 commit(s)"
check "the staged file is still staged, and only it" is "$(git -C "$w" diff --cached --name-only)" ".mnemonic/notes/staged.md"
check "the untracked file is still there" test -f "$w/.mnemonic/notes/wip.md"
check "the incoming note arrived" test -f "$w/.mnemonic/notes/remote.md"

# --- dirty file collides with an incoming change: refuse, change nothing ------
new_case collision alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/local.md local "remember: local"
before=$(store_head "$w")
echo "my wip" >"$w/.mnemonic/notes/remote.md"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
run
check "exit 1" is "$rc" 1
check "says the files collide" has "uncommitted files collide with the rebase"
check "the store's head is where it was" is "$(store_head "$w")" "$before"
check "the work-in-progress file is intact" is "$(cat "$w/.mnemonic/notes/remote.md")" "my wip"
check "the remote did not get the local commit" bash -c "! git --git-dir='$remote' log alpha --format=%s | grep -Fq 'remember: local'"

# --- a push the remote refuses fails the run and is never forced --------------
new_case refused alpha beta
commit "$dir/alpha/memory" .mnemonic/notes/one.md one "remember: one"
commit "$dir/beta/memory" .mnemonic/notes/two.md two "remember: two"
cat >"$remote/hooks/pre-receive" <<'HOOK'
#!/bin/sh
while read old new ref; do [ "$ref" = refs/heads/alpha ] && { echo "rejected by test hook" >&2; exit 1; }; done
exit 0
HOOK
chmod +x "$remote/hooks/pre-receive"
run
check "exit 1" is "$rc" 1
check "the refused store keeps git's original reason" line_has FAILED "rejected by test hook"
check "the next store was still pushed" is "$(head_of "$remote" beta)" "$(store_head "$dir/beta/memory")"
check "nothing was forced" no_force_logged

# --- the push destination reaches the intended commit during the push ---------
new_case concurrent-push
push_remote="$dir/push.git"
git clone --quiet --bare "$remote" "$push_remote"
git -C "$vault" remote set-url --push origin "$push_remote"
commit "$vault" notes/one.md one "remember: one"
cat >"$push_remote/hooks/update" <<'HOOK'
#!/bin/sh
ref=$1 old=$2 new=$3
# The objects have arrived, but receive-pack has yet to update the ref.
git update-ref "$ref" "$new" "$old"
HOOK
chmod +x "$push_remote/hooks/update"
run
check "the push destination has the intended commit" is "$(head_of "$push_remote" main)" "$(store_head "$vault")"
check "the fetch remote still has the previous commit" is "$(head_of "$remote" main)" "$(git -C "$vault" rev-parse HEAD^)"
check "exit 0" is "$rc" 0
check "reports the commit was already on the remote" line_has "ok " "already on origin"
check "makes one push attempt" is "$(grep -Fc -- "git -C $vault push " "$scratch/git.log")" 1

# The middle destination refuses the commit that both other destinations have.
case_name=partial-push
third_remote="$dir/push-third.git"
git clone --quiet --bare "$push_remote" "$third_remote"
git -C "$vault" config --add remote.origin.pushurl "$remote"
git -C "$vault" config --add remote.origin.pushurl "$third_remote"
cat >"$remote/hooks/pre-receive" <<'HOOK'
#!/bin/sh
echo "rejected by second destination" >&2
exit 1
HOOK
chmod +x "$remote/hooks/pre-receive"
run
check "the first destination is at the intended commit" is "$(head_of "$push_remote" main)" "$(store_head "$vault")"
check "the second destination is still at the previous commit" is "$(head_of "$remote" main)" "$(git -C "$vault" rev-parse HEAD^)"
check "the third destination is at the intended commit" is "$(head_of "$third_remote" main)" "$(store_head "$vault")"
check "exit 1 when any destination lacks the commit" is "$rc" 1
check "keeps the second destination's rejection" line_has FAILED "rejected by second destination"

# An unreadable destination fails even when another destination has the commit.
case_name=unreadable-push
git -C "$vault" config --replace-all remote.origin.pushurl "$dir/missing.git"
git -C "$vault" config --add remote.origin.pushurl "$push_remote"
run
check "exit 1 when a push destination cannot be read" is "$rc" 1
check "keeps the original Git error" line_has FAILED "does not appear to be a git repository"

# --- a fetch that fails -------------------------------------------------------
new_case fetch-fails alpha
mv "$remote" "$remote.gone"
run
check "exit 1" is "$rc" 1
check "reports the fetch failure" has "fetch from origin failed"
mv "$remote.gone" "$remote"

# --- uncommitted files in a new directory are counted one by one --------------
new_case nested-untracked alpha
w="$dir/alpha/memory"
mkdir -p "$w/.mnemonic/new-dir"
echo a >"$w/.mnemonic/new-dir/a.md"
echo b >"$w/.mnemonic/new-dir/b.md"
run
check "counts both files" has "2 uncommitted (0 staged, 0 modified, 2 untracked)"

# --- the remote-tracking ref is gone: the upstream is still the configured one -
new_case no-tracking-ref alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/one.md one "remember: one"
git -C "$bare" update-ref -d refs/remotes/origin/alpha
run
check "exit 0" is "$rc" 0
check "the store is not reported as having no upstream" lacks "no upstream"
check "its commit was pushed" is "$(head_of "$remote" alpha)" "$(store_head "$w")"

# --- a registered worktree folder replaced by an empty one inside another clone
new_case replaced alpha
rm -rf "$dir/alpha"
git clone --quiet "$remote" "$dir/alpha" 2>/dev/null
mkdir "$dir/alpha/memory"
commit "$dir/alpha" notes/parent.md parent "remember: parent only"
run
check "the folder is skipped" line_has "$dir/alpha/memory" "not a git work tree of its own"
check "the parent clone's commit was not pushed" bash -c "! git --git-dir='$remote' log main --format=%s | grep -Fq 'parent only'"

# --- a commit made while the run compares: kept, and nothing is lost -----------
new_case race alpha
w="$dir/alpha/memory"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
export RACE_STORE="$w" RACE_FLAG="$dir/race.flag"
: >"$RACE_FLAG"
run
unset RACE_STORE RACE_FLAG
check "the run fails rather than moving past the new commit" is "$rc" 1
check "says the branch was not updated" has "was not updated"
check "the commit is still on the branch" bash -c "git -C '$w' log --format=%s | grep -Fq 'written meanwhile'"
check "nothing was pushed" is "$(head_of "$remote" alpha)" "$(git -C "$w" rev-parse origin/alpha)"
check "no deletion is staged" bash -c "! git -C '$w' status --porcelain | grep -Eq '^(D| D|.D)'"
run
check "the next run succeeds" is "$rc" 0
check "and the commit reaches the remote with the upstream's note" bash -c "git --git-dir='$remote' log alpha --format=%s | grep -Fq 'written meanwhile' && git --git-dir='$remote' ls-tree -r --name-only alpha | grep -Fq remote.md"
check "the store is clean" bash -c "[ -z \"\$(git -C '$w' status --porcelain)\" ]"

# --- a commit upstream already has, then edited there: not a failure -----------
new_case already-upstream alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/shared.md "shared" "remember: shared"
commit "$w" .mnemonic/notes/local.md local "remember: local"
upstream_commit alpha .mnemonic/notes/shared.md "shared" "remember: shared, as upstream wrote it"
git -C "$dir/other" pull --quiet --rebase origin alpha 2>/dev/null || true
commit "$dir/other" .mnemonic/notes/shared.md "shared, edited" "update: shared edited" alpha
run
check "exit 0" is "$rc" 0
check "the local note reached the remote" bash -c "git --git-dir='$remote' ls-tree -r --name-only alpha | grep -Fq local.md"
check "with the upstream's edit of the shared note" is "$(git --git-dir="$remote" show alpha:.mnemonic/notes/shared.md)" "shared, edited"

# --- a standalone clone at the registered path --------------------------------
new_case standalone alpha
w="$dir/alpha/memory"
git -C "$bare" worktree list --porcelain >/dev/null
rm -rf "$w"
git clone --quiet "$remote" "$w" 2>/dev/null
git -C "$w" checkout --quiet -b alpha origin/alpha
git -C "$w" config branch.alpha.remote origin
git -C "$w" config branch.alpha.merge refs/heads/alpha
commit "$w" .mnemonic/notes/unrelated.md unrelated "remember: unrelated clone"
run
check "the folder is skipped as not a worktree of the bare clone" line_has "$dir/alpha/memory" "is not a worktree of"
check "the unrelated clone's commit was not pushed" bash -c "! git --git-dir='$remote' log alpha --format=%s | grep -Fq 'unrelated clone'"
check "the help says the fetch updates remote-tracking refs, not that nothing changes" \
    bash -c "h=\$(memory-push --help) && grep -Fq 'remote-tracking refs' <<<\"\$h\" && ! grep -Fq 'changes nothing' <<<\"\$h\""

# --- a git command that fails mid-update stops the store, never reads as success
new_case injected alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/local.md local "remember: local"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
before=$(store_head "$w")
FAIL_GIT_MATCH="rev-list --merges" run
check "a failed merge query fails the store" has "cannot check the commits to replay for merges"
check "exit 1" is "$rc" 1
check "the store is unchanged" is "$(store_head "$w")" "$before"
check "nothing was pushed" bash -c "! git --git-dir='$remote' log alpha --format=%s | grep -Fq 'remember: local'"
FAIL_GIT_MATCH="rev-list --count" run
check "a failed count after the rebase fails the store" has "cannot count the commits to push after the rebase"
check "and exits 1" is "$rc" 1
check "without pushing" bash -c "! git --git-dir='$remote' log alpha --format=%s | grep -Fq 'remember: local'"

# --- a merge commit's own changes are not lost --------------------------------
new_case merge alpha
w="$dir/alpha/memory"
git -C "$w" checkout --quiet -b side
commit "$w" .mnemonic/notes/side.md side "remember: side"
git -C "$w" checkout --quiet alpha
git -C "$w" merge --quiet --no-ff --no-commit side >/dev/null 2>&1
echo "merge-only" >"$w/.mnemonic/notes/merge-only.md"
git -C "$w" add .mnemonic/notes/merge-only.md
git -C "$w" commit --quiet -m "merge side"
git -C "$w" branch --quiet -D side
before=$(store_head "$w")
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
run
check "exit 1" is "$rc" 1
check "says the rebase would lose changes" has "does not keep a merge commit's own changes"
check "the store's head is where it was" is "$(store_head "$w")" "$before"
check "the merge-only note is still in the store" test -f "$w/.mnemonic/notes/merge-only.md"
check "nothing of the store reached the remote" bash -c "! git --git-dir='$remote' log alpha --format=%s | grep -Fq 'merge side'"
check "the remote keeps the note it had" bash -c "git --git-dir='$remote' ls-tree -r --name-only alpha | grep -Fq remote.md"

# --- dry run ------------------------------------------------------------------
new_case dry alpha
w="$dir/alpha/memory"
commit "$w" .mnemonic/notes/local.md local "remember: local"
upstream_commit alpha .mnemonic/notes/remote.md remote "remember: remote"
before=$(store_head "$w")
remote_before=$(head_of "$remote" alpha)
run --dry-run
check "exit 0" is "$rc" 0
check "says what it would do" has "would rebase 1 onto 1 new, would push 1 commit(s)"
check "total says dry run" has "(dry run)"
check "the store is unchanged" is "$(store_head "$w")" "$before"
check "the remote is unchanged" is "$(head_of "$remote" alpha)" "$remote_before"
check "the same through the environment" bash -c "MEMORY_PUSH_DRY_RUN=1 memory-push | grep -Fq '(dry run)'"

# --- discovery ----------------------------------------------------------------
new_case dedupe alpha
# the vault is also a worktree of the bare clone: reported once
git -C "$bare" worktree add --quiet --detach "$dir/vault2" origin/main
export MEMORY_PUSH_VAULT="$dir/vault2"
run
check "a store that is both vault and worktree is listed once" is "$(grep -c "$dir/vault2" <<<"$out")" 1

new_case none
export MEMORY_PUSH_VAULT="$dir/no-vault" MEMORY_PUSH_BARE="$dir/no-bare.git"
run
check "no stores at all is a failure" is "$rc" 1
check "says so" has "found no memory stores"

new_case bad-arg
rc=0; memory-push --nope >/dev/null 2>&1 || rc=$?
check "an unknown argument is a usage error" is "$rc" 2

# --- the DAG ------------------------------------------------------------------
case_name=dag
home="$scratch/dagu-home"
mkdir -p "$home"
if command -v dagu >/dev/null 2>&1; then
    dry_rc=0
    dry="$(dagu dry --dagu-home "$home" "$root/sub-dags/memory-push-run.yml" 2>&1)" || dry_rc=$?
    check "the sub-DAG dry-runs successfully" is "$dry_rc" 0
    check "and names the sub-DAG" grep -Fq "memory-push-run" <<<"$dry"
    check "and reports no error" no_error_in_dry
else
    echo "skip $case_name: dagu is not installed"
fi

echo
if [ "$failures" -gt 0 ]; then
    echo "$failures check(s) failed" >&2
    exit 1
fi
echo "all checks passed"
