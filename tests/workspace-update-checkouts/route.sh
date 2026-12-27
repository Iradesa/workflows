#!/usr/bin/env bash
# Exercises bin/workspace-checkouts against local bare repositories standing in for
# GitHub, with trowel stubbed to validate nothing. Checks the registry (built-ins,
# globs, checkouts it cannot follow), which checkouts a push fast-forwards, the guards
# that leave a checkout alone, and the Trowel snippet. Also checks that
# workspace-update-checkouts pulls only for a branch push, and still refreshes the
# snippet after a failed pull. No network, no real Trowel.
# Usage: tests/workspace-update-checkouts/route.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
bin="$root/bin/workspace-checkouts"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

failures=0
checks=0
pass() { checks=$((checks + 1)); echo "ok   $1"; }
fail() { checks=$((checks + 1)); failures=$((failures + 1)); echo "FAIL $1" >&2; }
quiet() { "$@" >/dev/null 2>&1; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }

# The real git, not the workspace's git shim, which needs an operator to commit.
realgit=""
while IFS= read -r c; do
    if ! grep -q 'git shim' "$c" 2>/dev/null; then realgit=$c; break; fi
done < <(type -ap git | sed 's/^git is //')
[ -n "$realgit" ] || { echo "no real git on PATH" >&2; exit 1; }
mkdir -p "$tmp/realgit"
ln -s "$realgit" "$tmp/realgit/git"
export PATH="$tmp/realgit:$PATH"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset OPERATOR GIT_OPERATOR GIT_CONFIG_COUNT

g() { "$realgit" -c user.name=test -c user.email=test@example.com -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }

# origin REPO: a bare repository at gh/<owner>/<name>.git with branches main and workspace/a
origin() {
    local bare="$tmp/gh/$1.git" seed="$tmp/seed/$1"
    g init -q --bare "$bare"
    g clone -q "$bare" "$seed" 2>/dev/null
    g -C "$seed" commit -q --allow-empty -m one
    g -C "$seed" push -q origin HEAD:main HEAD:workspace/a HEAD:workspace/b
}
# advance REPO BRANCH: push a new commit to BRANCH of REPO
advance() {
    local seed="$tmp/seed/$1"
    g -C "$seed" fetch -q origin "$2"
    g -C "$seed" checkout -q -B "$2" FETCH_HEAD
    g -C "$seed" commit -q --allow-empty -m "advance $2"
    g -C "$seed" push -q origin "$2"
}
clone() { g clone -q -b "$3" "$tmp/gh/$1.git" "$2"; }
head_of() { g -C "$1" rev-parse HEAD; }
tip_of() { g -C "$tmp/gh/$1.git" rev-parse "$2"; }

origin acme/workflows
origin acme/tools
origin acme/other
clone acme/workflows "$tmp/w/main" main
clone acme/workflows "$tmp/w/local" workspace/a
clone acme/tools "$tmp/p/tools/main" main
clone acme/other "$tmp/p/other/main" main
clone acme/tools "$tmp/p/dirty/main" main
mkdir -p "$tmp/p/plain/main"
clone acme/tools "$tmp/p/detached/main" main
g -C "$tmp/p/detached/main" checkout -q --detach

cat >"$tmp/checkouts.yml" <<EOF
checkouts:
  - $tmp/p/*/main
  - $tmp/p/tools/main
  - $tmp/missing/*
  - $tmp/p/tools/main/sub
EOF
mkdir -p "$tmp/p/tools/main/sub"
mkdir -p "$tmp/stubs" "$tmp/trowel/conf.d"
printf '#!/bin/sh\nexit 0\n' >"$tmp/stubs/trowel"
chmod +x "$tmp/stubs/trowel"
echo 'subjects: []' >"$tmp/trowel/config.yml"

export WORKSPACE_CHECKOUTS="$tmp/checkouts.yml"
export WORKSPACE_CHECKOUTS_BUILTIN="$tmp/w/main $tmp/w/local"
export WORKSPACE_CHECKOUTS_WORKSPACE_CONFIG="$tmp/workspace-config.yml"
export WORKSPACE_CHECKOUTS_TROWEL_CONFIG="$tmp/trowel/config.yml"
export WORKSPACE_CHECKOUTS_TROWEL="$tmp/stubs/trowel"
export WORKSPACE_CHECKOUTS_WORKSPACE=test

# --- list
list="$("$bin" list 2>"$tmp/list.err")"
expected="$(printf '%s\n' \
    "$tmp/w/main	acme/workflows	refs/heads/main	origin" \
    "$tmp/w/local	acme/workflows	refs/heads/workspace/a	origin" \
    "$tmp/p/dirty/main	acme/tools	refs/heads/main	origin" \
    "$tmp/p/other/main	acme/other	refs/heads/main	origin" \
    "$tmp/p/tools/main	acme/tools	refs/heads/main	origin")"
check "list: built-ins, then globs, each checkout once" [ "$list" = "$expected" ]
check "list: ignores a detached head" grep -q "detached/main is on a detached head" "$tmp/list.err"
check "list: ignores a folder that is not a checkout" grep -q "plain/main is not a Git checkout" "$tmp/list.err"
check "list: a folder inside a checkout does not select the checkout" grep -q "tools/main/sub is inside the checkout" "$tmp/list.err"

# --- route
route() { REPO="$1" REF="$2" SHA="${3:-}" "$bin" route >"$tmp/route.out" 2>"$tmp/route.err"; }

advance acme/workflows workspace/a
advance acme/workflows workspace/b
main_before="$(head_of "$tmp/w/main")"
check "route: a push to the workspace branch succeeds" route acme/workflows refs/heads/workspace/a
check "route: fast-forwards the checkout on that branch" [ "$(head_of "$tmp/w/local")" = "$(tip_of acme/workflows workspace/a)" ]
check "route: leaves a checkout on another branch of the repository" [ "$(head_of "$tmp/w/main")" = "$main_before" ]

check "route: a push to another workspace's branch succeeds" route acme/workflows refs/heads/workspace/b
check "route: says no checkout tracks it" grep -q "no checkout tracks acme/workflows workspace/b" "$tmp/route.out"

advance acme/workflows main
advance acme/tools main
tools_before="$(head_of "$tmp/p/tools/main")"
check "route: matches the repository case-insensitively" route Acme/Workflows refs/heads/main
check "route: fast-forwards main" [ "$(head_of "$tmp/w/main")" = "$(tip_of acme/workflows main)" ]
check "route: leaves another repository's checkout on the same branch" [ "$(head_of "$tmp/p/tools/main")" = "$tools_before" ]

g -C "$tmp/w/main" fetch -q origin workspace/b
fetch_before=$(g -C "$tmp/w/main" rev-parse FETCH_HEAD)
check "route: succeeds again on the same tip" route acme/workflows refs/heads/main
check "route: keeps ORIG_HEAD on an already-current checkout" [ "$(g -C "$tmp/w/main" rev-parse ORIG_HEAD)" = "$main_before" ]
check "route: keeps an earlier FETCH_HEAD" [ "$(g -C "$tmp/w/main" rev-parse FETCH_HEAD)" = "$fetch_before" ]
g -C "$tmp/w/main" commit -q --allow-empty -m "ahead of origin"
ahead_tip=$(head_of "$tmp/w/main")
check "route: succeeds when a checkout already contains the tracked tip" route acme/workflows refs/heads/main
check "route: keeps the commit ahead of the tracked tip" [ "$(head_of "$tmp/w/main")" = "$ahead_tip" ]

advance acme/tools main
echo change >"$tmp/p/dirty/main/tracked"
g -C "$tmp/p/dirty/main" add tracked
dirty_before="$(head_of "$tmp/p/dirty/main")"
if route acme/tools refs/heads/main; then fail "route: exits 1 for a dirty checkout"; else pass "route: exits 1 for a dirty checkout"; fi
check "route: reports the dirty checkout" grep -q "dirty/main has uncommitted" "$tmp/route.err"
check "route: leaves the dirty checkout where it was" [ "$(head_of "$tmp/p/dirty/main")" = "$dirty_before" ]
check "route: still fast-forwards the clean checkout" [ "$(head_of "$tmp/p/tools/main")" = "$(tip_of acme/tools main)" ]
g -C "$tmp/p/dirty/main" reset -q --hard

advance acme/tools main
echo draft >"$tmp/p/dirty/main/draft.txt"
dirty_before="$(head_of "$tmp/p/dirty/main")"
if route acme/tools refs/heads/main; then fail "route: exits 1 for an untracked file"; else pass "route: exits 1 for an untracked file"; fi
check "route: leaves the checkout with an untracked file where it was" [ "$(head_of "$tmp/p/dirty/main")" = "$dirty_before" ]
g -C "$tmp/p/dirty/main" config status.showUntrackedFiles no
if route acme/tools refs/heads/main; then fail "route: exits 1 for an untracked file that status.showUntrackedFiles hides"; else pass "route: exits 1 for an untracked file that status.showUntrackedFiles hides"; fi
check "route: leaves that checkout where it was" [ "$(head_of "$tmp/p/dirty/main")" = "$dirty_before" ]
g -C "$tmp/p/dirty/main" config --unset status.showUntrackedFiles
rm "$tmp/p/dirty/main/draft.txt"

advance acme/other main
g -C "$tmp/p/other/main" commit -q --allow-empty -m "local work"
local_work="$(head_of "$tmp/p/other/main")"
if route acme/other refs/heads/main; then fail "route: exits 1 for a diverged checkout"; else pass "route: exits 1 for a diverged checkout"; fi
check "route: reports the diverged checkout" grep -q "other/main cannot fast-forward" "$tmp/route.err"
check "route: keeps the local commit" [ "$(head_of "$tmp/p/other/main")" = "$local_work" ]

check "route: a deleted branch pulls nothing" route acme/tools refs/heads/main 0000000000000000000000000000000000000000
check "route: says the branch was deleted" grep -q "push deleted" "$tmp/route.out"


# --- checkouts registered on their own: each case gets a registry of one
alone() { WORKSPACE_CHECKOUTS_BUILTIN="" WORKSPACE_CHECKOUTS="$tmp/alone.yml" "$@"; }
register() { printf 'checkouts:\n' >"$tmp/alone.yml"; for p in "$@"; do printf '  - "%s"\n' "$p" >>"$tmp/alone.yml"; done; }
expect_refusal() {
    if alone route "$@"; then return 1; fi
    grep -q 'cannot fast-forward' "$tmp/route.err"
}

clone acme/other "$tmp/q/other-behind" main
g -C "$tmp/q/other-behind" reset -q --hard "$(g -C "$tmp/p/other/main" rev-parse HEAD^)"
register "$tmp/p/other/main" "$tmp/q/other-behind"
check "route: reports a divergence even with another checkout to update" expect_refusal acme/other refs/heads/main
check "route: still fast-forwards a later checkout after a refused divergence" [ "$(head_of "$tmp/q/other-behind")" = "$(tip_of acme/other main)" ]

# An ignored file that the incoming commits start to track must not be overwritten
origin acme/ign
echo ignored.txt >"$tmp/seed/acme/ign/.gitignore"
g -C "$tmp/seed/acme/ign" add .gitignore
g -C "$tmp/seed/acme/ign" commit -q -m ignore
g -C "$tmp/seed/acme/ign" push -q origin HEAD:main
clone acme/ign "$tmp/q/ign" main
echo local >"$tmp/q/ign/ignored.txt"
echo remote >"$tmp/seed/acme/ign/ignored.txt"
g -C "$tmp/seed/acme/ign" add -f ignored.txt
g -C "$tmp/seed/acme/ign" commit -q -m "track ignored.txt"
g -C "$tmp/seed/acme/ign" push -q origin HEAD:main
ign_before="$(head_of "$tmp/q/ign")"
register "$tmp/q/ign"
if alone route acme/ign refs/heads/main; then fail "route: exits 1 rather than overwrite an ignored file"; else pass "route: exits 1 rather than overwrite an ignored file"; fi
check "route: leaves HEAD when the update would overwrite an ignored file" [ "$(head_of "$tmp/q/ign")" = "$ign_before" ]
check "route: keeps the ignored file's contents" [ "$(cat "$tmp/q/ign/ignored.txt")" = local ]

# --- automatic fork-sync detection from /etc/workspace/config.yml and safety guards
set_ws_config() { printf '%s\n' "$1" >"$WORKSPACE_CHECKOUTS_WORKSPACE_CONFIG"; }
rm -f "$WORKSPACE_CHECKOUTS_WORKSPACE_CONFIG"

# Prepare all four fork-synced workspace repos under boblangley/* plus non-matching repos
for repo in boblangley/workflows boblangley/skills boblangley/workspace-ansible boblangley/workspace-dotfiles boblangley/other-app wyrd-company/workflows; do
    origin "$repo"
done

# Use boblangley/workspace-dotfiles with an ignored file to exercise full guard + rewrite checks
echo ignored.txt >"$tmp/seed/boblangley/workspace-dotfiles/.gitignore"
echo 'ignored_dir/' >>"$tmp/seed/boblangley/workspace-dotfiles/.gitignore"
g -C "$tmp/seed/boblangley/workspace-dotfiles" add .gitignore
g -C "$tmp/seed/boblangley/workspace-dotfiles" commit -q -m "add gitignore"
g -C "$tmp/seed/boblangley/workspace-dotfiles" push -q origin HEAD:main
clone boblangley/workspace-dotfiles "$tmp/f/workspace-dotfiles" main
base_tip=$(head_of "$tmp/f/workspace-dotfiles")
echo remote >"$tmp/seed/boblangley/workspace-dotfiles/ignored.txt"
g -C "$tmp/seed/boblangley/workspace-dotfiles" add -f ignored.txt
g -C "$tmp/seed/boblangley/workspace-dotfiles" commit -q -m "rebased fork tip"
g -C "$tmp/seed/boblangley/workspace-dotfiles" push -q origin HEAD:main
fork_after=$(tip_of boblangley/workspace-dotfiles main)
g -C "$tmp/f/workspace-dotfiles" commit -q --allow-empty -m "old fork tip"
fork_before=$(head_of "$tmp/f/workspace-dotfiles")
fork_remote="$tmp/gh/boblangley/workspace-dotfiles.git"
tag=refs/tags/fork-sync/backup-20261224T062400Z
wrong_tag=refs/tags/fork-sync/backup-20261224T062300Z
saved="refs/workspace-checkouts/fork-sync/$fork_before"

# Publish a valid remote backup tag so config-detection tests isolate config behavior
g -C "$fork_remote" fetch -q --no-tags "$tmp/f/workspace-dotfiles" HEAD:"$tag"
register "$tmp/f/workspace-dotfiles"

# Missing config -> fast-forward only
check "fork config: missing config refuses divergent main" expect_refusal boblangley/workspace-dotfiles refs/heads/main
check "fork config: missing config keeps HEAD" [ "$(head_of "$tmp/f/workspace-dotfiles")" = "$fork_before" ]

# Non-forked workspace (empty upstream_org, omitted upstream_org, upstream_org == org)
set_ws_config $'org: boblangley\nupstream_org: ""'
check "fork config: empty upstream_org refuses divergent main" expect_refusal boblangley/workspace-dotfiles refs/heads/main
set_ws_config $'org: boblangley'
check "fork config: omitted upstream_org refuses divergent main" expect_refusal boblangley/workspace-dotfiles refs/heads/main
set_ws_config $'org: boblangley\nupstream_org: boblangley'
check "fork config: upstream_org == org refuses divergent main" expect_refusal boblangley/workspace-dotfiles refs/heads/main
set_ws_config $'org: BobLangley\nupstream_org: boblangley'
check "fork config: upstream_org == org (case-insensitive) refuses divergent main" expect_refusal boblangley/workspace-dotfiles refs/heads/main

# Malformed workspace config fails closed in list, route, and trowel (keeping live snippet)
check "fork config: write live snippet before malformed config checks" quiet alone "$bin" trowel
fork_snippet="$tmp/trowel/conf.d/50-workspace-checkouts.yml"
snippet_before=$(cat "$fork_snippet")
for bad_cfg in "org: [" "org: [boblangley]" "upstream_org: true" "org: {a: b}" "- list" $'org: bad/org\nupstream_org: wyrd-company'; do
    set_ws_config "$bad_cfg"
    if alone "$bin" list >/dev/null 2>&1; then fail "fork config: list fails for '$bad_cfg'"; else pass "fork config: list fails for '$bad_cfg'"; fi
    if alone route boblangley/workspace-dotfiles refs/heads/main; then fail "fork config: route fails for '$bad_cfg'"; else pass "fork config: route fails for '$bad_cfg'"; fi
    if alone "$bin" trowel >/dev/null 2>&1; then fail "fork config: trowel fails for '$bad_cfg'"; else pass "fork config: trowel fails for '$bad_cfg'"; fi
    check "fork config: trowel keeps live snippet for '$bad_cfg'" [ "$(cat "$fork_snippet")" = "$snippet_before" ]
done

# Enable forked workspace (mixed case to verify case-insensitive matching)
set_ws_config $'org: BobLangley\nupstream_org: Wyrd-Company\nansible_repo: https://github.com/boblangley/workspace-ansible.git\ndotfiles_repo: https://github.com/boblangley/workspace-dotfiles.git'

# Backup tag verification: remove remote backup tag and test local-only, wrong-name, wrong-commit
g -C "$fork_remote" update-ref -d "$tag" "$fork_before"
g -C "$tmp/f/workspace-dotfiles" update-ref "$tag" "$fork_before"
check "fork tag: rejects a locally tagged divergence" expect_refusal boblangley/workspace-dotfiles refs/heads/main
check "fork tag: keeps divergent HEAD when only local tag exists" [ "$(head_of "$tmp/f/workspace-dotfiles")" = "$fork_before" ]
g -C "$tmp/f/workspace-dotfiles" update-ref -d "$tag" "$fork_before"
g -C "$fork_remote" fetch -q --no-tags "$tmp/f/workspace-dotfiles" HEAD:refs/tags/v1
check "fork tag: requires a fork-sync backup tag rather than a release tag" expect_refusal boblangley/workspace-dotfiles refs/heads/main
g -C "$fork_remote" update-ref -d refs/tags/v1 "$fork_before"
g -C "$fork_remote" update-ref "$wrong_tag" "$base_tip"
check "fork tag: requires a remote backup of the exact old fork tip" expect_refusal boblangley/workspace-dotfiles refs/heads/main
g -C "$fork_remote" fetch -q --no-tags "$tmp/f/workspace-dotfiles" HEAD:"$tag"

# Branch and upstream guards on an eligible fork repo
g -C "$tmp/f/workspace-dotfiles" switch -q -c topic
g -C "$tmp/f/workspace-dotfiles" branch -q --set-upstream-to=origin/main topic
check "fork guard: refuses a rewrite on a local branch other than main" expect_refusal boblangley/workspace-dotfiles refs/heads/main
g -C "$tmp/f/workspace-dotfiles" switch -q main
g -C "$fork_remote" update-ref refs/heads/workspace/a "$fork_after"
g -C "$tmp/f/workspace-dotfiles" fetch -q origin
g -C "$tmp/f/workspace-dotfiles" branch -q --set-upstream-to=origin/workspace/a main
check "fork guard: refuses a rewrite of main tracking a different remote branch" expect_refusal boblangley/workspace-dotfiles refs/heads/workspace/a
g -C "$tmp/f/workspace-dotfiles" branch -q --set-upstream-to=origin/main main

# Ignored-file and ignored-directory collision guards on fork rewrite
echo local >"$tmp/f/workspace-dotfiles/ignored.txt"
if alone route boblangley/workspace-dotfiles refs/heads/main; then fail "fork guard: refuses ignored-file collision on fork rewrite"; else pass "fork guard: refuses ignored-file collision on fork rewrite"; fi
check "fork guard: keeps ignored file and old HEAD on blocked rewrite" [ "$(cat "$tmp/f/workspace-dotfiles/ignored.txt") $(head_of "$tmp/f/workspace-dotfiles")" = "local $fork_before" ]
if quiet g -C "$tmp/f/workspace-dotfiles" show-ref --verify "$saved"; then fail "fork guard: aborts recovery ref on blocked rewrite"; else pass "fork guard: aborts recovery ref on blocked rewrite"; fi
rm "$tmp/f/workspace-dotfiles/ignored.txt"

# Nested ignored directory collision (incoming commit tracks a file inside an ignored directory)
origin acme/igndir
echo 'cache/' >"$tmp/seed/acme/igndir/.gitignore"
g -C "$tmp/seed/acme/igndir" add .gitignore
g -C "$tmp/seed/acme/igndir" commit -q -m "ignore cache dir"
g -C "$tmp/seed/acme/igndir" push -q origin HEAD:main
clone acme/igndir "$tmp/q/igndir" main
mkdir -p "$tmp/q/igndir/cache"
echo keep >"$tmp/q/igndir/cache/data.txt"
mkdir -p "$tmp/seed/acme/igndir/cache"
echo overwrite >"$tmp/seed/acme/igndir/cache/data.txt"
g -C "$tmp/seed/acme/igndir" add -f cache/data.txt
g -C "$tmp/seed/acme/igndir" commit -q -m "track cache/data.txt"
g -C "$tmp/seed/acme/igndir" push -q origin HEAD:main
igndir_before=$(head_of "$tmp/q/igndir")
register "$tmp/q/igndir"
if alone route acme/igndir refs/heads/main; then fail "route: refuses ignored-directory file collision"; else pass "route: refuses ignored-directory file collision"; fi
check "route: keeps ignored-directory file and HEAD" [ "$(cat "$tmp/q/igndir/cache/data.txt") $(head_of "$tmp/q/igndir")" = "keep $igndir_before" ]
register "$tmp/f/workspace-dotfiles"

# Interrupted detached HEAD on a fork-synced checkout keeps Trowel subscription and reports visibly
check "trowel: subscribes to fork repo before interrupted rewrite" quiet alone "$bin" trowel
snippet_before=$(cat "$fork_snippet")
g -C "$tmp/f/workspace-dotfiles" switch -q --detach "$fork_after"
if alone route boblangley/workspace-dotfiles refs/heads/main; then fail "route: fails for a detached fork-synced checkout"; else pass "route: fails for a detached fork-synced checkout"; fi
check "route: reports detached fork checkout and how to reattach it" grep -q 'is on a detached head; reattach it to main before updating' "$tmp/route.err"
check "trowel: still sees detached fork checkout" quiet alone "$bin" trowel
check "trowel: keeps subscription for detached fork checkout" [ "$(cat "$fork_snippet")" = "$snippet_before" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main

# Sibling worktree detached while main worktree is on refs/heads/main must be ignored normally
g clone -q --bare "$tmp/gh/boblangley/workflows.git" "$tmp/f/workflows-bare.git"
g -C "$tmp/f/workflows-bare.git" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
g -C "$tmp/f/workflows-bare.git" fetch -q origin
g -C "$tmp/f/workflows-bare.git" worktree add -q "$tmp/f/wf-main" main
g -C "$tmp/f/wf-main" branch -q --set-upstream-to=origin/main main
g -C "$tmp/f/workflows-bare.git" worktree add -q --detach "$tmp/f/wf-local" workspace/a
register "$tmp/f/wf-main" "$tmp/f/wf-local"
wf_list="$(alone "$bin" list 2>"$tmp/wf-list.err")"
check "list: detached sibling worktree is ignored when main is checked out elsewhere" grep -q 'wf-local is on a detached head; ignored' "$tmp/wf-list.err"
check "list: detached sibling worktree is not emitted as main" [ "$(grep -c 'wf-local' <<<"$wf_list" || true)" = 0 ]
# A deleted (prunable) main worktree must not suppress a genuine detached checkout
rm -rf "$tmp/f/wf-main"
register "$tmp/f/wf-local"
wf_prunable_list="$(alone "$bin" list 2>"$tmp/wf-prunable.err")"
check "list: prunable sibling main worktree does not suppress detached fork checkout" grep -q 'wf-local is on a detached head; reattach it to main before updating' "$tmp/wf-prunable.err"
check "list: detached fork checkout is still emitted when sibling main is prunable" grep -Fq "$tmp/f/wf-local	boblangley/workflows	refs/heads/main	origin" <<<"$wf_prunable_list"

# All four fork-synced repos match automatically; non-forked and upstream repos stay ff-only
setup_diverged() {
    local repo="$1" dest="$2"
    clone "$repo" "$dest" main
    advance "$repo" main
    g -C "$dest" commit -q --allow-empty -m "old fork tip"
    local old_tip
    old_tip=$(head_of "$dest")
    g -C "$tmp/gh/$repo.git" fetch -q --no-tags "$dest" "HEAD:refs/tags/fork-sync/backup-20261224T062500Z"
    printf '%s' "$old_tip"
}
wf_old=$(setup_diverged boblangley/workflows "$tmp/f/workflows/main")
skills_old=$(setup_diverged boblangley/skills "$tmp/f/skills")
ansible_old=$(setup_diverged boblangley/workspace-ansible "$tmp/f/workspace-ansible/main")
other_old=$(setup_diverged boblangley/other-app "$tmp/f/other-app/main")
upstream_old=$(setup_diverged wyrd-company/workflows "$tmp/f/upstream-workflows/main")
# Also check a workspace branch (/workflows/local) on boblangley/workflows stays ff-only
clone boblangley/workflows "$tmp/f/workflows/local" workspace/a
advance boblangley/workflows workspace/a
g -C "$tmp/f/workflows/local" commit -q --allow-empty -m "local workspace diverge"
wf_local_old=$(head_of "$tmp/f/workflows/local")
g -C "$tmp/gh/boblangley/workflows.git" fetch -q --no-tags "$tmp/f/workflows/local" "HEAD:refs/tags/fork-sync/backup-20261224T062600Z"

register "$tmp/f/workflows/main" "$tmp/f/workflows/local" "$tmp/f/skills" "$tmp/f/workspace-ansible/main" "$tmp/f/other-app/main" "$tmp/f/upstream-workflows/main"
check "fork repos: follows /workflows/main automatically" alone route boblangley/workflows refs/heads/main
check "fork repos: /workflows/main updated and saved old tip" [ "$(head_of "$tmp/f/workflows/main") $(g -C "$tmp/f/workflows/main" rev-parse "refs/workspace-checkouts/fork-sync/$wf_old")" = "$(tip_of boblangley/workflows main) $wf_old" ]
check "fork repos: /workflows/local workspace branch stays ff-only" expect_refusal boblangley/workflows refs/heads/workspace/a
check "fork repos: /workflows/local kept its local commit" [ "$(head_of "$tmp/f/workflows/local")" = "$wf_local_old" ]
check "fork repos: follows /skills automatically" alone route boblangley/skills refs/heads/main
check "fork repos: /skills updated and saved old tip" [ "$(head_of "$tmp/f/skills") $(g -C "$tmp/f/skills" rev-parse "refs/workspace-checkouts/fork-sync/$skills_old")" = "$(tip_of boblangley/skills main) $skills_old" ]
check "fork repos: follows workspace-ansible automatically" alone route boblangley/workspace-ansible refs/heads/main
check "fork repos: workspace-ansible updated and saved old tip" [ "$(head_of "$tmp/f/workspace-ansible/main") $(g -C "$tmp/f/workspace-ansible/main" rev-parse "refs/workspace-checkouts/fork-sync/$ansible_old")" = "$(tip_of boblangley/workspace-ansible main) $ansible_old" ]
check "fork repos: non-workspace repo under same org stays ff-only" expect_refusal boblangley/other-app refs/heads/main
check "fork repos: non-workspace repo kept its local commit" [ "$(head_of "$tmp/f/other-app/main")" = "$other_old" ]
check "fork repos: upstream org repo stays ff-only" expect_refusal wyrd-company/workflows refs/heads/main
check "fork repos: upstream org repo kept its local commit" [ "$(head_of "$tmp/f/upstream-workflows/main")" = "$upstream_old" ]

# Issue #4 edge cases: core.logAllRefUpdates=false (no HEAD reflog) and tag named 'main'
register "$tmp/f/workspace-dotfiles"
g -C "$tmp/f/workspace-dotfiles" config core.logAllRefUpdates false
rm -rf "$tmp/f/workspace-dotfiles/.git/logs"
g -C "$tmp/f/workspace-dotfiles" tag main "$base_tip"
g -C "$tmp/f/workspace-dotfiles" update-ref ORIG_HEAD "$base_tip"
g -C "$tmp/f/workspace-dotfiles" fetch -q origin workspace/a
dotfiles_fetch_before=$(g -C "$tmp/f/workspace-dotfiles" rev-parse FETCH_HEAD)

# Give topic a distinct committed file (topic.txt) so race tests verify index and tree cleanliness
g -C "$tmp/f/workspace-dotfiles" switch -q topic
echo from-topic >"$tmp/f/workspace-dotfiles/topic.txt"
g -C "$tmp/f/workspace-dotfiles" add topic.txt
g -C "$tmp/f/workspace-dotfiles" commit -q -m "topic file"
topic_tip=$(head_of "$tmp/f/workspace-dotfiles")
g -C "$tmp/f/workspace-dotfiles" switch -q main

# Pending clean-status merge (MERGE_HEAD via -s ours) must be refused on fork-sync
g -C "$tmp/f/workspace-dotfiles" merge -q --no-commit --no-ff -s ours refs/heads/topic
check "fork guard: clean-status pending merge has empty porcelain status" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
if alone route boblangley/workspace-dotfiles refs/heads/main; then fail "fork guard: refuses update during clean-status pending merge"; else pass "fork guard: refuses update during clean-status pending merge"; fi
check "fork guard: reports Git operation in progress" grep -q 'has a Git operation in progress' "$tmp/route.err"
check "fork guard: leaves HEAD intact during pending merge" [ "$(head_of "$tmp/f/workspace-dotfiles")" = "$fork_before" ]
check "fork guard: leaves MERGE_HEAD intact during pending merge" test -e "$tmp/f/workspace-dotfiles/.git/MERGE_HEAD"
g -C "$tmp/f/workspace-dotfiles" merge --abort

# Concurrent branch-switch, ignored-file TOCTOU, remote repoint, interrupt, and ref-movement tests
mkdir "$tmp/forkwrap"
cat >"$tmp/forkwrap/git" <<EOF
#!/bin/sh
# Detect switch / update-ref subcommands even when preceded by -c key=val
sub=""
i=1
prev_flag=""
for arg in "\$@"; do
    if [ -n "\$prev_flag" ]; then
        prev_flag=""
        continue
    fi
    case "\$arg" in
        -C|-c) prev_flag=1 ;;
        -*) ;;
        *) sub="\$arg"; break ;;
    esac
done
if [ "\$2" = "$tmp/f/workspace-dotfiles" ]; then
    case "\$sub:\$FORK_RACE" in
        ls-remote:remote-main)
            "$realgit" -C "$fork_remote" update-ref refs/heads/main "$base_tip" "$fork_after" || exit \$? ;;
        switch:ignored-at-switch)
            echo local >"$tmp/f/workspace-dotfiles/ignored.txt" ;;
        switch:topic-before-switch)
            if [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" switch -q topic || exit \$?
            fi ;;
        switch:detach-before-switch)
            if [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" switch -q --detach "$base_tip" || exit \$?
            fi ;;
        switch:detach-same-before-switch)
            if [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" switch -q --detach "$fork_before" || exit \$?
            fi ;;
        update-ref:new-branch-before-tx)
            if [ -e "$tmp/switch-done" ] && [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" switch -q -c newwork || exit \$?
            fi ;;
        update-ref:topic-before-tx)
            if [ -e "$tmp/switch-done" ] && [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" switch -q topic || exit \$?
            fi ;;
        update-ref:tracking-ref)
            if [ -e "$tmp/switch-done" ] && [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" update-ref refs/remotes/origin/main "$base_tip" "$fork_after" || exit \$?
            fi ;;
        update-ref:local-main)
            if [ -e "$tmp/switch-done" ] && [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" update-ref refs/heads/main "$base_tip" "$fork_before" || exit \$?
            fi ;;
        update-ref:term-before-tx)
            if [ -e "$tmp/switch-done" ] && [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                kill -TERM "\$PPID" 2>/dev/null || true
                exit 143
            fi ;;
    esac
fi
"$realgit" "\$@" || exit \$?
if [ "\$2" = "$tmp/f/workspace-dotfiles" ]; then
    case "\$sub:\$FORK_RACE" in
        switch:*) touch "$tmp/switch-done" ;;
        remote:repoint-after-discover)
            if [ ! -e "$tmp/race-fired" ]; then
                touch "$tmp/race-fired"
                "$realgit" -C "$tmp/f/workspace-dotfiles" remote set-url origin "$tmp/gh/boblangley/other-app.git"
            fi ;;
        ls-remote:checkout-branch) "$realgit" -C "$tmp/f/workspace-dotfiles" switch -q topic ;;
        ls-remote:untracked-file) echo draft >"$tmp/f/workspace-dotfiles/draft.txt" ;;
        ls-remote:upstream) "$realgit" -C "$tmp/f/workspace-dotfiles" branch -q --set-upstream-to=origin/workspace/a main ;;
    esac
fi
EOF
chmod +x "$tmp/forkwrap/git"
fork_race() { rm -f "$tmp/race-fired" "$tmp/switch-done"; PATH="$tmp/forkwrap:$PATH" FORK_RACE="$1" expect_refusal boblangley/workspace-dotfiles refs/heads/main; }

# P0: ignored file created at entry to git switch (after preflight clean check) must not be overwritten
check "fork guard: refuses ignored file created at entry to git switch" fork_race ignored-at-switch
check "fork guard: preserves late ignored file bytes and old HEAD" [ "$(cat "$tmp/f/workspace-dotfiles/ignored.txt") $(head_of "$tmp/f/workspace-dotfiles") $(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD)" = "local $fork_before refs/heads/main" ]
if quiet g -C "$tmp/f/workspace-dotfiles" show-ref --verify "$saved"; then fail "fork guard: no recovery ref after late ignored collision"; else pass "fork guard: no recovery ref after late ignored collision"; fi
check "fork guard: cleans up temporary fork-sync branch after late ignored collision" [ -z "$(g -C "$tmp/f/workspace-dotfiles" for-each-ref --format='%(refname)' 'refs/heads/workspace-checkouts-fork-sync-*')" ]
rm "$tmp/f/workspace-dotfiles/ignored.txt"

# P1: repointing origin URL after discovery to another repo with a backup tag must be refused
g -C "$tmp/gh/boblangley/other-app.git" fetch -q --no-tags "$tmp/f/workspace-dotfiles" "HEAD:refs/tags/fork-sync/backup-20261224T062700Z"
rm -f "$tmp/race-fired" "$tmp/switch-done"
if PATH="$tmp/forkwrap:$PATH" FORK_RACE=repoint-after-discover alone route boblangley/workspace-dotfiles refs/heads/main; then fail "fork race: refuses update when remote URL is repointed after discovery"; else pass "fork race: refuses update when remote URL is repointed after discovery"; fi
check "fork race: leaves HEAD unchanged when remote URL is repointed" [ "$(head_of "$tmp/f/workspace-dotfiles")" = "$fork_before" ]
g -C "$tmp/f/workspace-dotfiles" remote set-url origin "$fork_remote"

check "fork race: requires remote to still advertise fetched tip" fork_race remote-main
g -C "$fork_remote" update-ref refs/heads/main "$fork_after" "$base_tip"

check "fork race: detects branch change during remote query" fork_race checkout-branch
check "fork race: leaves branch selected during remote query" [ "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(head_of "$tmp/f/workspace-dotfiles")" = "refs/heads/topic $topic_tip" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main

check "fork race: refuses local file created during remote query" fork_race untracked-file
check "fork race: keeps file created during remote query" [ "$(cat "$tmp/f/workspace-dotfiles/draft.txt")" = draft ]
rm "$tmp/f/workspace-dotfiles/draft.txt"

check "fork race: refuses upstream change during remote query" fork_race upstream
check "fork race: keeps upstream chosen during remote query" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse --symbolic-full-name '@{upstream}')" = refs/remotes/origin/workspace/a ]
g -C "$tmp/f/workspace-dotfiles" branch -q --set-upstream-to=origin/main main

# P1: concurrent switch to topic (distinct tree topic.txt) right before switch and right before tx
check "fork race: refuses switch to distinct-tree topic right before switch" fork_race topic-before-switch
check "fork race: restores topic with topic.txt and leaves main untouched" [ "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(head_of "$tmp/f/workspace-dotfiles") $(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/heads/main) $(cat "$tmp/f/workspace-dotfiles/topic.txt")" = "refs/heads/topic $topic_tip $fork_before from-topic" ]
check "fork race: leaves clean status after restoring topic before switch" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main

check "fork race: refuses switch to distinct-tree topic right before ref transaction" fork_race topic-before-tx
check "fork race: keeps topic with topic.txt and leaves main untouched" [ "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(head_of "$tmp/f/workspace-dotfiles") $(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/heads/main) $(cat "$tmp/f/workspace-dotfiles/topic.txt")" = "refs/heads/topic $topic_tip $fork_before from-topic" ]
check "fork race: leaves clean status after topic switch before ref transaction" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main

check "fork race: refuses switch -c newwork right before ref transaction" fork_race new-branch-before-tx
check "fork race: keeps newwork checked out and main unchanged" [ "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(head_of "$tmp/f/workspace-dotfiles") $(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/heads/main)" = "refs/heads/newwork $fork_after $fork_before" ]
check "fork race: leaves clean status on newwork" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main
g -C "$tmp/f/workspace-dotfiles" branch -q -D newwork

check "fork race: refuses switch --detach <other> right before switch" fork_race detach-before-switch
check "fork race: restores checkout detached after <other> detach race" [ -z "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref --quiet HEAD || true)" ]
check "fork race: restores exact <other> detached commit (not fetched tip)" [ "$(head_of "$tmp/f/workspace-dotfiles")" = "$base_tip" ]
check "fork race: leaves clean status after restoring <other> detached commit" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main

check "fork race: refuses switch --detach <before> right before switch" fork_race detach-same-before-switch
check "fork race: restores checkout detached after <before> detach race" [ -z "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref --quiet HEAD || true)" ]
check "fork race: restores exact <before> detached commit" [ "$(head_of "$tmp/f/workspace-dotfiles")" = "$fork_before" ]
check "fork race: leaves clean status after restoring <before> detached commit" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
g -C "$tmp/f/workspace-dotfiles" switch -q main

check "fork race: refuses rewrite when tracking ref moves" fork_race tracking-ref
check "fork race: preserves moved tracking ref and reattaches old main" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/remotes/origin/main) $(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(head_of "$tmp/f/workspace-dotfiles")" = "$base_tip refs/heads/main $fork_before" ]

check "fork race: refuses to replace concurrently updated main" fork_race local-main
check "fork race: reports ref transaction conflict" grep -q 'cannot lock ref .* but expected' "$tmp/route.err"
check "fork race: reattaches concurrent main tip" [ "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(head_of "$tmp/f/workspace-dotfiles")" = "refs/heads/main $base_tip" ]

# P1: interrupted fork-sync (SIGTERM after switch, before update-ref) stays clean, keeps subscription, and recovers
g -C "$tmp/f/workspace-dotfiles" reset -q --hard "$fork_before"
check "trowel: snapshot subscription before interrupted fork-sync" quiet alone "$bin" trowel
snippet_before=$(cat "$fork_snippet")
rm -f "$tmp/race-fired" "$tmp/switch-done"
if PATH="$tmp/forkwrap:$PATH" FORK_RACE=term-before-tx alone route boblangley/workspace-dotfiles refs/heads/main; then fail "fork interrupt: exits non-zero when killed before ref transaction"; else pass "fork interrupt: exits non-zero when killed before ref transaction"; fi
int_branch=$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref --quiet HEAD 2>/dev/null || true)
int_branch="${int_branch#refs/heads/}"
check "fork interrupt: leaves checkout on temporary fork-sync branch" [ "${int_branch#workspace-checkouts-fork-sync-}" != "$int_branch" ]
check "fork interrupt: leaves clean working tree (no staged files on old main)" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
check "fork interrupt: leaves refs/heads/main at old tip" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/heads/main)" = "$fork_before" ]
check "fork interrupt: trowel succeeds while on interrupted fork-sync branch" quiet alone "$bin" trowel
check "fork interrupt: trowel keeps subscription while on interrupted fork-sync branch" [ "$(cat "$fork_snippet")" = "$snippet_before" ]
if alone route boblangley/workspace-dotfiles refs/heads/main; then fail "fork interrupt: subsequent push fails visibly"; else pass "fork interrupt: subsequent push fails visibly"; fi
check "fork interrupt: reports exact recovery command" grep -Fq "switch main && git -C $tmp/f/workspace-dotfiles branch -D $int_branch" "$tmp/route.err"
g -C "$tmp/f/workspace-dotfiles" switch -q main
g -C "$tmp/f/workspace-dotfiles" branch -q -D "$int_branch"

# P1: stale index stat mtime on an unchanged tracked file must still succeed on fork-sync
touch -m -t 200101010000 "$tmp/f/workspace-dotfiles/.gitignore"
# Succeeds with core.logAllRefUpdates=false, empty reflogs, and tag named 'main'
rm -rf "$tmp/f/workspace-dotfiles/.git/logs"
check "fork rewrite: succeeds with logAllRefUpdates=false, tag main, and stale mtime" alone route boblangley/workspace-dotfiles refs/heads/main
check "fork rewrite: installs rewritten tip and tracked files" [ "$(cat "$tmp/f/workspace-dotfiles/ignored.txt") $(head_of "$tmp/f/workspace-dotfiles")" = "remote $fork_after" ]
check "fork rewrite: stays attached to refs/heads/main" [ "$(g -C "$tmp/f/workspace-dotfiles" symbolic-ref HEAD) $(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/heads/main)" = "refs/heads/main $fork_after" ]
check "fork rewrite: deletes temporary fork-sync branch" [ -z "$(g -C "$tmp/f/workspace-dotfiles" for-each-ref --format='%(refname)' 'refs/heads/workspace-checkouts-fork-sync-*')" ]
check "fork rewrite: preserves previous tip in local recovery ref" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse "$saved")" = "$fork_before" ]
check "fork rewrite: preserves earlier ORIG_HEAD" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse ORIG_HEAD)" = "$base_tip" ]
check "fork rewrite: preserves earlier FETCH_HEAD" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse FETCH_HEAD)" = "$dotfiles_fetch_before" ]
check "fork rewrite: leaves a clean checkout" [ -z "$(g -C "$tmp/f/workspace-dotfiles" status --porcelain)" ]
check "fork rewrite: tag named main still exists untouched" [ "$(g -C "$tmp/f/workspace-dotfiles" rev-parse refs/tags/main)" = "$base_tip" ]

# Restore non-fork config state for the remaining tests
rm -f "$WORKSPACE_CHECKOUTS_WORKSPACE_CONFIG"

# Fast-forward P0 (late ignored file at entry to git merge), P1 (pending MERGE_HEAD, stale mtime), and P3 (post-merge hook)
origin acme/ffguards
echo ignored.txt >"$tmp/seed/acme/ffguards/.gitignore"
echo v1 >"$tmp/seed/acme/ffguards/tracked.txt"
g -C "$tmp/seed/acme/ffguards" add .gitignore tracked.txt
g -C "$tmp/seed/acme/ffguards" commit -q -m base
g -C "$tmp/seed/acme/ffguards" push -q origin HEAD:main
clone acme/ffguards "$tmp/q/ffguards" main
g -C "$tmp/q/ffguards" checkout -q -b other-branch
echo side >"$tmp/q/ffguards/side.txt"
g -C "$tmp/q/ffguards" add side.txt
g -C "$tmp/q/ffguards" commit -q -m side
g -C "$tmp/q/ffguards" checkout -q main
echo v2 >"$tmp/seed/acme/ffguards/tracked.txt"
echo upstream >"$tmp/seed/acme/ffguards/ignored.txt"
g -C "$tmp/seed/acme/ffguards" add -f tracked.txt ignored.txt
g -C "$tmp/seed/acme/ffguards" commit -q -m "modify tracked and track ignored"
g -C "$tmp/seed/acme/ffguards" push -q origin HEAD:main
ffg_before=$(head_of "$tmp/q/ffguards")
register "$tmp/q/ffguards"

# Pending clean-status merge on fast-forward
g -C "$tmp/q/ffguards" merge -q --no-commit --no-ff -s ours refs/heads/other-branch
check "route: clean-status pending merge has empty porcelain status" [ -z "$(g -C "$tmp/q/ffguards" status --porcelain)" ]
if alone route acme/ffguards refs/heads/main; then fail "route: refuses fast-forward during clean-status pending merge"; else pass "route: refuses fast-forward during clean-status pending merge"; fi
check "route: keeps HEAD during pending merge" [ "$(head_of "$tmp/q/ffguards")" = "$ffg_before" ]
check "route: keeps MERGE_HEAD during pending merge" test -e "$tmp/q/ffguards/.git/MERGE_HEAD"
g -C "$tmp/q/ffguards" merge --abort

# P0: ignored file created at entry to git merge (after preflight) must not be overwritten
mkdir -p "$tmp/ffwrap"
cat >"$tmp/ffwrap/git" <<EOF
#!/bin/sh
if [ "\$2" = "$tmp/q/ffguards" ] && [ "\$3" = merge ]; then
    echo local >"$tmp/q/ffguards/ignored.txt"
fi
exec "$realgit" "\$@"
EOF
chmod +x "$tmp/ffwrap/git"
if PATH="$tmp/ffwrap:$PATH" alone route acme/ffguards refs/heads/main; then fail "route: refuses ignored file created at entry to git merge"; else pass "route: refuses ignored file created at entry to git merge"; fi
check "route: preserves late ignored file bytes and HEAD on fast-forward" [ "$(cat "$tmp/q/ffguards/ignored.txt") $(head_of "$tmp/q/ffguards")" = "local $ffg_before" ]
rm "$tmp/q/ffguards/ignored.txt"

# P1: stale index stat mtime on an unchanged tracked file + P3: post-merge hook still runs on fast-forward
touch -m -t 200101010000 "$tmp/q/ffguards/tracked.txt"
printf '#!/bin/sh\necho ran >"%s"\n' "$tmp/post-merge-ran" >"$tmp/q/ffguards/.git/hooks/post-merge"
chmod +x "$tmp/q/ffguards/.git/hooks/post-merge"
check "route: fast-forwards cleanly with stale index stat mtime" alone route acme/ffguards refs/heads/main
check "route: updated tracked file and ran post-merge hook" [ "$(cat "$tmp/q/ffguards/tracked.txt") $(cat "$tmp/post-merge-ran" 2>/dev/null || true)" = "v2 ran" ]

# A branch switch while fetching or between discovery and routing must not fast-forward the wrong branch
origin acme/race
clone acme/race "$tmp/q/race" main
g -C "$tmp/q/race" checkout -q -b topic --track origin/workspace/a
echo topic-only >"$tmp/q/race/topic.txt"
g -C "$tmp/q/race" add topic.txt
g -C "$tmp/q/race" commit -q -m "topic commit"
g -C "$tmp/q/race" checkout -q main
advance acme/race main
advance acme/race workspace/a
race_main="$(g -C "$tmp/q/race" rev-parse main)"
race_topic="$(g -C "$tmp/q/race" rev-parse topic)"
mkdir -p "$tmp/gitwrap"
cat >"$tmp/gitwrap/git" <<EOF
#!/bin/sh
if [ "\$2" = "$tmp/q/race" ]; then
    case "\$3:\${FF_RACE:-}" in
        merge:switch-before-ff)
            "$realgit" -C "$tmp/q/race" switch -q topic || exit \$? ;;
        merge:switch-same-before-ff)
            "$realgit" -C "$tmp/q/race" switch -q same-tip || exit \$? ;;
    esac
fi
"$realgit" "\$@"
rc=\$?
if [ "\$2" = "$tmp/q/race" ] && [ "\$3:\${FF_RACE:-}" = "remote:switch-after-discover" ] && [ ! -e "$tmp/disc-fired" ]; then
    touch "$tmp/disc-fired"
    "$realgit" -C "$tmp/q/race" switch -q twin
fi
# After a fetch in the checkout named in switch-when, switch the one in switch-what
case " \$* " in *" fetch "*) [ -z "\${FF_RACE:-}" ] && [ "\$2" != "\$(cat "$tmp/switch-when")" ] || [ -n "\${FF_RACE:-}" ] || "$realgit" -C "\$(cat "$tmp/switch-what")" checkout -q "\$(cat "$tmp/switch-to")" ;; esac
exit \$rc
EOF
chmod +x "$tmp/gitwrap/git"
register "$tmp/q/race"
# P1: switching from main to twin (same upstream & commit) between discovery and routing must be refused
g -C "$tmp/q/race" checkout -q -b twin --track origin/main
g -C "$tmp/q/race" reset -q --hard "$race_main"
g -C "$tmp/q/race" checkout -q main
rm -f "$tmp/disc-fired"
if PATH="$tmp/gitwrap:$PATH" FF_RACE=switch-after-discover alone route acme/race refs/heads/main; then fail "route: exits 1 when switched to twin between discovery and routing"; else pass "route: exits 1 when switched to twin between discovery and routing"; fi
check "route: reports branch changed since matched for twin" grep -q "race changed branch since it was matched" "$tmp/route.err"
check "route: leaves both twin and main at old commit" [ "$(g -C "$tmp/q/race" symbolic-ref HEAD) $(g -C "$tmp/q/race" rev-parse twin) $(g -C "$tmp/q/race" rev-parse main)" = "refs/heads/twin $race_main $race_main" ]
g -C "$tmp/q/race" checkout -q main

# Issue #4 fast-forward races: switching right before git merge --ff-only
if PATH="$tmp/gitwrap:$PATH" FF_RACE=switch-before-ff alone route acme/race refs/heads/main; then fail "route: exits 1 when switched to diverged topic right before fast-forward"; else pass "route: exits 1 when switched to diverged topic right before fast-forward"; fi
check "route: leaves diverged topic with topic.txt and main unchanged" [ "$(g -C "$tmp/q/race" symbolic-ref HEAD) $(g -C "$tmp/q/race" rev-parse topic) $(g -C "$tmp/q/race" rev-parse main) $(cat "$tmp/q/race/topic.txt")" = "refs/heads/topic $race_topic $race_main topic-only" ]
check "route: leaves clean status on diverged topic" [ -z "$(g -C "$tmp/q/race" status --porcelain)" ]
g -C "$tmp/q/race" checkout -q main
g -C "$tmp/q/race" branch -q same-tip "$race_main"
if PATH="$tmp/gitwrap:$PATH" FF_RACE=switch-same-before-ff alone route acme/race refs/heads/main; then fail "route: exits 1 when switched to same-tip branch right before fast-forward"; else pass "route: exits 1 when switched to same-tip branch right before fast-forward"; fi
check "route: reports branch change during fast-forward" grep -q "changed branch during fast-forward" "$tmp/route.err"
check "route: leaves main unchanged and records ORIG_HEAD when same-tip races fast-forward" [ "$(g -C "$tmp/q/race" rev-parse refs/heads/main) $(g -C "$tmp/q/race" rev-parse ORIG_HEAD)" = "$race_main $race_main" ]
g -C "$tmp/q/race" checkout -q main
g -C "$tmp/q/race" branch -q -D same-tip
g -C "$tmp/q/race" reset -q --hard "$race_main"
echo "$tmp/q/race" >"$tmp/switch-when"
echo "$tmp/q/race" >"$tmp/switch-what"
echo topic >"$tmp/switch-to"
if PATH="$tmp/gitwrap:$PATH" alone route acme/race refs/heads/main; then fail "route: exits 1 when the branch changes while fetching"; else pass "route: exits 1 when the branch changes while fetching"; fi
check "route: says the branch changed" grep -q "race changed branch while fetching" "$tmp/route.err"
check "route: leaves the branch switched to" [ "$(g -C "$tmp/q/race" rev-parse topic)" = "$race_topic" ]
check "route: leaves the matched branch" [ "$(g -C "$tmp/q/race" rev-parse main)" = "$race_main" ]
# The same, to a second branch that tracks the same remote branch
g -C "$tmp/q/race" checkout -q main
echo twin >"$tmp/switch-to"
if PATH="$tmp/gitwrap:$PATH" alone route acme/race refs/heads/main; then fail "route: exits 1 when switched to a branch tracking the same remote branch"; else pass "route: exits 1 when switched to a branch tracking the same remote branch"; fi
check "route: leaves that branch" [ "$(g -C "$tmp/q/race" rev-parse twin)" = "$race_main" ]
# A checkout that switches branch while an earlier one is fetching
g -C "$tmp/q/race" checkout -q main
clone acme/race "$tmp/q/race0" main
register "$tmp/q/race0" "$tmp/q/race"
echo "$tmp/q/race0" >"$tmp/switch-when"
echo topic >"$tmp/switch-to"
if PATH="$tmp/gitwrap:$PATH" alone route acme/race refs/heads/main; then fail "route: exits 1 when a later checkout switches branch first"; else pass "route: exits 1 when a later checkout switches branch first"; fi
check "route: says it changed branch since it was matched" grep -q "q/race changed branch since it was matched" "$tmp/route.err"
check "route: leaves the later checkout's branch" [ "$(g -C "$tmp/q/race" rev-parse topic)" = "$race_topic" ]

# With merge.autostash set, a local change made while fetching must not be stashed,
# leaving the branch moved and the change in conflict
origin acme/stash
echo one >"$tmp/seed/acme/stash/f.txt"
g -C "$tmp/seed/acme/stash" add f.txt
g -C "$tmp/seed/acme/stash" commit -q -m f
g -C "$tmp/seed/acme/stash" push -q origin HEAD:main
clone acme/stash "$tmp/q/stash" main
g -C "$tmp/q/stash" config merge.autostash true
echo remote >"$tmp/seed/acme/stash/f.txt"
g -C "$tmp/seed/acme/stash" commit -q -am "change f"
g -C "$tmp/seed/acme/stash" push -q origin HEAD:main
stash_before="$(head_of "$tmp/q/stash")"
mkdir -p "$tmp/editwrap"
cat >"$tmp/editwrap/git" <<EOF
#!/bin/sh
"$realgit" "\$@"
rc=\$?
case " \$* " in *" fetch "*) echo local >"$tmp/q/stash/f.txt" ;; esac
exit \$rc
EOF
chmod +x "$tmp/editwrap/git"
register "$tmp/q/stash"
if PATH="$tmp/editwrap:$PATH" alone route acme/stash refs/heads/main; then fail "route: exits 1 rather than autostash a change made while fetching"; else pass "route: exits 1 rather than autostash a change made while fetching"; fi
check "route: leaves HEAD rather than autostash" [ "$(head_of "$tmp/q/stash")" = "$stash_before" ]
check "route: keeps the change made while fetching" [ "$(cat "$tmp/q/stash/f.txt")" = local ]
check "route: leaves no stash" [ -z "$(g -C "$tmp/q/stash" stash list)" ]

# A registered path with a space in it
origin acme/spaced
clone acme/spaced "$tmp/sp ace/main" main
register "$tmp/sp ace/*"
check "list: a path with a space is registered" grep -Fq "$tmp/sp ace/main	acme/spaced" <<<"$(alone "$bin" list 2>/dev/null)"
advance acme/spaced main
check "route: fast-forwards a path with a space" alone route acme/spaced refs/heads/main
check "route: the spaced checkout is at the tip" [ "$(head_of "$tmp/sp ace/main")" = "$(tip_of acme/spaced main)" ]

# --- trowel
check "trowel: writes the snippet" quiet "$bin" trowel
snippet="$tmp/trowel/conf.d/50-workspace-checkouts.yml"
check "trowel: one subject per repository" [ "$(grep -c 'subject: github\.' "$snippet")" = 3 ]
for r in acme.workflows acme.tools acme.other; do
    check "trowel: subscribes to $r pushes" grep -q "subject: github.$r.push.none" "$snippet"
done
check "trowel: names relays by workspace and repository" grep -Eq "name: test-checkouts-acme-workflows-[0-9a-f]{8}$" "$snippet"
check "trowel: the snippet is YAML with three subjects" quiet yq -e '.subjects | length == 3' "$snippet"
check "trowel: enqueues workspace-update-checkouts" grep -q "sub-dags/workspace-update-checkouts.yml" "$snippet"
printf '#!/bin/sh\necho "bad config" >&2\nexit 1\n' >"$tmp/stubs/trowel"
echo "checkouts: [$tmp/w/main]" >"$tmp/checkouts.yml"
before="$(cat "$snippet")"
if "$bin" trowel 2>"$tmp/trowel.err"; then fail "trowel: exits 1 when the result does not validate"; else pass "trowel: exits 1 when the result does not validate"; fi
check "trowel: keeps the live snippet when the result does not validate" [ "$(cat "$snippet")" = "$before" ]
printf '#!/bin/sh\nexit 0\n' >"$tmp/stubs/trowel"
WORKSPACE_CHECKOUTS_BUILTIN="" WORKSPACE_CHECKOUTS="$tmp/none.yml" "$bin" trowel >/dev/null
check "trowel: removes the snippet when nothing is registered" [ ! -e "$snippet" ]

# A registry that cannot be read keeps the live snippet and fails
echo "checkouts: [$tmp/w/main]" >"$tmp/checkouts.yml"
check "trowel: writes the snippet again" quiet "$bin" trowel
before="$(cat "$snippet")"
echo "checkouts: [" >"$tmp/checkouts.yml"
if "$bin" trowel >/dev/null 2>&1; then fail "trowel: exits 1 for a malformed registry"; else pass "trowel: exits 1 for a malformed registry"; fi
check "trowel: keeps the live snippet for a malformed registry" [ "$(cat "$snippet")" = "$before" ]
if "$bin" list >/dev/null 2>&1; then fail "list: exits 1 for a malformed registry"; else pass "list: exits 1 for a malformed registry"; fi
if route acme/workflows refs/heads/main; then fail "route: exits 1 for a malformed registry"; else pass "route: exits 1 for a malformed registry"; fi

# A registry of the wrong shape is invalid too, not empty
echo "checkouts: [$tmp/w/main]" >"$tmp/checkouts.yml"
check "trowel: writes the snippet before the shape checks" quiet "$bin" trowel
before="$(cat "$snippet")"
for bad in "checkouts: $tmp/w/main" "checkouts: {a: $tmp/w/main}" "checkouts: [1]" "checkouts: false" "checkouts: 0" "[$tmp/w/main]"; do
    echo "$bad" >"$tmp/checkouts.yml"
    if "$bin" trowel >/dev/null 2>&1; then fail "trowel: exits 1 for '$bad'"; else pass "trowel: exits 1 for '$bad'"; fi
    check "trowel: keeps the live snippet for '$bad'" [ "$(cat "$snippet")" = "$before" ]
done

# Repositories whose names read the same once made safe still get distinct relays
origin acme/foo-bar
origin acme/foo_bar
clone acme/foo-bar "$tmp/r/dash" main
clone acme/foo_bar "$tmp/r/underscore" main
register "$tmp/r/dash" "$tmp/r/underscore"
names="$(alone "$bin" trowel --dry-run 2>/dev/null | yq -r '.subjects[].name')"
check "trowel: two relays for foo-bar and foo_bar" [ "$(sort -u <<<"$names" | grep -c .)" = 2 ]

# Use the subject published by the homelab webhook relay for a dotted repository.
origin acme/tool.wyrd.js
clone acme/tool.wyrd.js "$tmp/r/dotted" main
register "$tmp/r/dotted" "$tmp/r/dash"
check "trowel: writes the snippet for a dotted repository" quiet alone "$bin" trowel
dotted_subject=github.acme.tool_dot_wyrd_dot_js.push.none
check "trowel: subscribes to the encoded subject" grep -Fxq "    subject: $dotted_subject" "$snippet"
check "trowel: preserves the other subscription" grep -Fxq '    subject: github.acme.foo-bar.push.none' "$snippet"

# A repository with literal _dot_ shares the subject but remains separate in route.
origin acme/tool_dot_wyrd_dot_js
clone acme/tool_dot_wyrd_dot_js "$tmp/r/literal" main
before="$(cat "$snippet")"
register "$tmp/r/dotted" "$tmp/r/dash" "$tmp/r/literal"
check "trowel: accepts repositories that encode to the same subject" quiet alone "$bin" trowel
check "trowel: both repositories use the same durable subscription" [ "$(cat "$snippet")" = "$before" ]
literal_before="$(head_of "$tmp/r/literal")"
advance acme/tool.wyrd.js main
advance acme/tool_dot_wyrd_dot_js main
check "route: a dotted repository push succeeds" alone route acme/tool.wyrd.js refs/heads/main
check "route: updates the dotted checkout" [ "$(head_of "$tmp/r/dotted")" = "$(tip_of acme/tool.wyrd.js main)" ]
check "route: leaves the checkout with literal _dot_ alone" [ "$(head_of "$tmp/r/literal")" = "$literal_before" ]

# Encoding can grow the subject without exceeding JetStream's durable name limit.
long_repo="$(printf 'a.%.0s' {1..49})ab"
origin "acme/$long_repo"
clone "acme/$long_repo" "$tmp/r/long" main
register "$tmp/r/long"
check "trowel: writes the snippet for a long dotted repository" quiet alone "$bin" trowel
relay_name="$(yq -r '.subjects[0].name' "$snippet")"
durable_name="relay-$relay_name-dagu"
check "trowel: the durable name fits JetStream's limit" [ "${#durable_name}" -le 256 ]

# --- the DAG, run for real with workspace-checkouts stubbed to record its calls
home="$tmp/dagu"
mkdir -p "$tmp/dagstubs"
cat >"$tmp/dagstubs/workspace-checkouts" <<EOF
#!/bin/sh
echo "\$1" >>"$tmp/calls"
[ "\$1" != route ] || [ ! -e "$tmp/route-fails" ] || exit 1
EOF
chmod +x "$tmp/dagstubs/workspace-checkouts"
# dag EXPECTED_CALLS RESULT PARAM...: the run ends in RESULT after calling the stub with EXPECTED_CALLS
dag() {
    local want="$1" result="$2" out calls
    shift 2
    rm -f "$tmp/calls"
    out="$(PATH="$tmp/dagstubs:$PATH" dagu start --dagu-home "$home" "$root/sub-dags/workspace-update-checkouts.yml" -- "$@" 2>&1)" || true
    calls="$(paste -sd' ' "$tmp/calls" 2>/dev/null || true)"
    if [ "$calls" = "$want" ] && grep -Fq "Result: $result" <<<"$out"; then
        pass "dag $*: calls '$want', $result"
    else
        fail "dag $*: expected calls '$want' and $result, got '$calls'"
        echo "$out" >&2
    fi
}
dag "route trowel" Succeeded REPO=acme/tools REF=refs/heads/main
dag "trowel" Succeeded REPO=acme/tools REF=refs/tags/1.0.0
dag "trowel" Succeeded
# Dagu does not pass the test's environment to the step, so a file says route fails
touch "$tmp/route-fails"
dag "route trowel" Failed REPO=acme/tools REF=refs/heads/main

if [ "$failures" -ne 0 ] || [ "$checks" -lt 180 ]; then
    echo "FAILED: $failures of $checks checks" >&2
    exit 1
fi
echo "PASSED: $checks checks"
