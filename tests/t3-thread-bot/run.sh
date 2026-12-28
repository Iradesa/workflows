#!/usr/bin/env bash
# Exercises bin/t3-thread-bot with bao, kynes and git stubbed.
set -uo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
failures=0
mkdir "$tmp/bin"
printf 'harnesses:\n  antigravity: agent[bot]  # ANTIGRAVITY_AGENT\napps:\n  agent[bot]:\n    app_id: 1\n' >"$tmp/apps.yml"
mkdir -p "$tmp/home/.config/git/operators"; touch "$tmp/home/.config/git/operators/signer"
mkdir "$tmp/env"; printf %s https://kynes.example >"$tmp/env/KYNES_SERVICE_URL"
cat >"$tmp/bin/bao" <<'STUB'
#!/bin/sh
[ "$*" = "kv get -field=token kv/workspace/kynes/$STORED/a-workflow" ] && [ -n "${TOKEN-root}" ] && echo "${TOKEN-root}"
STUB
cat >"$tmp/bin/kynes" <<'STUB'
#!/bin/sh
echo "kynes $KYNES_TOKEN $*" >>"$LOG"
[ "$KYNES_SERVICE_URL" = https://kynes.example ] || exit 3
case "$*" in
  "verify --no-offline --json")
    [ "$KYNES_TOKEN" = root ] || exit 1
    echo "{\"operator\":\"${SIGNER:-signer}\",\"grants\":[{\"name\":\"commit-as-bot\",\"value\":\"$GRANT\",\"delegable\":${DELEGABLE:-true}}]}" ;;
  "attenuate --no-offline --to t3-thread:thread:a:1 --keep commit-as-bot=$GRANT --ttl 30d")
    [ "$KYNES_TOKEN" = root ] && echo copy ;;
  *) exit 4 ;;
esac
STUB
cat >"$tmp/bin/git" <<'STUB'
#!/bin/sh
echo "git $* | $T3CODE_THREAD_ID $GH_LOGIN $KYNES_TOKEN | ${OPERATOR-}${GIT_OPERATOR-}${GIT_AUTHOR_NAME-}${GIT_CONFIG_COUNT-}${GH_TOKEN-}" >>"$LOG"
STUB
chmod +x "$tmp"/bin/*

run() { # run <name> <expected status> <expected text in the log or the error> <args...>, with settings in the environment
  local name=$1 status=$2 expected=$3 out rc; shift 3
  : >"$tmp/log"
  printf 'name: Example\norg: %s\n' "${TEST_ORG-an-org}" >"$tmp/config.yml"
  out=$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" LOG="$tmp/log" DAG_NAME="${DAG-a-workflow}" KYNES_SERVICE_URL="${URL-}" T3_THREAD_BOT_ENVIRONMENT="${ENVIRONMENT-$tmp/env}" T3_THREAD_BOT_CONFIG="$tmp/config.yml" GRANT="${GRANT-an-org}" STORED="${STORED-an-org}" T3_THREAD_BOT_APPS="$tmp/apps.yml" T3_THREAD_BOT_GIT="$tmp/bin/git" \
    OPERATOR=automation GIT_OPERATOR=automation GIT_AUTHOR_NAME=x GIT_CONFIG_COUNT=1 GH_TOKEN=x GH_LOGIN='automation[bot]' \
    "$repo/bin/t3-thread-bot" "$@" 2>&1); rc=$?
  if [ "$rc" = "$status" ] && grep -qF -- "$expected" <<<"$out$(cat "$tmp/log")" && { [ "$status" = 0 ] || ! grep -q '^git' "$tmp/log"; }; then
    echo "ok   - $name"
  else
    echo "FAIL - $name: exit $rc"$'\n'"$out"$'\n'"$(cat "$tmp/log")"; failures=$((failures + 1))
  fi
}
run "a thread gets its own copy, as its agent's bot and without automation's identity" 0 \
  'git operator set --token | thread:a:1 agent[bot] copy | ' "thread:a:1" antigravity
[ "$(tail -c 3 "$tmp/log")" = "| " ] || { echo "FAIL - automation's identity reached git"; failures=$((failures + 1)); }
run "check accepts a token that may be passed on, and names its signer" 0 "SIGNED_BY=signer" check
TEST_ORG=Fork-Org GRANT=FORK-org STORED=fork-org run "a fork uses its own organisation's token, whatever its case" 0 "copy | " "thread:a:1" antigravity
TEST_ORG=fork-org STORED=an-org run "a fork does not find upstream's token" 1 "no token for the workflow a-workflow in kv/workspace/kynes/fork-org/a-workflow" check
TEST_ORG=fork-org STORED=fork-org run "a fork cannot use a token for upstream's organisation" 1 "holds no commit-as-bot=fork-org" "thread:a:1" antigravity
run "a repository of the workspace's organisation, whatever its case" 0 "SIGNED_BY=signer" check An-Org
run "a repository of another organisation" 1 "work in repositories of an-org, not of other-org" check other-org
SIGNER=former run "a token signed by no operator of the workspace" 1 "signed by former" check
SIGNER=former run "a token signed by no operator of the workspace, for a thread" 1 "signed by former" "thread:a:1" antigravity
TEST_ORG='""' run "a workspace without an organisation" 1 "names no org" check
URL=https://kynes.example ENVIRONMENT=/nowhere run "an address that is set is used" 0 "verify" check
ENVIRONMENT=/nowhere run "no address of the Kynes service" 1 "names no KYNES_SERVICE_URL" check
DELEGABLE=false run "check refuses a token that may not" 1 "that the workflow may pass on" check
TOKEN='' run "no token" 1 "no token for the workflow a-workflow" check
TOKEN='' run "no token, for a thread" 1 "no token for the workflow a-workflow" "thread:a:1" antigravity
DAG=another run "another workflow's name finds no token" 1 "no token for the workflow another" "thread:a:1" antigravity
TOKEN=revoked run "a revoked token" 1 "is not valid" "thread:a:1" antigravity
run "an agent without a GitHub App" 1 "names no GitHub App for codex" "thread:a:1" codex
run "a wrong call" 2 "Usage" "thread:a:1"
echo "$failures failed"; [ "$failures" -eq 0 ]
