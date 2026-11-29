#!/usr/bin/env bash
# Runs workspace-update-workflows' pull-main script in a temporary clone, to check it
# fast-forwards a clean main and never overwrites local work: an ignored file that the
# incoming commit starts to track, or an untracked file hidden by
# status.showUntrackedFiles, or a change merge.autostash would stash. Usage: tests/workspace-update/pull-main.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
yq -r '.steps[] | select(.name == "pull-main") | .script' "$root/sub-dags/workspace-update-workflows.yml" >"$tmp/pull-main.sh"

failures=0
checks=0
check() { local name="$1"; shift; checks=$((checks + 1)); if "$@"; then echo "ok   $name"; else failures=$((failures + 1)); echo "FAIL $name" >&2; fi; }
g() { git -c user.name=test -c user.email=test@example.com -c init.defaultBranch=main "$@"; }
pull() { (cd "$tmp/clone" && bash "$tmp/pull-main.sh") >/dev/null 2>&1; }

g init -q --bare "$tmp/origin.git"
g clone -q "$tmp/origin.git" "$tmp/seed" 2>/dev/null
echo ignored.txt >"$tmp/seed/.gitignore"
g -C "$tmp/seed" add .gitignore
g -C "$tmp/seed" commit -q -m one
g -C "$tmp/seed" push -q origin HEAD:main
g clone -q -b main "$tmp/origin.git" "$tmp/clone"

g -C "$tmp/seed" commit -q --allow-empty -m two
g -C "$tmp/seed" push -q origin HEAD:main
check "fast-forwards a clean main" pull
check "main is at the tip" [ "$(g -C "$tmp/clone" rev-parse HEAD)" = "$(g -C "$tmp/origin.git" rev-parse main)" ]

echo local >"$tmp/clone/ignored.txt"
echo remote >"$tmp/seed/ignored.txt"
g -C "$tmp/seed" add -f ignored.txt
g -C "$tmp/seed" commit -q -m "track ignored.txt"
g -C "$tmp/seed" push -q origin HEAD:main
before="$(g -C "$tmp/clone" rev-parse HEAD)"
if pull; then check "fails rather than overwrite an ignored file" false; else check "fails rather than overwrite an ignored file" true; fi
check "keeps the ignored file's contents" [ "$(cat "$tmp/clone/ignored.txt")" = local ]
check "leaves HEAD" [ "$(g -C "$tmp/clone" rev-parse HEAD)" = "$before" ]
rm "$tmp/clone/ignored.txt"

g -C "$tmp/clone" config status.showUntrackedFiles no
echo draft >"$tmp/clone/draft.txt"
if pull; then check "fails for an untracked file that status.showUntrackedFiles hides" false; else check "fails for an untracked file that status.showUntrackedFiles hides" true; fi
check "leaves HEAD for the untracked file" [ "$(g -C "$tmp/clone" rev-parse HEAD)" = "$before" ]

g -C "$tmp/clone" config --unset status.showUntrackedFiles
rm "$tmp/clone/draft.txt"
# With merge.autostash set, a change made while fetching must not be stashed,
# leaving main moved and the change in conflict
echo one >"$tmp/seed/f.txt"
g -C "$tmp/seed" add f.txt
g -C "$tmp/seed" commit -q -m f
g -C "$tmp/seed" push -q origin HEAD:main
g -C "$tmp/clone" fetch -q origin
g -C "$tmp/clone" reset -q --hard origin/main
g -C "$tmp/clone" config merge.autostash true
echo remote >"$tmp/seed/f.txt"
g -C "$tmp/seed" commit -q -am "change f"
g -C "$tmp/seed" push -q origin HEAD:main
before="$(g -C "$tmp/clone" rev-parse HEAD)"
mkdir -p "$tmp/editwrap"
# The git binary itself: a shim on PATH may run the first git on PATH, this wrapper
cat >"$tmp/editwrap/git" <<EOF
#!/bin/sh
"$(git --exec-path)/git" "\$@"
rc=\$?
case " \$* " in *" fetch "*) echo local >"$tmp/clone/f.txt" ;; esac
exit \$rc
EOF
chmod +x "$tmp/editwrap/git"
if PATH="$tmp/editwrap:$PATH" pull; then check "fails rather than autostash a change made while fetching" false; else check "fails rather than autostash a change made while fetching" true; fi
check "leaves HEAD rather than autostash" [ "$(g -C "$tmp/clone" rev-parse HEAD)" = "$before" ]
check "keeps the change made while fetching" [ "$(cat "$tmp/clone/f.txt")" = local ]

if [ "$failures" -ne 0 ] || [ "$checks" -ne 10 ]; then
    echo "FAILED: $failures of $checks checks" >&2
    exit 1
fi
echo "PASSED: $checks checks"
