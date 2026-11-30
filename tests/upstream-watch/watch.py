#!/usr/bin/env -S python3 -I
"""Exercises bin/upstream-watch against a fake GitHub REST API on localhost, with Dagu
stubbed by a script that records each enqueue. No network, no real Dagu or token.

Usage: tests/upstream-watch/watch.py
"""
import copy
import hashlib
import http.server
import json
import atexit
import os
import shutil
import subprocess
import sys
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BIN = os.environ.get("UPSTREAM_WATCH_BIN") or os.path.join(ROOT, "bin", "upstream-watch")
OP = "boblangley"

# Every case's folder goes under one scratch folder, removed at exit, pass or fail.
# UPSTREAM_WATCH_KEEP_TMP=1 keeps it for debugging and prints where it is.
TMP = tempfile.mkdtemp(prefix="uw-")
if os.environ.get("UPSTREAM_WATCH_KEEP_TMP") == "1":
    atexit.register(lambda: print(f"kept test folders in {TMP}", file=sys.stderr))
else:
    atexit.register(shutil.rmtree, TMP)


class Fake(http.server.BaseHTTPRequestHandler):
    routes = {}   # path (without query) -> body
    hits = []
    editor = None

    def do_GET(self):
        path, _, query = self.path.partition("?")
        Fake.hits.append(path)
        if path not in Fake.routes:
            self.send_response(404)
            self.end_headers()
            return
        data = Fake.routes[path]
        link = None
        if path.endswith("/timeline"):
            q = dict(p.split("=") for p in query.split("&") if "=" in p)
            page, size = int(q.get("page", 1)), int(q.get("per_page", 30))
            if page * size < len(data):
                link = f'<http://{self.headers["Host"]}{path}?per_page={size}&page={page + 1}>; rel="next"'
            data = data[(page - 1) * size:page * size]
        body = json.dumps(data).encode()
        etag = '"' + hashlib.sha256(body).hexdigest()[:16] + '"'
        if self.headers.get("If-None-Match") == etag:
            self.send_response(304)
            self.end_headers()
            return
        self.send_response(200)
        if link:
            self.send_header("Link", link)
        self.send_header("ETag", etag)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        Fake.hits.append("POST " + self.path)
        self.rfile.read(n)
        body = json.dumps({"data": {"repository": {"issueOrPullRequest": {"editor": Fake.editor}}}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=server.serve_forever, daemon=True).start()
API = f"http://127.0.0.1:{server.server_port}"

failures = 0
checks = 0


def check(what, ok):
    global failures, checks
    checks += 1
    print(("ok   " if ok else "FAIL ") + f"{case}: {what}", file=sys.stdout if ok else sys.stderr)
    if not ok:
        failures += 1


def comment(cid, login, body="hello", assoc="NONE", t="2026-11-20T00:00:00Z", updated=None):
    return {"event": "commented", "id": cid, "user": {"login": login}, "actor": {"login": login},
            "body": body, "author_association": assoc, "created_at": t,
            "updated_at": updated or t, "html_url": f"https://github.com/acme/tool/issues/7#issuecomment-{cid}"}


def event(eid, name, login, t="2026-11-20T00:00:00Z", **extra):
    return dict({"event": name, "id": eid, "actor": {"login": login}, "created_at": t}, **extra)


class Case:
    def __init__(self, name, kind="issue", author=OP):
        global case
        case = name
        self.dir = tempfile.mkdtemp(prefix=f"{name}-", dir=TMP)
        self.n = 7
        self.issue = {"number": 7, "state": "open", "html_url": f"https://github.com/acme/tool/{'pull' if kind == 'pull' else 'issues'}/7",
                      "updated_at": "2026-11-20T00:00:00Z", "closed_at": None, "body": "the report",
                      "user": {"login": author}}
        if kind == "pull":
            self.issue["pull_request"] = {"url": "x"}
        self.timeline = [comment(1, author, "opening detail")]
        self.pull = {"html_url": self.issue["html_url"], "head": {"sha": "a" * 40}, "base": {"sha": "b" * 40},
                     "mergeable_state": "clean"} if kind == "pull" else None
        self.runs = []
        self.review_comments = []
        self.statuses = []
        self.commits = {}
        self.publish()
        with open(f"{self.dir}/workspace.yml", "w") as f:
            f.write("org: acme-fork\nupstream_org: acme-up\n")
        self.env = dict(os.environ, UPSTREAM_WATCH_API=API, UPSTREAM_WATCH_TOKEN_CMD="echo test-token",
                        UPSTREAM_WATCH_WORKSPACE_CONFIG=f"{self.dir}/workspace.yml",
                        UPSTREAM_WATCHES=f"{self.dir}/upstream-watches.yml",
                        UPSTREAM_WATCH_STATE=f"{self.dir}/state",
                        UPSTREAM_WATCH_DAGU=f"{self.dir}/dagu", UPSTREAM_WATCH_DAGU_CONFIG="/dev/null",
                        UPSTREAM_WATCH_NOW="2026-11-21T00:00:00Z")
        with open(f"{self.dir}/dagu", "w") as f:
            f.write(f"""#!/usr/bin/env bash
[ -f {self.dir}/dagu-fail ] && {{ echo "Error: queue is down" >&2; exit 1; }}
while [ $# -gt 0 ]; do [ "$1" = --run-id ] && rid="$2"; shift; done
if grep -qx "$rid" {self.dir}/rids 2>/dev/null; then echo "Error: dag-run $rid already exists" >&2; exit 1; fi
echo "$rid" >> {self.dir}/rids
cat >> {self.dir}/enqueued.jsonl; echo >> {self.dir}/enqueued.jsonl
[ -f {self.dir}/dagu-crash ] && {{ rm {self.dir}/dagu-crash; kill -9 $PPID; }}
exit 0
""")
        os.chmod(f"{self.dir}/dagu", 0o755)

    def publish(self):
        base = "/repos/acme/tool"
        r = {f"{base}/issues/7": self.issue, f"{base}/issues/7/timeline": self.timeline}
        if self.pull:
            sha = self.pull["head"]["sha"]
            r[f"{base}/pulls/7"] = self.pull
            r[f"{base}/pulls/7/comments"] = self.review_comments
            r[f"{base}/commits/{sha}/check-runs"] = {"check_runs": self.runs}
            r[f"{base}/commits/{sha}/status"] = {"statuses": self.statuses}
            for s, c in self.commits.items():
                r[f"{base}/commits/{s}"] = c
        Fake.routes = copy.deepcopy(r)

    def touch(self, t="2026-11-21T00:00:00Z"):
        self.issue["updated_at"] = t
        self.publish()

    def run(self, *args, now=None):
        e = dict(self.env)
        if now:
            e["UPSTREAM_WATCH_NOW"] = now
        Fake.hits = []
        return subprocess.run([BIN, *args], capture_output=True, text=True, env=e)

    def add(self, **kw):
        return self.run("add", self.issue["html_url"], "--project", "/workspace/demo", "--operator", OP)

    def enqueued(self):
        try:
            with open(f"{self.dir}/enqueued.jsonl") as f:
                return [json.loads(l) for l in f if l.strip()]
        except FileNotFoundError:
            return []

    def state(self):
        with open(f"{self.dir}/state/acme_tool_7.json") as f:
            return json.load(f)


# --- issues ------------------------------------------------------------------

c = Case("add")
c.timeline.append(comment(2, "maintainer", "earlier reply", "MEMBER"))
c.publish()
r = c.add()
check("add succeeds", r.returncode == 0)
listed = subprocess.run(["yq", "-o=json", ".", c.env["UPSTREAM_WATCHES"]], capture_output=True, text=True)
w = json.loads(listed.stdout)["watches"][0]
check("add writes the entry", w == {"url": "https://github.com/acme/tool/issues/7", "project": "/workspace/demo",
                                    "operator": OP, "added": "2026-11-21"})
check("add records the author role", c.state()["info"]["role"] == "author")
check("check accepts the list", c.run("check").returncode == 0)
r = c.run("poll")
check("existing changes are not delivered", r.returncode == 0 and c.enqueued() == [])
check("an unchanged item costs two conditional requests",
      Fake.hits == ["/repos/acme/tool/issues/7", "/repos/acme/tool/issues/7/timeline"])
check("adding twice changes nothing", "already watched" in c.add().stdout)

c = Case("reply")
c.add()
c.timeline.append(comment(3, "maintainer", "can you share a repro?", "MEMBER", "2026-11-21T00:00:00Z"))
c.touch()
r = c.run("poll")
q = c.enqueued()
check("a reply starts one run", r.returncode == 0 and len(q) == 1)
check("the run says what changed", q and "comment by @maintainer" in q[0]["CHANGES"] and "issuecomment-3" in q[0]["CHANGES"])
check("the run names the item and project", q and q[0]["URL"].endswith("/issues/7") and q[0]["PROJECT"] == "/workspace/demo"
      and q[0]["REPO"] == "acme/tool" and q[0]["NUMBER"] == "7" and q[0]["KIND"] == "issue")
c.run("poll")
check("a repeat poll starts nothing", len(c.enqueued()) == 1)
c.timeline[-1]["updated_at"] = "2026-11-21T01:00:00Z"
c.touch("2026-11-21T01:00:00Z")
c.run("poll")
q = c.enqueued()
check("an edited comment is a change", len(q) == 2 and "comment by @maintainer" in q[1]["CHANGES"])

c = Case("own")
c.add()
c.issue["body"] = "the report, with more detail"
Fake.editor = {"login": OP}
c.timeline.append(comment(3, OP, "here is the repro"))
c.timeline.append(event(40, "labeled", OP, label={"name": "bug"}))
c.touch()
c.run("poll")
check("our own activity starts nothing", c.enqueued() == [])

c = Case("batch")
c.add()
c.timeline.append(event(41, "labeled", "maintainer", label={"name": "needs repro"}))
c.timeline.append(event(42, "closed", "maintainer", state_reason="not_planned"))
c.timeline.append({"event": "cross-referenced", "actor": {"login": "someone"}, "created_at": "2026-11-21T00:00:00Z",
                   "source": {"issue": {"html_url": "https://github.com/acme/tool/pull/9"}}})
c.issue.update(state="closed", closed_at="2026-11-21T00:00:00Z")
c.issue["body"] = "the report, edited"
Fake.editor = {"login": "maintainer"}
c.touch()
c.run("poll")
q = c.enqueued()
ch = q[0]["CHANGES"] if q else ""
check("changes in one poll start one run", len(q) == 1 and q[0]["COUNT"] == "4")
check("labels, close reason, references and edits are named",
      "label added (needs repro)" in ch and "closed (not planned)" in ch and "referenced from" in ch
      and "pull/9" in ch and "description edited" in ch)

c = Case("unsafe-text")
c.add()
c.timeline.append(event(43, "labeled", "maintainer", label={"name": "$(rm -rf ~) ${HOME} `x`"}))
c.touch()
c.run("poll")
q = c.enqueued()
check("GitHub text in params has no expansion characters",
      q and not any(ch in q[0]["CHANGES"] for ch in "$`{}"))

c = Case("commenter", author="someone-else")
c.timeline = [comment(1, "someone-else", "original report"), comment(2, OP, "we see this too, with a reproduction attached")]
c.publish()
c.add()
check("add records the commenter role", c.state()["info"]["role"] == "commenter")
c.timeline.append(comment(3, "rando", "+1", "NONE", "2026-11-21T00:00:00Z"))
c.timeline.append(event(44, "assigned", "maintainer"))
c.touch()
c.run("poll")
check("others' comments and other events are skipped", c.enqueued() == [])
c.timeline.append(comment(4, "rando", f"@{OP} which version?", "NONE", "2026-11-21T00:10:00Z"))
c.timeline.append(comment(5, "rando2", "> we see this too, with a reproduction attached\nsame here", "NONE", "2026-11-21T00:10:00Z"))
c.timeline.append(comment(6, "dev", "looking at it", "COLLABORATOR", "2026-11-21T00:10:00Z"))
c.timeline.append(event(45, "labeled", "maintainer", label={"name": "confirmed"}))
c.touch("2026-11-21T00:10:00Z")
c.run("poll")
q = c.enqueued()
check("mentions, quotes, members and labels are delivered",
      len(q) == 1 and q[0]["COUNT"] == "4" and q[0]["ROLE"] == "commenter")

c = Case("first-look")
c.run("add", c.issue["html_url"], "--project", "/workspace/demo", "--operator", OP)
os.remove(f"{c.dir}/state/acme_tool_7.json")
c.timeline.append(comment(3, "maintainer", "reply", "MEMBER"))
c.touch()
r = c.run("poll")
check("a watch with no state records what is there", r.returncode == 0 and c.enqueued() == []
      and "first look" in r.stderr)

c = Case("enqueue-fails")
c.add()
c.timeline.append(comment(3, "maintainer", "reply", "MEMBER"))
c.touch()
open(f"{c.dir}/dagu-fail", "w").close()
r = c.run("poll")
check("a failed enqueue fails the poll", r.returncode == 1 and "queue is down" in r.stderr)
r = c.run("poll")
check("the same failure again is only logged", r.returncode == 0)
check("a failed run is kept to retry", c.state().get("pending"))
os.remove(f"{c.dir}/dagu-fail")
r = c.run("poll")
check("the next poll delivers it", r.returncode == 0 and len(c.enqueued()) == 1)

c = Case("interrupted")
c.add()
c.timeline.append(comment(3, "maintainer", "first", "MEMBER"))
c.touch()
open(f"{c.dir}/dagu-crash", "w").close()
r = c.run("poll")
check("a poll killed after Dagu accepts the run fails", r.returncode != 0 and len(c.enqueued()) == 1)
c.timeline.append(comment(4, "maintainer", "second", "MEMBER", "2026-11-21T00:05:00Z"))
c.touch("2026-11-21T00:05:00Z")
c.run("poll")
q = c.enqueued()
check("the next poll does not start the accepted change again", len(q) == 2
      and "issuecomment-3" not in q[1]["CHANGES"] and "issuecomment-4" in q[1]["CHANGES"])

c = Case("timeline-only")
c.add()
c.timeline.append({"event": "cross-referenced", "actor": {"login": "someone"}, "created_at": "2026-11-21T00:00:00Z",
                   "source": {"issue": {"html_url": "https://github.com/other/repo/issues/3"}}})
c.publish()  # the issue itself is unchanged
c.run("poll")
q = c.enqueued()
check("a cross-reference alone is noticed", len(q) == 1 and "other/repo/issues/3" in q[0]["CHANGES"])

c = Case("long-timeline")
for i in range(100):
    c.timeline.append(comment(200 + i, "maintainer", f"old {i}", "MEMBER"))
c.publish()
c.add()
c.timeline.append({"event": "cross-referenced", "actor": {"login": "someone"}, "created_at": "2026-11-21T00:00:00Z",
                   "source": {"issue": {"html_url": "https://github.com/other/repo/issues/4"}}})
c.publish()  # only page 2 of the timeline changes
c.run("poll")
q = c.enqueued()
check("a change on a later timeline page alone is noticed", len(q) == 1 and "other/repo/issues/4" in q[0]["CHANGES"])
c.run("poll")
check("and is reported once", len(c.enqueued()) == 1)

c = Case("full-timeline-page")
c.timeline = [comment(200 + i, "maintainer", f"old {i}", "MEMBER") for i in range(100)]
c.publish()
c.add()
c.timeline.append({"event": "cross-referenced", "actor": {"login": "someone"}, "created_at": "2026-11-21T00:00:00Z",
                   "source": {"issue": {"html_url": "https://github.com/other/repo/issues/5"}}})
c.publish()  # entry 101 starts page 2; page 1 is unchanged
c.run("poll")
q = c.enqueued()
check("an entry that starts a new timeline page is noticed", len(q) == 1 and "other/repo/issues/5" in q[0]["CHANGES"])
c.run("poll")
check("and is reported once", len(c.enqueued()) == 1)

c = Case("revert")
c.add()
Fake.editor = {"login": "maintainer"}
c.issue["body"] = "B"
c.touch("2026-11-21T00:01:00Z")
c.run("poll")
c.issue["body"] = "the report"
c.touch("2026-11-21T00:02:00Z")
c.run("poll")
check("an edit back to an earlier description is a change", len(c.enqueued()) == 2)

c = Case("short-quote", author="someone-else")
c.timeline = [comment(1, "someone-else", "it crashes"), comment(2, OP, "Ubuntu 24.04")]
c.publish()
c.add()
c.timeline.append(comment(3, "rando", "> Ubuntu 24.04\n\nDoes it happen on 26.04 too?", "NONE", "2026-11-21T00:00:00Z"))
c.touch()
c.run("poll")
check("a quote of a whole short comment of ours is a reply", len(c.enqueued()) == 1)

c = Case("many")
c.add()
for i in range(31):
    c.timeline.append(comment(100 + i, "maintainer", f"note {i}", "MEMBER", "2026-11-21T00:00:00Z"))
c.touch()
c.run("poll")
c.run("poll")
q = c.enqueued()
check("more changes than fit one run go in the next", len(q) == 2 and q[0]["COUNT"] == "30"
      and q[1]["COUNT"] == "1" and "issuecomment-130" in q[1]["CHANGES"])

c = Case("ending")
c.add()
c.issue.update(state="closed", closed_at="2026-11-21T00:00:00Z")
c.touch()
c.run("poll", now="2026-11-21T00:00:00Z")
c.timeline.append(comment(3, "maintainer", "late note", "MEMBER", "2026-11-21T06:00:00Z"))
c.touch("2026-11-21T06:00:00Z")
c.run("poll", now="2026-11-21T12:00:00Z")
check("a closed item is not polled again within a day", Fake.hits == [] and c.enqueued() == [])
c.run("poll", now="2026-11-22T00:00:00Z")
check("it is polled once a day", len(c.enqueued()) == 1)
r = c.run("poll", now="2026-12-07T00:00:00Z")
check("a closed item quiet for 14 days ends", "ended" in r.stdout and c.state().get("ended"))
c.run("poll", now="2026-12-09T00:00:00Z")
check("an ended watch is not polled", Fake.hits == [])
check("list shows it ended", "ended" in c.run("list").stdout)

c = Case("reopened")
c.add()
c.issue.update(state="closed", closed_at="2026-11-21T00:00:00Z")
c.touch()
c.run("poll", now="2026-11-21T00:00:00Z")
c.issue.update(state="open", closed_at=None)
c.timeline.append(event(46, "reopened", "maintainer", "2026-12-01T00:00:00Z"))
c.touch("2026-12-01T00:00:00Z")
c.run("poll", now="2026-12-01T00:00:00Z")
c.run("poll", now="2026-12-20T00:00:00Z")
check("a reopened item keeps its watch", len(c.enqueued()) == 1 and not c.state().get("ended"))

c = Case("remove")
c.add()
r = c.run("remove", c.issue["html_url"])
listed = subprocess.run(["yq", "-o=json", ".watches", c.env["UPSTREAM_WATCHES"]], capture_output=True, text=True)
check("remove drops the entry and state", r.returncode == 0 and json.loads(listed.stdout) == []
      and not os.path.exists(f"{c.dir}/state/acme_tool_7.json"))

c = Case("validation")
r = c.run("add", "https://github.com/acme-fork/workflows/issues/30", "--project", "/x", "--operator", OP)
check("the workspace's own organisation is refused", r.returncode == 1 and "ours" in r.stderr)
r = c.run("add", "https://github.com/Acme-Up/workflows/pull/3", "--project", "/x", "--operator", OP)
check("the organisation a fork forks is refused", r.returncode == 1 and "ours" in r.stderr)
e = dict(c.env, UPSTREAM_WATCH_WORKSPACE_CONFIG=f"{c.dir}/none.yml", ORG="acme-env")
r = subprocess.run([BIN, "add", "https://github.com/acme-env/x/issues/1", "--project", "/x", "--operator", OP],
                   capture_output=True, text=True, env=e)
check("without a workspace config, $ORG is ours", r.returncode == 1 and "ours" in r.stderr)
e.pop("ORG")
r = subprocess.run([BIN, "add", "https://github.com/acme/tool/issues/7", "--project", "/x", "--operator", OP],
                   capture_output=True, text=True, env=e)
check("with neither, nothing is added", r.returncode == 1 and "organisation" in r.stderr)

c = Case("token")
with open(f"{c.dir}/gh", "w") as f:
    f.write(f"#!/bin/sh\necho \"$*\" >> {c.dir}/gh-args\necho test-token\n")
os.chmod(f"{c.dir}/gh", 0o755)
e = dict(c.env, UPSTREAM_WATCH_TOKEN_CMD="", GH_LOGIN="acme-bot[bot]", PATH=f"{c.dir}:" + os.environ["PATH"])
r = subprocess.run([BIN, "add", c.issue["html_url"], "--project", "/x", "--operator", OP],
                   capture_output=True, text=True, env=e)
with open(f"{c.dir}/gh-args") as f:
    args = f.read().split()
check("the token is minted for $GH_LOGIN in the workspace's organisation",
      r.returncode == 0 and args == ["vault-agent-app-token", "--login", "acme-bot[bot]", "--repo", "acme-fork/workflows"])
e.pop("GH_LOGIN")
r = subprocess.run([BIN, "add", "https://github.com/acme/tool/issues/8", "--project", "/x", "--operator", OP],
                   capture_output=True, text=True, env=e)
with open(f"{c.dir}/gh-args") as f:
    args = f.read().splitlines()[-1].split()
check("without $GH_LOGIN the identity is left to gh to infer",
      args == ["vault-agent-app-token", "--repo", "acme-fork/workflows"])
r = c.run("add", "https://example.com/a/b/issues/1", "--project", "/x", "--operator", OP)
check("other URLs are refused", r.returncode == 1)
with open(c.env["UPSTREAM_WATCHES"], "w") as f:
    f.write("watches:\n  - url: https://github.com/acme/tool/issues/7\n    project: relative\n    operator: x\n")
check("a bad list fails check", c.run("check").returncode == 1)
check("a bad list fails poll", c.run("poll").returncode == 1)
os.remove(c.env["UPSTREAM_WATCHES"])
check("no list: poll does nothing", c.run("poll").returncode == 0)

# --- pull requests -------------------------------------------------------------

c = Case("pull", kind="pull")
c.runs = [{"name": "ci", "status": "completed", "conclusion": "success"}]
c.publish()
c.add()
check("add records a pull request", c.state()["info"]["kind"] == "pull")
r = c.run("poll")
check("an unchanged pull request starts nothing", r.returncode == 0 and c.enqueued() == [])
c.timeline.append({"event": "reviewed", "id": 90, "user": {"login": "maintainer"}, "state": "changes_requested",
                   "submitted_at": "2026-11-21T00:00:00Z", "html_url": "https://github.com/acme/tool/pull/7#pullrequestreview-90",
                   "author_association": "MEMBER"})
c.review_comments.append({"id": 91, "user": {"login": "maintainer"}, "body": "rename this", "author_association": "MEMBER",
                          "created_at": "2026-11-21T00:00:00Z", "updated_at": "2026-11-21T00:00:00Z",
                          "html_url": "https://github.com/acme/tool/pull/7#discussion_r91"})
c.touch()
c.run("poll")
q = c.enqueued()
check("a review and its comment start one run", len(q) == 1 and "review (changes requested) by @maintainer" in q[0]["CHANGES"]
      and "review comment by @maintainer" in q[0]["CHANGES"] and q[0]["KIND"] == "pull")
# Someone else pushes; checks run, one fails; then a conflict
new = "c" * 40
c.pull["head"]["sha"] = new
c.commits[new] = {"author": {"login": OP}, "committer": {"login": "maintainer"}}
c.runs = [{"name": "ci", "status": "in_progress", "conclusion": None}]
c.touch("2026-11-21T01:00:00Z")
open(f"{c.dir}/dagu-fail", "w").close()
c.run("poll")
os.remove(f"{c.dir}/dagu-fail")
c.run("poll")
q = c.enqueued()
check("a push by someone else is a change, with checks still running, even after a failed run", len(q) == 2
      and "new commits on the head branch (ccccccc) by @maintainer" in q[1]["CHANGES"] and "checks" not in q[1]["CHANGES"])
c.runs = [{"name": "ci", "status": "completed", "conclusion": "failure"},
          {"name": "lint", "status": "completed", "conclusion": "success"}]
c.statuses = [{"context": "deploy", "state": "error"}]
c.publish()
c.run("poll")
q = c.enqueued()
check("finished checks are one change, found without the issue changing", len(q) == 3
      and "checks finished (1 passed, 2 not (ci, deploy))" in q[2]["CHANGES"])
c.run("poll")
check("finished checks are reported once", len(c.enqueued()) == 3)
c.pull["mergeable_state"] = "dirty"
c.touch("2026-11-21T02:00:00Z")
c.run("poll")
q = c.enqueued()
check("a merge conflict is a change", len(q) == 4 and "merge conflict" in q[3]["CHANGES"])
mine = "d" * 40
c.pull["head"]["sha"] = mine
c.pull["mergeable_state"] = "clean"
c.commits[mine] = {"author": {"login": "maintainer"}, "committer": {"login": OP}}
c.runs = []
c.statuses = []
c.touch("2026-11-21T03:00:00Z")
c.run("poll")
check("our own push, even of someone else's commit, starts nothing", len(c.enqueued()) == 4)
c.statuses = [{"context": "deploy", "state": "pending"}]
c.runs = [{"name": "ci", "status": "completed", "conclusion": "success"}]
c.publish()
c.run("poll")
c.statuses = [{"context": "deploy", "state": "success"}]
c.publish()  # only the commit status changes
c.run("poll")
q = c.enqueued()
check("a commit status alone is noticed", len(q) == 5 and "checks finished (2 passed, 0 not)" in q[4]["CHANGES"])
c.timeline.append(event(92, "merged", "maintainer", "2026-11-21T04:00:00Z"))
c.timeline.append(event(93, "closed", "maintainer", "2026-11-21T04:00:00Z"))
c.issue.update(state="closed", closed_at="2026-11-21T04:00:00Z")
c.touch("2026-11-21T04:00:00Z")
c.run("poll")
q = c.enqueued()
check("a merge is a change", len(q) == 6 and "merged by @maintainer" in q[5]["CHANGES"])
r = c.run("poll", now="2026-12-06T00:00:00Z")
check("a merged pull request quiet for 14 days ends", c.state().get("ended"))

c = Case("mixed-overflow", kind="pull")
c.add()
for i in range(30):
    c.timeline.append(comment(300 + i, "maintainer", f"note {i}", "MEMBER", "2026-11-21T00:00:00Z"))
c.pull["head"]["sha"] = "e" * 40
c.commits["e" * 40] = {"author": {"login": "maintainer"}, "committer": {"login": "maintainer"}}
c.issue["body"] = "edited by them"
Fake.editor = {"login": "maintainer"}
c.touch()
c.run("poll")
c.run("poll")
c.run("poll")
q = c.enqueued()
rest = q[1]["CHANGES"] if len(q) > 1 else ""
check("a push and an edit beyond one run are delivered in the next", len(q) == 2 and q[0]["COUNT"] == "30"
      and "new commits on the head branch" in rest and "description edited" in rest)

server.shutdown()
print(f"{checks - failures}/{checks} checks passed")
sys.exit(1 if failures else 0)
