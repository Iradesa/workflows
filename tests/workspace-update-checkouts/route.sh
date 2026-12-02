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

g() { git -c user.name=test -c user.email=test@example.com -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }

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

# A branch switch while fetching must not fast-forward the branch switched to
origin acme/race
clone acme/race "$tmp/q/race" main
g -C "$tmp/q/race" checkout -q -b topic --track origin/workspace/a
g -C "$tmp/q/race" checkout -q main
advance acme/race main
advance acme/race workspace/a
race_main="$(g -C "$tmp/q/race" rev-parse main)"
race_topic="$(g -C "$tmp/q/race" rev-parse topic)"
mkdir -p "$tmp/gitwrap"
# The git binary itself, not a git on PATH: a shim there may run the first git on
# PATH, which would be this wrapper again
realgit="$(git --exec-path)/git"
cat >"$tmp/gitwrap/git" <<EOF
#!/bin/sh
"$realgit" "\$@"
rc=\$?
# After a fetch in the checkout named in switch-when, switch the one in switch-what
case " \$* " in *" fetch "*) [ "\$2" != "\$(cat "$tmp/switch-when")" ] || "$realgit" -C "\$(cat "$tmp/switch-what")" checkout -q "\$(cat "$tmp/switch-to")" ;; esac
exit \$rc
EOF
chmod +x "$tmp/gitwrap/git"
register "$tmp/q/race"
echo "$tmp/q/race" >"$tmp/switch-when"
echo "$tmp/q/race" >"$tmp/switch-what"
echo topic >"$tmp/switch-to"
if PATH="$tmp/gitwrap:$PATH" alone route acme/race refs/heads/main; then fail "route: exits 1 when the branch changes while fetching"; else pass "route: exits 1 when the branch changes while fetching"; fi
check "route: says the branch changed" grep -q "race changed branch while fetching" "$tmp/route.err"
check "route: leaves the branch switched to" [ "$(g -C "$tmp/q/race" rev-parse topic)" = "$race_topic" ]
check "route: leaves the matched branch" [ "$(g -C "$tmp/q/race" rev-parse main)" = "$race_main" ]
# The same, to a second branch that tracks the same remote branch
g -C "$tmp/q/race" checkout -q -b twin --track origin/main
g -C "$tmp/q/race" reset -q --hard "$race_main"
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

if [ "$failures" -ne 0 ] || [ "$checks" -lt 50 ]; then
    echo "FAILED: $failures of $checks checks" >&2
    exit 1
fi
echo "PASSED: $checks checks"
