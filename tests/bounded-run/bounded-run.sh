#!/usr/bin/env bash
# Exercises bin/bounded-run against its contract (see the script's docstring), one case for
# each ordering of: the command exits, a descendant exits, the deadline, SIGTERM/INT/HUP to
# bounded-run, SIGKILL to bounded-run, and the caller's stdout. Fixtures write their pids,
# so every case also checks what is left running. The orderings that need a signal at an
# exact point are in orderings.py, which this runs too.
# Usage: tests/bounded-run/bounded-run.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/tests/bounded-run"
scratch="$(mktemp -d)"
trap '[ -n "${KEEP_SCRATCH:-}" ] || rm -rf "$scratch"' EXIT
export PATH="$root/bin:$PATH"
# SLACK covers starting Python and bash on a busy host (a load average of 60 needed more
# than 0.25 s); SECONDS is long enough that a fixture writes before it runs out
CLEANUP=0.3 SLACK=0.5

failures=0 checks=0
check() { # check DESCRIPTION COMMAND...
    local what=$1; shift
    checks=$((checks + 1))
    if "$@" >/dev/null 2>&1; then echo "ok   $case_name: $what"; else echo "FAIL $case_name: $what" >&2; failures=$((failures + 1)); fi
}
new_case() { case_name=$1; state="$scratch/$1"; mkdir -p "$state"; }
is() { [ "$1" = "$2" ]; }
under() { awk -v t="$1" -v max="$2" 'BEGIN { exit !(t < max) }'; }
over() { awk -v t="$1" -v min="$2" 'BEGIN { exit !(t >= min) }'; }
gone() { sleep 0.05; ! kill -0 "$(cat "$1")" 2>/dev/null; }
alive() { kill -0 "$(cat "$1")" 2>/dev/null; }
# run SECONDS CMD...: bounded-run, leaving status in rc, stdout in out, stderr in err, time in t
run() {
    local start=$EPOCHREALTIME
    rc=0
    out=$(bounded-run "$@" 2>"$state/err") || rc=$?
    t=$(awk -v a="$start" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.2f", b - a }')
    err=$(cat "$state/err")
}
limit() { awk -v s="$1" -v c="$CLEANUP" -v k="$SLACK" 'BEGIN { print s + c + k }'; }  # the latest return
fixture() { # fixture NAME BODY: an executable script in the case's directory
    printf '#!/usr/bin/env bash\n%s\n' "$2" >"$state/$1"
    chmod +x "$state/$1"
}

# --- the command finishes in time ---------------------------------------------------

new_case done
run 5 bash -c 'echo out; echo err >&2; exit 3'
check "its status" is "$rc" 3
check "its stdout" is "$out" out
check "its stderr" is "$err" err
run 5 bash -c 'kill -TERM $$'
check "a command ended by signal 15 gives 143" is "$rc" 143

new_case delayed
# The command writes part of its answer and exits; a child writes the rest 0.3 s later
fixture cmd 'printf "{\"thread\": "; (sleep 0.3; printf "{\"status\": \"completed\"}}\n") &'
run 3 "$state/cmd"
check "output a child finishes after the command exits is kept (${t}s)" is "$out" '{"thread": {"status": "completed"}}'
check "and the read succeeds" is "$rc" 0
check "once the output ends, well before SECONDS" under "$t" 1.5

new_case closes-output
run 2 bash -c 'exec >&- 2>&-; sleep 0.3; exit 4'
check "a command that closes its output is waited for, and its status kept" is "$rc" 4
check "until it exits (${t}s)" over "$t" 0.3

new_case leaves-a-child
# A child that no longer holds the output, still running when the command is done
fixture cmd 'sleep 5 >/dev/null 2>&1 & echo $! >"$1"; echo done'
run 2 "$state/cmd" "$state/child.pid"
check "a command done in time is done, though a child that dropped the output runs on" is "$rc" 0
check "at once (${t}s)" under "$t" 0.5
check "and that child is left alone, as without bounded-run" alive "$state/child.pid"
kill "$(cat "$state/child.pid")"

# --- the deadline ---------------------------------------------------------------------

new_case never-ends
fixture cmd 'echo $$ >"$1"; echo partial; exec sleep 10'
run 1.5 "$state/cmd" "$state/cmd.pid"
check "a command that outlives SECONDS gives 124" is "$rc" 124
check "with what it wrote so far" is "$out" partial
check "by SECONDS + CLEANUP (${t}s)" under "$t" "$(limit 1.5)"
check "and is gone" gone "$state/cmd.pid"

new_case ignores-term
fixture cmd 'trap "" TERM; echo $$ >"$1"; sleep 10'
run 0.5 "$state/cmd" "$state/cmd.pid"
check "a command that ignores SIGTERM gives 124" is "$rc" 124
check "by SECONDS + CLEANUP (${t}s)" under "$t" "$(limit 0.5)"
check "and is gone" gone "$state/cmd.pid"

new_case idle-holder
# The command answers and exits; a child holds the output open and writes nothing
fixture cmd 'sleep 10 & echo $! >"$1"; echo "{}"'
run 1.5 "$state/cmd" "$state/holder.pid"
check "an idle child holding the output costs the deadline: 124" is "$rc" 124
check "no more (${t}s)" under "$t" "$(limit 1.5)"
check "with the command's output" is "$out" "{}"
check "and the child is gone" gone "$state/holder.pid"

new_case own-session
# The command itself starts a session of its own, so no group kill would find it
fixture cmd 'exec setsid bash -c "echo \$\$ >\"\$1\"; sleep 10" _ "$1"'
run 0.5 "$state/cmd" "$state/cmd.pid"
check "a command in a session of its own gives 124" is "$rc" 124
check "by SECONDS + CLEANUP, not when it ends (${t}s)" under "$t" "$(limit 0.5)"
check "and is gone" gone "$state/cmd.pid"

new_case own-session-holder
fixture cmd 'setsid bash -c "echo \$\$ >\"\$1\"; sleep 10" _ "$1" & echo started'
run 0.5 "$state/cmd" "$state/holder.pid"
check "a descendant in a session of its own holding the output: 124" is "$rc" 124
check "by SECONDS + CLEANUP (${t}s)" under "$t" "$(limit 0.5)"
check "and it is gone" gone "$state/holder.pid"

# --- the caller's stdout --------------------------------------------------------------

new_case closed-stdout
read -r rc t < <(python3 -I "$here/caller.py" closed bounded-run 5 printf 12345678)
check "a closed stdout gives 141 for 8 bytes" is "$rc" 141
read -r rc t < <(python3 -I "$here/caller.py" closed bounded-run 5 head -c 1048576 /dev/zero)
check "and for 1 MiB" is "$rc" 141

new_case stalled-stdout
read -r rc t < <(python3 -I "$here/caller.py" stalled bounded-run 0.5 head -c 1048576 /dev/zero)
check "output a caller does not read gives 124" is "$rc" 124
check "by SECONDS + CLEANUP (${t}s)" under "$t" "$(limit 0.5)"

# --- cancellation ---------------------------------------------------------------------

for sig in TERM INT HUP; do
    new_case "cancel-$sig"
    # A command with a descendant in the caller's group and one in a session of its own
    fixture cmd 'sleep 10 & echo $! >"$1"; setsid sleep 10 & echo $! >"$2"; echo $$ >"$3"; exec sleep 10'
    setsid bounded-run 5 "$state/cmd" "$state/kid.pid" "$state/away.pid" "$state/cmd.pid" >/dev/null 2>&1 &
    pid=$!
    for _ in $(seq 50); do [ -s "$state/cmd.pid" ] && break; sleep 0.05; done
    start=$EPOCHREALTIME
    kill "-$sig" "$pid"  # to bounded-run alone, not its group
    rc=0; wait "$pid" 2>/dev/null || rc=$?
    t=$(awk -v a="$start" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.2f", b - a }')
    check "SIG$sig ends bounded-run by that signal" is "$rc" "$((128 + $(kill -l "$sig")))"
    check "at once (${t}s)" under "$t" 0.5
    check "and the command is gone" gone "$state/cmd.pid"
    check "and its child" gone "$state/kid.pid"
    check "and its descendant in a session of its own" gone "$state/away.pid"
done

new_case cancel-during-delivery
read -r rc t < <(python3 -I "$here/caller.py" stalled-term bounded-run 5 head -c 1048576 /dev/zero)
check "SIGTERM while output waits on a caller ends bounded-run by it" is "$rc" -15
check "at once (${t}s)" under "$t" 0.6

# SIGKILL to bounded-run: it can do nothing. Its documented limits, checked as such
new_case killed-alone
fixture cmd 'echo $$ >"$1"; exec sleep 10'
setsid bounded-run 5 "$state/cmd" "$state/cmd.pid" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 50); do [ -s "$state/cmd.pid" ] && break; sleep 0.05; done
kill -KILL "$pid"; wait "$pid" 2>/dev/null || true
check "SIGKILL to bounded-run alone leaves the command running (a limit, as without it)" alive "$state/cmd.pid"
kill -KILL "$(cat "$state/cmd.pid")"

new_case killed-with-group
# The descendant writes its pid once it is in its own session, so the kill cannot beat that
fixture cmd 'setsid bash -c "echo \$\$ >\"\$1\"; exec sleep 10" _ "$2" & echo $$ >"$1"; exec sleep 10'
setsid bounded-run 5 "$state/cmd" "$state/cmd.pid" "$state/away.pid" >/dev/null 2>&1 &
pid=$!
for _ in $(seq 50); do [ -s "$state/cmd.pid" ] && [ -s "$state/away.pid" ] && break; sleep 0.05; done
kill -KILL -- "-$pid"; wait "$pid" 2>/dev/null || true
check "SIGKILL to the caller's group, as Dagu ends a step, ends the command with it" gone "$state/cmd.pid"
check "but not a descendant in a session of its own (a limit, as without bounded-run)" alive "$state/away.pid"
kill -KILL "$(cat "$state/away.pid")"

# --- the start ------------------------------------------------------------------------

new_case start
run 5 /nonexistent/command
check "a command that cannot start gives 127" is "$rc" 127
run x true
check "a bad SECONDS is a usage error" is "$rc" 2
run 5
check "and so is no command" is "$rc" 2

new_case orderings
check "the in-process orderings pass (orderings.py)" python3 -I "$here/orderings.py"

echo "$checks checks, $failures failed"
[ "$failures" -eq 0 ]
