#!/usr/bin/env bash
# Exercises bin/release-watch against file:// fixtures standing in for github.com and
# its REST API, with dagu and notify-send stubbed on PATH (tests/release-watch/stubs). The
# recorded T3 Code feeds (fixtures/) check parsing; small generated feeds drive the
# delivery cases. No network, no real Dagu.
# Usage: tests/release-watch/watch.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
here="$root/tests/release-watch"
scratch="$(mktemp -d)"
trap '[ -z "${server:-}" ] || kill "$server" 2>/dev/null || true; rm -rf "$scratch"' EXIT

export PATH="$here/stubs:$root/bin:$PATH"
export RELEASE_WATCH_DAGU=dagu RELEASE_WATCH_DAGU_CONFIG=/dev/null RELEASE_WATCH_WORKSPACE=test
unset WORKSPACE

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

# new_case NAME: empty fixtures, state and stub logs
new_case() {
    case_name=$1
    dir="$scratch/$1"
    mkdir -p "$dir/web" "$dir/api" "$dir/stub"
    export RELEASE_WATCH_GITHUB="file://$dir/web" RELEASE_WATCH_API="file://$dir/api"
    export RELEASE_WATCH_STATE="$dir/state" RELEASE_WATCHES="$dir/watches.yml" STUB_STATE="$dir/stub"
    export RELEASE_WATCH_DAGS="$dir/dags"
    # Polls happen on the 21st, after the fixtures' last poll's entries and before their new ones
    export RELEASE_WATCH_NOW=2026-11-21T00:00:00Z
    mkdir -p "$RELEASE_WATCH_DAGS"
    : >"$STUB_STATE/dagu.log"
    : >"$STUB_STATE/notify.log"
}
# watches YAML: the watch list for this case, with an empty handler DAG for each run
watches() {
    cat >"$RELEASE_WATCHES"
    local run
    for run in $(yq '.watches[].run' "$RELEASE_WATCHES" 2>/dev/null); do
        [ -e "$RELEASE_WATCH_DAGS/$run.yaml" ] || touch "$RELEASE_WATCH_DAGS/$run.yml"
    done
}
# feed REPO KIND TAG...: an Atom feed for REPO (releases or tags), tags newest first
feed() {
    local repo=$1 kind=$2; shift 2
    mkdir -p "$dir/web/$repo"
    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<feed xmlns="http://www.w3.org/2005/Atom">'
        for t in "$@"; do
            echo "<entry><id>tag:github.com,2008:Repository/1/$t</id><updated>2026-11-28T00:00:00Z</updated>"
            echo "<link rel=\"alternate\" type=\"text/html\" href=\"https://github.com/$repo/releases/tag/$t\"/>"
            echo "<title>Release $t</title></entry>"
        done
        echo '</feed>'
    } >"$dir/web/$repo/$kind.atom"
}
# latest REPO TAG: /releases/latest redirects to TAG
latest() {
    mkdir -p "$dir/web/$1/releases"
    echo "https://github.com/$1/releases/tag/$2" >"$dir/web/$1/releases/latest.location"
}
# release REPO TAG PRERELEASE: the REST API's release for TAG
release() {
    mkdir -p "$dir/api/repos/$1/releases/tags"
    printf '{"tag_name":"%s","name":"Release %s","html_url":"https://github.com/%s/releases/tag/%s","published_at":"2026-11-28T00:00:00Z","prerelease":%s,"draft":false}\n' \
        "$2" "$2" "$1" "$2" "$3" >"$dir/api/repos/$1/releases/tags/$2.json"
}
poll() { # poll: runs release-watch poll, leaving its status in rc and output in out
    rc=0
    out=$(release-watch poll "$@" 2>&1) || rc=$?
    printf '%s\n' "$out" >>"$dir/run.log"
}
enqueued() { grep -c "^enqueue $1 " "$STUB_STATE/dagu.log" || true; }
is() { [ "$1" = "$2" ]; }
has() { grep -Fq -- "$2" <<<"$1"; }
param() { # param RUN_ID KEY: the value of KEY in the params enqueued as RUN_ID
    jq -r --arg k "$2" '.[$k]' "$STUB_STATE/params-$1.json"
}

t3_watch='watches:
  - name: t3code-stable
    repo: pingdotgg/t3code
    latest: true
    match: {tag: '"'"'^v\d+\.\d+\.\d+$'"'"', prerelease: false}
    coalesce: newest
    run: t3code-release
    params: {PROJECT: /workspace/workspaces/devcontainers}'

# --- the watch list -----------------------------------------------------------

new_case missing-watches
export RELEASE_WATCH_TROWEL_CONFIG="$dir/trowel/config.yml"
mkdir -p "$dir/trowel/conf.d"
snippet="$dir/trowel/conf.d/50-release-watch.yml"
printf 'subjects: []\n' >"$dir/before"
cp "$dir/before" "$snippet"
for cmd in poll trowel; do
    rc=0; out=$(release-watch "$cmd" 2>&1) || rc=$?
    check "$cmd succeeds without a watch list" is "$rc" 0
    check "$cmd produces no output without a watch list" is "$out" ""
done
rc=0; out=$(REPO=wyrd-company/trowel TAG=v1 DRAFT=false release-watch route 2>&1) || rc=$?
check "route succeeds without a watch list" is "$rc" 0
check "route produces no output without a watch list" is "$out" ""
check "no watch list leaves poll state absent" test ! -e "$RELEASE_WATCH_STATE"
check "no watch list enqueues nothing" test ! -s "$STUB_STATE/dagu.log"
check "no watch list sends no notifications" test ! -s "$STUB_STATE/notify.log"
check "no watch list leaves the Trowel snippet intact" cmp -s "$snippet" "$dir/before"
rc=0; out=$(release-watch check 2>&1) || rc=$?
check "check still reports a missing watch list" is "$rc" 1
check "check names the missing list" has "$out" "no watch list at $RELEASE_WATCHES"

case_name=malformed-watches
for malformed in 'watches: [' 'watches: {}' '[]'; do
    printf '%s\n' "$malformed" >"$RELEASE_WATCHES"
    for cmd in poll trowel; do
        rc=0; out=$(release-watch "$cmd" 2>&1) || rc=$?
        check "$cmd rejects $malformed" is "$rc" 1
        check "$cmd names the malformed list" has "$out" "$RELEASE_WATCHES"
    done
done
check "a malformed list leaves poll state absent" test ! -e "$RELEASE_WATCH_STATE"
check "a malformed list enqueues nothing" test ! -s "$STUB_STATE/dagu.log"
check "a malformed list leaves the Trowel snippet intact" cmp -s "$snippet" "$dir/before"

case_name=empty-watches
for empty in 'watches:' 'watches: null'; do
    printf '%s\n' "$empty" >"$RELEASE_WATCHES"
    cp "$dir/before" "$snippet"
    check "poll succeeds with $empty" release-watch poll
    check "trowel succeeds with $empty" release-watch trowel
    check "trowel removes the snippet with $empty" test ! -e "$snippet"
done
check "an empty list enqueues nothing" test ! -s "$STUB_STATE/dagu.log"

new_case check
echo "$t3_watch" | watches
check "a valid list passes" release-watch check
watches <<'EOF'
watches:
  - {name: Bad Name, repo: x/y, run: h}
  - {name: two, repo: noslash, run: h}
  - {name: three, repo: a/b, run: h, source: [webhook], kind: tag}
  - {name: four, repo: a/b, run: h, params: {TAG: x}}
  - {name: five, repo: a/b, run: h, colour: blue}
  - {name: six, repo: a/b, run: h}
  - {name: six, repo: a/b, run: h}
EOF
rc=0; out=$(release-watch check 2>&1) || rc=$?
check "an invalid list fails" is "$rc" 1
check "names the bad name" has "$out" "watches[0]: name 'Bad Name'"
check "names the bad repo" has "$out" "watches[1]: two: repo"
check "refuses tag webhooks" has "$out" "watches[2]: three: webhook covers releases only"
check "refuses event params" has "$out" "watches[3]: four: params may not set event fields ['TAG']"
check "refuses unknown fields" has "$out" "watches[4]: unknown fields ['colour']"
check "refuses duplicate names" has "$out" "duplicate name six"

# --- versions -------------------------------------------------------------------

case_name=newer
check "0.1.14 is newer than 0.1.13" release-watch newer v0.1.14 v0.1.13
check "0.1.10 is newer than 0.1.9" release-watch newer v0.1.10 0.1.9
check "a release is newer than its nightly" release-watch newer v0.1.14 v0.1.14-nightly.20261128.5399
check "a nightly is not newer than its release" bash -c '! release-watch newer v0.1.14-nightly.1 v0.1.14'
check "nightly 10 is newer than nightly 9" release-watch newer 1.0.0-nightly.10 1.0.0-nightly.9
check "equal is not newer" bash -c '! release-watch newer v1.2.0 1.2'
new_case run-id
watches <<EOF
$t3_watch
  - {name: abcdefghijklmnopqrstuvwxyz012345, repo: a/b, run: h}
EOF
id=$(release-watch run-id t3code-stable v0.1.14)
check "run IDs keep only Dagu's characters" bash -c "[[ '$id' =~ ^rw-t3code-stable-v0_1_14-[0-9a-f]{8}$ ]]"
long=$(release-watch run-id abcdefghijklmnopqrstuvwxyz012345 v1.2.3-nightly.20261128.automation-run.1234567890)
check "the longest watch name and a long tag fit with a replay suffix" test "$(( ${#long} + 12 ))" -le 63
other=$(release-watch run-id abcdefghijklmnopqrstuvwxyz012345 v1.2.3-nightly.20261128.automation-run.1234567891)
check "tags cut to the same prefix still get different IDs" test "$long" != "$other"

# --- the recorded T3 Code feeds -------------------------------------------------

new_case recorded
echo "$t3_watch" | watches
mkdir -p "$dir/web/pingdotgg/t3code"
cp "$here/fixtures/t3code-releases.atom" "$dir/web/pingdotgg/t3code/releases.atom"
latest pingdotgg/t3code v0.1.13
poll
check "the first poll succeeds" is "$rc" 0
check "the first poll starts nothing" is "$(enqueued t3code-release)" 0
seen=$(jq -r '.seen | join(" ")' "$RELEASE_WATCH_STATE/t3code-stable.json")
check "it records the nightlies" has "$seen" "v0.1.14-nightly.20261128.5399"
check "it records tags with slashes" has "$seen" "mobile-ios-build/testflight/3.0.0/3ba2f8f6aa2b6a0aeb52e2e5d8bb925528c1aefe"
check "it records the latest stable release, which the feed no longer holds" has "$seen" "v0.1.13"
poll
check "a second poll starts nothing" is "$(enqueued t3code-release)" 0

new_case recorded-tags
watches <<'EOF'
watches:
  - {name: t3code-tags, repo: pingdotgg/t3code, kind: tag, match: {tag: '^v\d+\.\d+\.\d+$'}, run: h}
EOF
mkdir -p "$dir/web/pingdotgg/t3code"
cp "$here/fixtures/t3code-tags.atom" "$dir/web/pingdotgg/t3code/tags.atom"
poll
check "a tag feed parses" is "$(jq '.seen | length' "$RELEASE_WATCH_STATE/t3code-tags.json")" 10
check "the first poll of a tag feed starts nothing" is "$(enqueued h)" 0

# --- delivery -------------------------------------------------------------------

new_case deliver
echo "$t3_watch" | watches
feed pingdotgg/t3code releases v0.1.14-nightly.2 v0.1.14-nightly.1
latest pingdotgg/t3code v0.1.13
poll
check "the first poll starts nothing" is "$(enqueued t3code-release)" 0
latest pingdotgg/t3code v0.1.14
feed pingdotgg/t3code releases v0.1.15-nightly.1 v0.1.14 v0.1.14-nightly.2 v0.1.14-nightly.1
poll
check "a new stable release starts the handler" is "$(enqueued t3code-release)" 1
rid=$(release-watch run-id t3code-stable v0.1.14)
check "with the fixed run ID" grep -q "^enqueue t3code-release $rid$" "$STUB_STATE/dagu.log"
check "passing the event" is "$(param "$rid" VERSION)" 0.1.14
check "and the watch's params" is "$(param "$rid" PROJECT)" /workspace/workspaces/devcontainers
check "with the source" is "$(param "$rid" SOURCE)" feed
check "a nightly does not start it" bash -c "! grep -q nightly '$STUB_STATE/dagu.log'"
check "prerelease came from the latest link, not the API" is "$(param "$rid" PRERELEASE)" false
poll
check "the next poll does not start it again" is "$(enqueued t3code-release)" 1

new_case duplicate
echo "$t3_watch" | watches
feed pingdotgg/t3code releases v0.1.14-nightly.1
latest pingdotgg/t3code v0.1.13
poll
latest pingdotgg/t3code v0.1.14
touch "$STUB_STATE/exists-$(release-watch run-id t3code-stable v0.1.14)"
poll
check "a run ID Dagu already has counts as delivered" is "$rc" 0
check "and is recorded" is "$(jq -r '.delivered["v0.1.14"]' "$RELEASE_WATCH_STATE/t3code-stable.json")" \
    "$(release-watch run-id t3code-stable v0.1.14)"

new_case enqueue-fails
echo "$t3_watch" | watches
feed pingdotgg/t3code releases v0.1.14-nightly.1
latest pingdotgg/t3code v0.1.13
poll
latest pingdotgg/t3code v0.1.14
STUB_DAGU_FAIL=1 poll
check "a failed enqueue fails the poll" is "$rc" 1
check "and names the watch" has "$out" "failed watches: t3code-stable"
check "and is not recorded" is "$(jq -r '.seen | index("v0.1.14")' "$RELEASE_WATCH_STATE/t3code-stable.json")" null
poll
check "the next poll delivers it" is "$(enqueued t3code-release)" 1

new_case prerelease
watches <<'EOF'
watches:
  - {name: stable, repo: a/b, match: {prerelease: false}, run: h}
EOF
feed a/b releases v1.0.0
poll
feed a/b releases v1.2.0-rc.1 v1.1.0 v1.0.0
release a/b v1.1.0 false
release a/b v1.2.0-rc.1 true
poll
check "a release starts the handler" grep -q "^enqueue h $(release-watch run-id stable v1.1.0)$" "$STUB_STATE/dagu.log"
check "a prerelease does not" is "$(enqueued h)" 1
feed a/b releases v1.3.0 v1.2.0-rc.1 v1.1.0 v1.0.0
poll
check "an unanswered prerelease check fails the poll, so it notifies" is "$rc" 1
check "and is retried, not recorded" is "$(jq -r '.seen | index("v1.3.0")' "$RELEASE_WATCH_STATE/stable.json")" null
release a/b v1.3.0 false
poll
check "the retry delivers it" is "$(enqueued h)" 2

new_case coalesce
watches <<'EOF'
watches:
  - {name: newest, repo: a/b, match: {tag: '^v'}, coalesce: newest, run: h}
  - {name: every, repo: a/b, match: {tag: '^v'}, run: g}
EOF
feed a/b releases v1.0.0
poll
feed a/b releases v1.3.0 v1.10.0 v1.2.0 v1.0.0
poll
check "coalesce: newest starts only the newest" is "$(enqueued h)" 1
check "by version, not feed order" grep -q "^enqueue h $(release-watch run-id newest v1.10.0)$" "$STUB_STATE/dagu.log"
check "coalesce: all starts each" is "$(enqueued g)" 3
check "oldest first" is "$(grep '^enqueue g' "$STUB_STATE/dagu.log" | head -n 1)" "enqueue g $(release-watch run-id every v1.2.0)"
feed a/b releases v1.4.0 v1.3.0 v1.10.0 v1.2.0 v1.0.0
poll
check "newest skips what is older than its last delivery" is "$(enqueued h)" 1

new_case pending-rollover
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v'}, run: h}
EOF
feed a/b releases v3 v2 v1
poll
feed a/b releases v5 v4 v3 v2 v1
STUB_DAGU_FAIL=1 poll
check "failed starts are kept pending" is "$(jq -c '[.pending[].event.TAG]' "$RELEASE_WATCH_STATE/w.json")" '["v4","v5"]'
feed a/b releases v15 v14 v13 v12 v11 v10 v9 v8 v7 v5
poll
check "a pending tag that fell off the feed still starts" grep -q "^enqueue h $(release-watch run-id w v4)$" "$STUB_STATE/dagu.log"
check "and the pending list empties" is "$(jq -c '.pending' "$RELEASE_WATCH_STATE/w.json")" '[]'
check "with nothing started twice" is "$(sort "$STUB_STATE/dagu.log" | uniq -d | wc -l)" 0

new_case gap
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF
feed a/b releases n1 v1
poll
feed a/b releases n12 n11 n10 n9 n8 n7 n6 n5 n4 n3
mkdir -p "$dir/api/repos/a/b"
python3 -I -c '
import json, sys
tags = ["n12", "n11", "n10", "n9", "n8", "n7", "n6", "n5", "n4", "n3", "v2", "n2", "n1", "v1"]
print(json.dumps([{"tag_name": t, "name": t, "html_url": "u/" + t, "published_at": "", "prerelease": False, "draft": False} for t in tags]))
' >"$dir/api/repos/a/b/releases?per_page=100&page=1.json"
poll
check "a full feed with nothing seen backfills from the API" grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "events found that way say so" is "$(param "$(release-watch run-id w v2)" SOURCE)" api
rm "$dir/api/repos/a/b/releases?per_page=100&page=1.json"
feed a/b releases m10 m9 m8 m7 m6 m5 m4 m3 m2 m1
poll
check "a gap the API cannot close notifies" grep -q "release-watch gap: w" "$STUB_STATE/notify.log"

new_case gap-pages
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
mkdir -p "$dir/api/repos/a/b"
# api_page PAGE TAG...: one page of the releases listing
api_page() {
    local page=$1; shift
    releases "$@" >"$dir/api/repos/a/b/releases?per_page=100&page=$page.json"
}
# releases TAG[@PUBLISHED]...: a releases listing; PUBLISHED is a day, 2026-11-DD, or a
# day and time, DDTHH:MM:SS
releases() {
    python3 -I -c '
import json, sys
def one(a):
    t, _, day = a.partition("@")
    return {"tag_name": t, "name": t, "html_url": "u/" + t, "prerelease": False, "draft": False,
            "published_at": ("2026-11-" + day + ("Z" if "T" in day else "T00:00:00Z")) if day else ""}
print(json.dumps([one(a) for a in sys.argv[1:]]))
' "$@"
}
api_page 1 $(seq -f 'n%g' 200 -1 101)
api_page 2 $(seq -f 'n%g' 100 -1 2) v2
api_page 3 n1 v1
poll
check "a gap deeper than one API page pages back to the last poll's entries" \
    grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "without a gap alert" bash -c "! grep -q gap '$STUB_STATE/notify.log'"
feed a/b releases m10 m9 m8 m7 m6 m5 m4 m3 m2 m1
api_page 1 $(seq -f 'm%g' 200 -1 101)
api_page 2 $(seq -f 'm%g' 100 -1 1)
RELEASE_WATCH_API_PAGES=2 poll
check "a gap past the page limit notifies" grep -q "release-watch gap: w.*more than 200 new entries" "$STUB_STATE/notify.log"

# serve DIR: an HTTP API on loopback whose Nth request for a path gets DIR/<path>.N,
# or the highest N there is: a listing that changes between reads. Sets RELEASE_WATCH_API.
serve() {
    python3 -I - "$1" "$dir/port" <<'PY' &
import http.server, os, re, sys, urllib.parse
root, portfile = sys.argv[1], sys.argv[2]
seen = {}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = os.path.join(root, urllib.parse.unquote(self.path).lstrip("/"))
        n = seen[name] = seen.get(name, 0) + 1
        with open(os.path.join(root, "requests.log"), "a") as log:
            log.write(f"{self.path} cache-control={self.headers.get('Cache-Control')}\n")
        have = sorted(int(m.group(1)) for f in os.listdir(os.path.dirname(name))
                      if (m := re.fullmatch(re.escape(os.path.basename(name)) + r"\.(\d+)", f)))
        pick = [k for k in have if k <= n] or have[:1]
        if not pick:
            self.send_response(404); self.end_headers(); return
        body = open(f"{name}.{pick[-1]}", "rb").read()
        self.send_response(200); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(s.server_port))
s.serve_forever()
PY
    server=$!
    for _ in $(seq 50); do [ -s "$dir/port" ] && break; sleep 0.1; done
    export RELEASE_WATCH_API="http://127.0.0.1:$(cat "$dir/port")"
}
stop_serving() { kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; rm -f "$dir/port"; }

new_case gap-drift
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
api="$dir/served/repos/a/b"
mkdir -p "$api"
# The first read sees page 1 of [n200..n101, v2, v1]; n200 is deleted before its page
# 2, so v2 moves into page 1, already read, and page 2 holds only v1. Later reads see
# the listing as it now stands.
releases $(seq -f 'n%g' 200 -1 101) >"$api/releases?per_page=100&page=1.1"
releases $(seq -f 'n%g' 199 -1 101) v2 >"$api/releases?per_page=100&page=1.2"
releases v1 >"$api/releases?per_page=100&page=2.1"
serve "$dir/served"
poll
stop_serving
check "a release shifted past a page boundary mid-read is still started" \
    grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "once the listing holds still for two reads" has "$out" "the listing changed between two reads"
check "with no gap alert" bash -c "! grep -q gap '$STUB_STATE/notify.log'"
check "asking caches to revalidate every page" \
    bash -c '! grep -v "cache-control=no-cache$" "$1"' _ "$dir/served/requests.log"

new_case gap-unsettled
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
api="$dir/served/repos/a/b"
mkdir -p "$api"
for k in 1 2 3; do releases "x$k" n2 n1 v1 >"$api/releases?per_page=100&page=1.$k"; done
serve "$dir/served"
poll
stop_serving
check "a listing that changes on every read alerts" \
    grep -q "release-watch gap: w.*changed on each of 3 reads" "$STUB_STATE/notify.log"

new_case gap-order
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
mkdir -p "$dir/api/repos/a/b"
# As GitHub lists Codex: v2, published after v1, sits just behind it, and v0 before
# both. The last poll's n1 and v1 were published on the 20th.
api_page 1 $(seq -f 'n%g@25' 200 -1 103) n1@20 v1@20 v2@21 v0@10
api_page 2 v3@21 $(seq -f 'o%g@09' 100 -1 3) v1old@01
poll
check "a release listed behind the last poll's but published after it starts" \
    grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "one published before the last poll's does not" bash -c "! grep -q ' $(release-watch run-id w v0)$' '$STUB_STATE/dagu.log'"
check "and so does one a page further on, as the listing is read past the last poll's" \
    grep -q "^enqueue h $(release-watch run-id w v3)$" "$STUB_STATE/dagu.log"
check "without a gap alert" bash -c "! grep -q gap '$STUB_STATE/notify.log'"

new_case gap-order-limit
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
mkdir -p "$dir/api/repos/a/b"
api_page 1 $(seq -f 'n%g@25' 200 -1 102) n1@20 v1@20
api_page 2 $(seq -f 'm%g@22' 100 -1 1)
RELEASE_WATCH_API_PAGES=2 poll
check "a listing still newer than the last poll's at the page limit alerts" \
    grep -q "release-watch gap: w.*page limit was reached before the listing passed" "$STUB_STATE/notify.log"

new_case gap-edge
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
mkdir -p "$dir/api/repos/a/b"
# Page 2 ends with the last poll's v1, and the rest of it is older; v2, published after
# v1, starts page 3
api_page 1 $(seq -f 'n%g@25' 200 -1 101)
api_page 2 n1@20 $(seq -f 'o%g@09' 98 -1 1) v1@20
api_page 3 v2@21 p1@08
RELEASE_WATCH_API_PAGES=3 poll
check "a release just past a page ending at the last poll's is read and started" \
    grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "without a gap alert" bash -c "! grep -q gap '$STUB_STATE/notify.log'"

new_case gap-deleted
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b releases n1 v1
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
mkdir -p "$dir/api/repos/a/b"
# The last poll's n1 and v1 are gone from the API; below the new releases lie 300 old ones
api_page 1 $(seq -f 'n%g@25' 200 -1 102) v5@22
api_page 2 $(seq -f 'v%g@01' 400 -1 301)
api_page 3 $(seq -f 'v%g@01' 300 -1 201)
api_page 4 $(seq -f 'v%g@01' 200 -1 101)
api_page 5 v100@01
cp "$RELEASE_WATCH_STATE/w.json" "$dir/before.json"
poll
check "with the last poll's entries deleted, one published since that poll starts" \
    grep -q "^enqueue h $(release-watch run-id w v5)$" "$STUB_STATE/dagu.log"
check "and the old ones below it do not" is "$(enqueued h)" 1
check "without a gap alert, as the last poll's time bounds it" bash -c "! grep -q gap '$STUB_STATE/notify.log'"
jq 'del(.polled_at)' "$dir/before.json" >"$RELEASE_WATCH_STATE/w.json"
: >"$STUB_STATE/dagu.log"
: >"$STUB_STATE/notify.log"
poll
check "with no time saved for the last poll, nothing is started from the API" is "$(enqueued h)" 0
check "and the alert says why" grep -q "release-watch gap: w.*no date to start from" "$STUB_STATE/notify.log"
cp "$dir/before.json" "$RELEASE_WATCH_STATE/w.json"
: >"$STUB_STATE/dagu.log"
: >"$STUB_STATE/notify.log"
rm "$dir/api/repos/a/b/"*
api_page 1 n3@25 x1@24 v6@23 v4@01
poll
check "a whole listing without the last poll's entries starts what matches since that poll" \
    is "$(enqueued h)" 1
check "and alerts with what it found, not what it started" \
    grep -q "release-watch gap: w.*were they deleted? Found 3 published since 2026-11-20T00:00:00Z; those that match are started" "$STUB_STATE/notify.log"

new_case gap-margin
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, match: {tag: '^v\d+$'}, run: h}
EOF2
# The watch begins at midnight with ten releases from 22:00; v99, from 21:00, is older
feed a/b releases c9 c8 c7 c6 c5 c4 c3 c2 c1 c0
poll
feed a/b releases n10 n9 n8 n7 n6 n5 n4 n3 n2 n1
mkdir -p "$dir/api/repos/a/b"
api_page 1 $(for i in $(seq 10 -1 1); do printf 'n%d@21T00:%02d:00 ' "$i" "$i"; done) v100@21T00:00:30 \
    $(for i in $(seq 9 -1 0); do printf 'c%d@20T22:%02d:00 ' "$i" "$i"; done) v99@20T21:00:00
RELEASE_WATCH_NOW=2026-11-21T01:00:00Z poll
check "a release missed since the last poll starts" grep -q "^enqueue h $(release-watch run-id w v100)$" "$STUB_STATE/dagu.log"
check "and one from before the watch began does not, though within a day of its last poll" is "$(enqueued h)" 1

new_case gap-tags
watches <<'EOF2'
watches:
  - {name: w, repo: a/b, kind: tag, match: {tag: '^v\d+$'}, run: h}
EOF2
feed a/b tags n1 v1
poll
feed a/b tags n10 n9 n8 n7 n6 n5 n4 n3 n2 n0
mkdir -p "$dir/api/repos/a/b"
python3 -I -c 'import json; print(json.dumps([{"name": t, "commit": {"sha": "s"}} for t in ["v9", "v1", "v2"]]))' \
    >"$dir/api/repos/a/b/tags?per_page=100&page=1.json"
poll
check "a tag backfill starts what precedes the last poll's tag" grep -q "^enqueue h $(release-watch run-id w v9)$" "$STUB_STATE/dagu.log"
check "and alerts that tags past it may be missed, as the tags API is not in date order" \
    grep -q "release-watch gap: w.*not in date order" "$STUB_STATE/notify.log"

new_case feed-down
echo "$t3_watch" | watches
poll
check "a missing feed fails the poll" is "$rc" 1
check "and says which" has "$out" "pingdotgg/t3code/releases.atom: HTTP 404"

new_case dry-run
echo "$t3_watch" | watches
feed pingdotgg/t3code releases v0.1.14-nightly.1
latest pingdotgg/t3code v0.1.13
poll
latest pingdotgg/t3code v0.1.14
poll --dry-run
check "--dry-run shows the run" has "$out" "would run t3code-release as $(release-watch run-id t3code-stable v0.1.14)"
check "and starts nothing" is "$(enqueued t3code-release)" 0
poll
check "nor records it" is "$(enqueued t3code-release)" 1

new_case replay
echo "$t3_watch" | watches
release pingdotgg/t3code v0.1.13 false
rc=0; out=$(release-watch replay t3code-stable v0.1.13 2>&1) || rc=$?
check "replay starts the handler" is "$(enqueued t3code-release)" 1
check "with a new run ID" grep -qE "^enqueue t3code-release $(release-watch run-id t3code-stable v0.1.13)-r[0-9]+$" "$STUB_STATE/dagu.log"

new_case handler-file
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v'}, run: h}
EOF
rm "$RELEASE_WATCH_DAGS/h.yml"
touch "$RELEASE_WATCH_DAGS/h.yaml"
feed a/b releases v0
poll
feed a/b releases v1 v0
poll
check "a handler in a .yaml file is enqueued by its path" grep -q "^enqueue h $(release-watch run-id w v1)$" "$STUB_STATE/dagu.log"

new_case handler-missing
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v'}, run: h}
EOF
rm "$RELEASE_WATCH_DAGS/h.yml"
feed a/b releases v0
poll
feed a/b releases v1 v0
poll
check "a missing handler fails the poll" is "$rc" 1
check "and names it" has "$out" "no handler DAG h.yml"

new_case webhook-pending
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [webhook], match: {tag: '^v'}, run: h}
EOF
rc=0; env STUB_DAGU_FAIL=1 REPO=a/b TAG=v1 PRERELEASE=false DRAFT=false release-watch route >/dev/null 2>&1 || rc=$?
check "a failed webhook start fails the route" is "$rc" 1
poll
check "and the next poll starts it, though the watch has no feed" grep -q "^enqueue h $(release-watch run-id w v1)$" "$STUB_STATE/dagu.log"
check "once" is "$(enqueued h)" 1

new_case webhook-pending-first
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v'}, run: h}
EOF
env STUB_DAGU_FAIL=1 REPO=a/b TAG=v2 PRERELEASE=false DRAFT=false release-watch route >/dev/null 2>&1 || true
feed a/b releases v2 v1
poll
check "the first poll starts a webhook's failed start" grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "and only that" is "$(enqueued h)" 1

new_case webhook-gap
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v\d+$'}, run: h}
EOF
feed a/b releases v1
poll
env REPO=a/b TAG=v12 PRERELEASE=false DRAFT=false release-watch route >/dev/null 2>&1
feed a/b releases v12 v11 v10 v9 v8 v7 v6 v5 v4 v3
mkdir -p "$dir/api/repos/a/b"
python3 -I -c '
import json
print(json.dumps([{"tag_name": "v%d" % n, "name": "", "html_url": "", "published_at": "", "prerelease": False, "draft": False} for n in range(12, 0, -1)]))
' >"$dir/api/repos/a/b/releases?per_page=100&page=1.json"
poll
check "a webhook delivery does not hide a feed gap" grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "the webhook's tag is not started twice" is "$(grep -c "$(release-watch run-id w v12)" "$STUB_STATE/dagu.log")" 1

new_case webhook-first
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v\d+$'}, run: h}
EOF
env REPO=a/b TAG=v12 PRERELEASE=false DRAFT=false release-watch route >/dev/null 2>&1
feed a/b releases v11 v10 v9 v8 v7 v6 v5 v4 v3 v2
poll
check "a webhook before the first poll leaves it a first poll" is "$(enqueued h)" 1
check "with no gap alert" bash -c "! grep -q gap '$STUB_STATE/notify.log'"
poll
check "and the next poll starts nothing" is "$(enqueued h)" 1

new_case backfill-gone
watches <<'EOF'
watches:
  - {name: w, repo: a/b, run: h, backfill: 1}
EOF
check "backfill is no longer a field" bash -c "! release-watch check"

pending() { jq -c '[.pending[].event.TAG]' "$RELEASE_WATCH_STATE/$1.json"; }
route() { # route TAG [PRERELEASE]: routes a release webhook for a/b, status in rc
    rc=0; env REPO=a/b TAG="$1" PRERELEASE="${2:-false}" DRAFT=false release-watch route >>"$dir/run.log" 2>&1 || rc=$?
}

new_case launch-error
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [webhook], match: {tag: '^v'}, run: h}
EOF
RELEASE_WATCH_DAGU=/nonexistent/dagu route v1
check "a Dagu that cannot run fails the route" is "$rc" 1
check "and keeps the release pending" is "$(pending w)" '["v1"]'
poll
check "the next poll starts it" grep -q "^enqueue h $(release-watch run-id w v1)$" "$STUB_STATE/dagu.log"

new_case stale-pending
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v', prerelease: false}, coalesce: newest, run: h}
EOF
feed a/b releases v1
poll
feed a/b releases v2 v1
poll
check "an unanswered prerelease check is pending" is "$(pending w)" '["v2"]'
route v3
poll
check "once a newer release starts, an older pending one is dropped" is "$(pending w)" '[]'
check "and the poll succeeds" is "$rc" 0

new_case feed-down
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v'}, run: h}
EOF
feed a/b releases v1
poll
STUB_DAGU_FAIL=1 route v2
rm "$dir/web/a/b/releases.atom"
poll
check "a feed outage fails the poll" is "$rc" 1
check "but pending releases still start" grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"

new_case pending-merge
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v', prerelease: false}, run: h}
EOF
feed a/b releases v1
poll
STUB_DAGU_FAIL=1 route v2 false
feed a/b releases v2 v1
poll
check "the feed does not erase what a webhook told a pending release" grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"
check "so no API call is needed" is "$rc" 0

new_case pending-order
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v'}, run: h}
EOF
feed a/b releases v1
poll
feed a/b releases v10 v2 v1
STUB_DAGU_FAIL=1 poll
poll
check "pending releases start oldest first" is "$(head -n 1 "$STUB_STATE/dagu.log")" "enqueue h $(release-watch run-id w v2)"

new_case pending-repointed
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [webhook], match: {tag: '^v'}, run: h}
EOF
STUB_DAGU_FAIL=1 route v1
watches <<'EOF'
watches:
  - {name: w, repo: new/repo, source: [webhook], match: {tag: '^v'}, run: h}
EOF
poll
check "a repointed watch starts its state over" test ! -e "$RELEASE_WATCH_STATE/w.json"
check "without starting them" is "$(enqueued h)" 0

new_case pending-late-webhook
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], latest: true, match: {tag: '^v', prerelease: false}, run: h}
EOF
feed a/b releases v0
latest a/b v0
poll
latest a/b v1
STUB_DAGU_FAIL=1 poll
route v1 true
check "a late prerelease webhook does not drop a pending stable release" grep -q "^enqueue h $(release-watch run-id w v1)$" "$STUB_STATE/dagu.log"

new_case pending-alert-once
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v'}, run: h}
EOF
feed a/b releases v1
poll
rm "$RELEASE_WATCH_DAGS/h.yml"
feed a/b releases v2 v1
poll
check "a new failure fails the poll, so it alerts" is "$rc" 1
poll
check "the same failure again does not" is "$rc" 0
check "and the release stays pending" is "$(pending w)" '["v2"]'
touch "$RELEASE_WATCH_DAGS/h.yml"
poll
check "it starts once the handler is back" is "$(enqueued h)" 1

new_case repointed-route
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [webhook], match: {tag: '^v'}, run: h}
EOF
STUB_DAGU_FAIL=1 route v1
watches <<'EOF'
watches:
  - {name: w, repo: new/repo, source: [webhook], match: {tag: '^v'}, run: h}
EOF
env REPO=new/repo TAG=v1 PRERELEASE=false DRAFT=false release-watch route >>"$dir/run.log" 2>&1 || true
rid=$(release-watch run-id w v1)
check "a webhook after a repoint starts the new repository's release" is "$(param "$rid" REPO)" new/repo

new_case repointed-run-id
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [webhook], match: {tag: '^v'}, run: h}
EOF
route v1
old=$(release-watch run-id w v1)
watches <<'EOF'
watches:
  - {name: w, repo: new/repo, source: [webhook], match: {tag: '^v'}, run: h}
EOF
env REPO=new/repo TAG=v1 PRERELEASE=false DRAFT=false release-watch route >>"$dir/run.log" 2>&1 || true
check "a repointed watch's release gets a new run ID" bash -c "[ '$old' != '$(release-watch run-id w v1)' ]"
check "so Dagu starts it" is "$(enqueued h)" 2

new_case truncated-feed
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], match: {tag: '^v'}, run: h}
EOF
feed a/b releases v1
poll
STUB_DAGU_FAIL=1 route v2
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -I -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(4)
for _ in range(4):
    c, _ = s.accept(); c.recv(65536)
    c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n<feed"); c.close()
' "$port" &
server=$!
sleep 0.3
RELEASE_WATCH_GITHUB="http://127.0.0.1:$port" poll
kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true
check "a cut-short feed fails the poll" is "$rc" 1
check "but pending releases still start" grep -q "^enqueue h $(release-watch run-id w v2)$" "$STUB_STATE/dagu.log"

new_case bad-api-json
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v', prerelease: false}, run: h}
EOF
feed a/b releases v1
poll
feed a/b releases v2 v1
mkdir -p "$dir/api/repos/a/b/releases/tags"
echo 'not json' >"$dir/api/repos/a/b/releases/tags/v2.json"
poll
check "malformed API JSON keeps the release pending" is "$(pending w)" '["v2"]'

new_case error-signature
check "a Dagu warning with a timestamp before the error is ignored" is \
    "$(python3 -I -B -c '
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("rw", sys.argv[1])
spec = importlib.util.spec_from_loader("rw", loader); m = importlib.util.module_from_spec(spec); loader.exec_module(m)
a = m.signature("time=2026-11-28T20:00:01Z level=WARN msg=auth.mode\nError: failed to load DAG")
b = m.signature("time=2026-11-28T20:15:07Z level=WARN msg=auth.mode\nError: failed to load DAG")
c = m.signature("time=2026-11-28T20:15:07Z level=WARN msg=auth.mode\nError: queue is full")
print(a == b, a != c)
' "$root/bin/release-watch")" "True True"

new_case late-metadata
watches <<'EOF'
watches:
  - {name: w, repo: a/b, source: [feed, webhook], latest: true, match: {tag: '^v'}, run: h}
EOF
feed a/b releases x1
latest a/b x1
poll
latest a/b v1
STUB_DAGU_FAIL=1 poll
env REPO=a/b TAG=v1 TITLE="Version one" URL=https://example.test/v1 PRERELEASE=false DRAFT=false release-watch route >>"$dir/run.log" 2>&1 || true
rid=$(release-watch run-id w v1)
check "a retry uses a title a later webhook supplied" is "$(param "$rid" TITLE)" "Version one"
check "and its URL" is "$(param "$rid" URL)" https://example.test/v1

new_case mixed-failure-order
watches <<'EOF'
watches:
  - {name: w, repo: a/b, match: {tag: '^v', prerelease: false}, run: h}
EOF
feed a/b releases v1
poll
feed a/b releases v10 v2 v1
release a/b v10 false
STUB_DAGU_FAIL=1 poll
check "pending keeps feed order across kinds of failure" is "$(pending w)" '["v2","v10"]'

new_case history-expired
watches <<'EOF'
watches:
  - {name: w, repo: a/b, latest: true, match: {tag: '^v'}, run: h}
EOF
feed a/b releases n1
latest a/b v1
poll
latest a/b v2
poll
check "the latest link delivers" is "$(enqueued h)" 1
rm "$STUB_STATE/exists-$(release-watch run-id w v2)"
jq '.seen -= ["v2"]' "$RELEASE_WATCH_STATE/w.json" >"$dir/st" && mv "$dir/st" "$RELEASE_WATCH_STATE/w.json"
poll
check "a delivered tag is not started again after it leaves seen and Dagu's history" is "$(enqueued h)" 1

# --- webhooks -------------------------------------------------------------------

new_case route
watches <<'EOF'
watches:
  - {name: trowel, repo: wyrd-company/trowel, source: [webhook], match: {tag: '^v', prerelease: false}, run: app-release, params: {PIN: trowel_version}}
  - {name: feed-only, repo: wyrd-company/trowel, run: other}
EOF
route() { # route VAR=VALUE...: routes one webhook event
    rc=0
    out=$(env REPO=wyrd-company/trowel TITLE=t URL=u PUBLISHED_AT=p PRERELEASE=false DRAFT=false "$@" release-watch route 2>&1) || rc=$?
}
route TAG=v1.4.0
check "a webhook starts the handler" grep -q "^enqueue app-release $(release-watch run-id trowel v1.4.0)$" "$STUB_STATE/dagu.log"
check "with SOURCE webhook" is "$(param "$(release-watch run-id trowel v1.4.0)" SOURCE)" webhook
check "and the watch's params" is "$(param "$(release-watch run-id trowel v1.4.0)" PIN)" trowel_version
check "not feed-only watches" is "$(enqueued other)" 0
route TAG=v1.4.0
check "a redelivery starts nothing" is "$(enqueued app-release)" 1
route TAG=v1.5.0-rc.1 PRERELEASE=true
check "a prerelease starts nothing" is "$(enqueued app-release)" 1
route TAG=v1.5.0 DRAFT=true
check "a draft starts nothing" is "$(enqueued app-release)" 1
route TAG=v9 REPO=wyrd-company/other
check "another repository starts nothing" is "$(enqueued app-release)" 1
route TAG=v1.5.0 REPO=Wyrd-Company/Trowel
check "the repository matches case-insensitively" is "$(enqueued app-release)" 2
STUB_DAGU_FAIL=1 route TAG=v1.6.0
check "a failed enqueue fails the route run" is "$rc" 1

new_case trowel
watches <<'EOF'
watches:
  - {name: a, repo: wyrd-company/trowel, source: [webhook], run: h}
  - {name: b, repo: wyrd-company/seek, source: [webhook, feed], run: h}
  - {name: c, repo: boblangley/thing, run: h}
EOF
mkdir -p "$dir/trowel/conf.d"
printf 'subjects: []\n' >"$dir/trowel/config.yml"
export RELEASE_WATCH_TROWEL_CONFIG="$dir/trowel/config.yml"
if command -v trowel >/dev/null; then export RELEASE_WATCH_TROWEL=trowel; else export RELEASE_WATCH_TROWEL=true; fi
rc=0; out=$(release-watch trowel 2>&1) || rc=$?
snippet="$dir/trowel/conf.d/50-release-watch.yml"
check "writes the snippet" test -f "$snippet"
check "one relay per owner with a webhook watch" is "$(grep -c '^  - name: ' "$snippet")" 1
check "named for the workspace" grep -q 'name: test-release-watch-wyrd-company$' "$snippet"
check "on release.published" grep -q 'subject: github.wyrd-company.\*.release.published$' "$snippet"
check "enqueueing the route DAG by path" grep -q -- '- /workflows/main/sub-dags/release-watch-route.yml$' "$snippet"
if [ "$RELEASE_WATCH_TROWEL" = trowel ]; then
    check "trowel accepts it" trowel -config "$dir/trowel/config.yml" -validate
fi
printf 'subjects: [{name: broken\n' >"$dir/trowel/conf.d/10-broken.yml"
cp "$snippet" "$dir/before"
watches <<'EOF'
watches:
  - {name: a, repo: other-org/x, source: [webhook], run: h}
EOF
rc=0; out=$(release-watch trowel 2>&1) || rc=$?
if [ "$RELEASE_WATCH_TROWEL" = trowel ]; then
    check "a configuration that does not validate fails" is "$rc" 1
    check "and keeps the live snippet" cmp -s "$snippet" "$dir/before"
fi
rm "$dir/trowel/conf.d/10-broken.yml"
watches <<'EOF'
watches: []
EOF
release-watch trowel >/dev/null 2>&1
check "with no webhook watches it removes the snippet" test ! -e "$snippet"

echo "$checks checks, $failures failed"
[ "$failures" -eq 0 ]
