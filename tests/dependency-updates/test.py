#!/usr/bin/env -S python3 -I
"""Exercises bin/dependency-updates with gh, Dagu, T3 and t3-thread-bot stubbed.

Usage: tests/dependency-updates/test.py
"""
import copy
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
from unittest.mock import patch as mock_patch

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
BIN = os.path.join(ROOT, "bin", "dependency-updates")
REPO = "TheLangleys/example"
A, B, C, D, E = "a" * 40, "b" * 40, "c" * 40, "d" * 40, "e" * 40
OLD = "2000-01-01T00:00:00Z"
NOW = "2999-01-01T00:00:00Z"
APP_CONFIG = """harnesses:
  antigravity: langley-gemini[bot]
  claude: langley-claude[bot]
apps:
  langley-gemini[bot]:
    app_id: 1
  langley-claude[bot]:
    app_id: 2
"""

BASE = {
    "prs": {REPO: [
        {"number": 7, "headRefOid": B, "url": f"https://github.com/{REPO}/pull/7"},
        {"number": 5, "headRefOid": A, "url": f"https://github.com/{REPO}/pull/5"},
    ]},
    "checks": {A: ["pass", "fail"], B: ["pass"]},
    "commit_date": OLD,
    "thread": "thread-1",
    "pull": {"user": {"login": "renovate[bot]"}, "state": "open", "merged": False,
             "head": {"sha": A, "repo": {"full_name": REPO}}, "base": {"ref": "main"}},
    "reviews": [{"user": {"login": "langley-gemini[bot]"}, "state": "APPROVED", "commit_id": A,
                 "submitted_at": "2026-01-01T00:00:00Z"}],
    "compare": "ahead",
    "patch": "ok",
    "base_sha": D,
}

tmp = tempfile.mkdtemp()
stubs = os.path.join(tmp, "bin")
os.mkdir(stubs)
for tool in ("gh", "dagu", "t3", "t3-thread-start", "t3-thread-wait", "t3-thread-bot", "yq"):
    os.symlink(os.path.join(HERE, "stub.py"), os.path.join(stubs, tool))
config = os.path.join(tmp, "config.yml")
with open(config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}]\n")
failures = []


def run(args, fixture, stdin="", env_extra=None, *, app_config=APP_CONFIG):
    fx_path, log_path = os.path.join(tmp, "fixture.json"), os.path.join(tmp, "log.jsonl")
    app_path = os.path.join(tmp, "github-apps.yml")
    if app_config is not None:
        with open(app_path, "w") as f:
            f.write(app_config)
    elif os.path.exists(app_path):
        os.remove(app_path)
    with open(fx_path, "w") as f:
        json.dump(fixture, f)
    open(log_path, "w").close()
    for name in os.listdir(tmp):  # the stub's call counters start again with each run
        if name.startswith("log.jsonl."):
            os.remove(os.path.join(tmp, name))
    env = {
        "PATH": f"{stubs}:/usr/bin:/bin", "HOME": tmp, "DU_FIXTURE": fx_path, "DU_LOG": log_path,
        "DU_BIN": BIN, "DEPENDENCY_UPDATES_CONFIG": config,
        "DU_APP_CONFIG": app_path, "DU_REAL_YQ": shutil.which("yq"),
        "DEPENDENCY_UPDATES_STATE": os.path.join(tmp, "state"),
        "DEPENDENCY_UPDATES_POLL": "0.05",
        "DEPENDENCY_UPDATES_T3": os.path.join(stubs, "t3"), "DEPENDENCY_UPDATES_SLOT_POLL": "0.05",
        "DEPENDENCY_UPDATES_THREAD_WAIT": "1",
        "BROAM_HOOK_CONFIG": "/dev/null",  # tests/broam has the cases with Broam
    }
    env.update(env_extra or {})
    p = subprocess.run([BIN, *args], input=stdin, capture_output=True, text=True, env=env)
    calls = [json.loads(line) for line in open(log_path)]
    return p, calls


def check(name, ok, detail=""):
    print(f"{'ok  ' if ok else 'FAIL'} {name}")
    if not ok:
        failures.append(name)
        print(f"     {detail}")


def tools(calls, name):
    return [c for c in calls if c["tool"] == name]


def saved(number=5, repo=REPO):
    with open(os.path.join(tmp, "state", "repos", repo.replace("/", "__") + ".json")) as f:
        return json.load(f).get(str(number), {})


snippet = runpy.run_path(BIN)["snippet"]
with mock_patch.dict(snippet.__globals__, workspace=lambda: "homelab"):
    text = snippet({"repos": [REPO, "thelangleys/second", "Demo.Org/example"]})
check("Trowel subscribes once per normalized owner",
      text.count("subject: github.thelangleys.*.workflow_run.completed") == 1
      and text.count("name: homelab-dependency-updates-thelangleys") == 1
      and "subject: github.demo_dot_org.*.workflow_run.completed" in text
      and text.count("subject:") == 2, text)

lower_config = os.path.join(tmp, "lower.yml")
with open(lower_config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO.lower()}]\n")
p, calls = run(["event"], BASE, json.dumps({"REPO": REPO, "BRANCH": "renovate/foo"}),
               {"DEPENDENCY_UPDATES_CONFIG": lower_config})
check("a mixed-case event queues the configured spelling",
      p.returncode == 0 and json.loads(tools(calls, "dagu")[0]["stdin"]) == {"REPO": REPO.lower()}, calls)
with open(lower_config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}, {REPO.lower()}]\n")
p, calls = run(["catch-up"], BASE, env_extra={"DEPENDENCY_UPDATES_CONFIG": lower_config})
check("case variants cannot assign one repository twice",
      p.returncode != 0 and "duplicate repository" in p.stderr, p.stderr)
p, calls = run(["event"], BASE, json.dumps({"REPO": REPO, "BRANCH": "renovate/foo"}))
check("event queues a listed repository's Renovate branch",
      p.returncode == 0 and json.loads(tools(calls, "dagu")[0]["stdin"]) == {"REPO": REPO}, p.stderr)
for label, ev in (("another branch", {"REPO": REPO, "BRANCH": "main"}),
                  ("an unlisted repository", {"REPO": "TheLangleys/other", "BRANCH": "renovate/foo"})):
    p, calls = run(["event"], BASE, json.dumps(ev))
    check(f"event ignores {label}", p.returncode == 0 and not tools(calls, "dagu"), calls)
p, calls = run(["event"], BASE, json.dumps({"REPO": REPO, "BRANCH": "renovate/foo"}),
               {"DEPENDENCY_UPDATES_CONFIG": os.path.join(tmp, "missing.yml")})
check("event does nothing without a config", p.returncode == 0 and not calls, calls)

# -- handle ------------------------------------------------------------------------------
p, calls = run(["handle", REPO.lower()], BASE, env_extra={"OPERATOR": "automation", "GIT_OPERATOR": "automation"})
start = tools(calls, "t3-thread-start")
check("handle reviews the lowest-numbered ready update",
      p.returncode == 0 and len(start) == 1 and any(f"{REPO}#5" in a for a in start[0]["args"]), p.stdout + p.stderr)
check("the first message names the skill and the reviewer role",
      start and "SKILL.md" in start[0]["stdin"] and "You are its reviewer" in start[0]["stdin"], start)
check("the initial message assigns re-review of the current head",
      start and "re-review of the current head yourself" in start[0]["stdin"], start)
check("the reviewer is neon at medium effort on antigravity",
      start and start[0]["args"][start[0]["args"].index("--provider") + 1] == "antigravity"
      and start[0]["args"][start[0]["args"].index("--model") + 1] == "gemini-4-neon"
      and "thought_level=medium" in start[0]["args"], start)
check("the workflow checks its token before it starts the thread, then gives the thread its agent's bot",
      [c["args"] for c in calls if c["tool"] in ("t3-thread-bot", "t3-thread-start")]
      == [["check", REPO.split("/")[0]], start[0]["args"], ["thread-1", "antigravity"]], calls)
check("the first message names the operator to contact", "operator to contact is someone" in start[0]["stdin"], start)
check("it waits for the thread", len(tools(calls, "t3-thread-wait")) == 1, calls)
check("a new thread's title carries its head",
      start and any(a.startswith(f"Renovate: {REPO}#5 at {A[:7]} (") for a in start[0]["args"]), start)
check("a new thread is never found by title",
      start and "--no-reuse-by-title" in start[0]["args"] and "--thread-id" not in start[0]["args"], start)
check("it queues the repository again for the other update", len(tools(calls, "dagu")) == 1, calls)

p, calls = run(["handle", REPO], BASE)
start = tools(calls, "t3-thread-start")
check("a reviewed head is not reviewed again; the next update is",
      len(start) == 1 and any(f"{REPO}#7" in a for a in start[0]["args"]) and not tools(calls, "dagu"), start)

moved = copy.deepcopy(BASE)
moved["prs"][REPO][1]["headRefOid"] = C
p, calls = run(["handle", REPO], moved)
start = tools(calls, "t3-thread-start")
check("the follow-up assigns re-review of the current head",
      start and "re-review of the current head yourself" in start[0]["stdin"], start)
check("a new head messages the saved thread as a new head",
      len(start) == 1 and "new head" in start[0]["stdin"] and "--send-message-if-exists" in start[0]["args"]
      and start[0]["args"][start[0]["args"].index("--thread-id") + 1] == "thread-1", start)

p, calls = run(["handle", REPO], moved)
check("with every head reviewed, nothing starts", "nothing ready" in p.stdout and not tools(calls, "t3-thread-start"), p.stdout)

shutil.rmtree(os.path.join(tmp, "state"))
pending = copy.deepcopy(BASE)
pending["checks"][A] = ["pass", "pending"]
pending["checks"][B] = ["pass"]
pending["statuses"] = ["failure"]
p, calls = run(["handle", REPO], pending)
check("a failed status with no pending one is ready", len(tools(calls, "t3-thread-start")) == 1, p.stdout + p.stderr)
shutil.rmtree(os.path.join(tmp, "state"))
pending["statuses"] = ["failure", "pending"]
p, calls = run(["handle", REPO], pending)
check("a failed status does not hide a pending one", "nothing ready" in p.stdout, p.stdout + p.stderr)
pending["checks"][B] = None
pending["commit_date"] = NOW
pending["statuses"] = []
p, calls = run(["handle", REPO], pending)
check("pending checks, and no checks on a new head, are not ready",
      "nothing ready" in p.stdout and not tools(calls, "t3-thread-start"), p.stdout + p.stderr)
pending["commit_date"] = OLD
p, calls = run(["handle", REPO], pending)
start = tools(calls, "t3-thread-start")
check("an old head with no checks is ready: the repository has no CI",
      len(start) == 1 and any(f"{REPO}#7" in a for a in start[0]["args"]), p.stdout + p.stderr)

p, calls = run(["handle", "TheLangleys/other"], BASE)
check("handle ignores an unlisted repository", p.returncode == 0 and not calls, calls)

shutil.rmtree(os.path.join(tmp, "state"))
late = copy.deepcopy(BASE)
late["wait"] = "timeout"
p, calls = run(["handle", REPO], late)
check("a wait that times out fails the run and queues nothing",
      p.returncode == 1 and len(tools(calls, "t3-thread-start")) == 1 and not tools(calls, "dagu")
      and saved().get("open"), p.stderr)
p, calls = run(["handle", REPO], late)
check("a repeated timeout defers work and keeps the same review slot",
      p.returncode == 0 and "review is still pending" in p.stderr and saved().get("open")
      and not tools(calls, "t3-thread-start") and not tools(calls, "dagu")
      and len(tools(calls, "t3-thread-wait")) == 1, p.stderr)
with_diagnostic = dict(late, wait_timeout_status="running", wait_diagnostic="connect ECONNREFUSED")
p, calls = run(["handle", REPO], with_diagnostic)
check("a recovered T3 read error before the timeout still defers work",
      p.returncode == 0 and "review is still pending" in p.stderr and saved().get("open")
      and not tools(calls, "t3-thread-start") and not tools(calls, "dagu"), p.stderr)
without_status = dict(late, wait_timeout_status="unknown")
p, calls = run(["handle", REPO], without_status)
check("a timeout before the helper gets a status still defers work",
      p.returncode == 0 and "review is still pending" in p.stderr and saved().get("open")
      and not tools(calls, "t3-thread-start") and not tools(calls, "dagu"), p.stderr)
late["wait"] = "error"
p, calls = run(["handle", REPO], late)
check("a T3 read error after a timeout still fails",
      p.returncode == 1 and "show failed" in p.stderr and saved().get("open")
      and not tools(calls, "t3-thread-start"), p.stderr)
late["wait"] = "ended"
p, calls = run(["handle", REPO], late)
late["wait"] = "timeout"
p2, calls2 = run(["handle", REPO], late)
start = tools(calls2, "t3-thread-start")
check("a thread that failed is sent its head again with a fresh timeout alert",
      p.returncode == p2.returncode == 1 and len(start) == 1
      and any(f"{REPO}#5" in a for a in start[0]["args"]), calls2)

shutil.rmtree(os.path.join(tmp, "state"))
late["wait"] = "timeout"
p, calls = run(["handle", REPO], late)
other = copy.deepcopy(BASE)
other["prs"]["TheLangleys/second"] = [{"number": 1, "headRefOid": C, "url": "https://github.com/TheLangleys/second/pull/1"}]
other["checks"][C] = ["pass"]
other["wait"] = "timeout"
with open(config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}, TheLangleys/second]\n")
p, calls = run(["handle", "TheLangleys/second"], other)
check("an open thread in another repository holds back a new review",
      p.returncode == 0 and not tools(calls, "t3-thread-start") and saved().get("open"), calls)
closed = copy.deepcopy(other)
closed["prs"][REPO] = []
p, calls = run(["handle", REPO], closed)
check("closing the pull request does not drop its open thread",
      p.returncode == 0 and len(tools(calls, "t3-thread-wait")) == 1 and saved().get("open"), calls)
closed["wait"] = "ok"
p, calls = run(["handle", "TheLangleys/second"], closed)
check("once the open thread finishes, the next review starts",
      p.returncode == 0 and len(tools(calls, "t3-thread-start")) == 1, p.stdout + p.stderr)
with open(config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}]\n")


# -- projects ----------------------------------------------------------------------------
def project_of(start):
    return start["args"][start["args"].index("--project") + 1]


def configure(text):
    with open(config, "w") as f:
        f.write(text)


shutil.rmtree(os.path.join(tmp, "state"))
configure(f"operator: someone\nrepos:\n  {REPO}: /workspace/example/example\n  TheLangleys/second:\n"
          "project: /workspace/fallback\n")
p, calls = run(["handle", REPO], BASE)
start = tools(calls, "t3-thread-start")
check("a mapped repository's thread opens in its own project",
      p.returncode == 0 and start and project_of(start[0]) == "/workspace/example/example", p.stdout + p.stderr)
p, calls = run(["handle", "TheLangleys/second"], other)
start = tools(calls, "t3-thread-start")
check("a repository mapped to nothing uses project",
      start and project_of(start[0]) == "/workspace/fallback", p.stdout + p.stderr)
configure(f"operator: someone\nrepos:\n  {REPO}:\n")
p, calls = run(["handle", REPO], BASE)
check("a repository with no project and no fallback is a configuration error",
      p.returncode == 1 and "no T3 project" in p.stderr and not calls, p.stderr)
configure(f"operator: someone\nrepos: {REPO}\n")
p, calls = run(["handle", REPO], BASE)
check("repos that is neither a map nor a list is a configuration error", p.returncode == 1 and not calls, p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
configure(f"operator: someone\nrepos:\n  {REPO}: /workspace/example/example\n")
lost = copy.deepcopy(BASE)
lost["prs"][REPO] = lost["prs"][REPO][1:]
lost["start_fails"] = True
p, calls = run(["handle", REPO], lost)
configure(f"operator: someone\nrepos:\n  {REPO}: /workspace/moved\n")
lost["start_fails"] = False
p, calls = run(["handle", REPO], lost)
listed = [c["args"] for c in tools(calls, "t3") if c["args"][:2] == ["thread", "list"]]
check("a lost launch is looked for in the project it was launched in",
      listed and listed[0][listed[0].index("--project") + 1] == "/workspace/example/example", listed)
shutil.rmtree(os.path.join(tmp, "state"))
missing = copy.deepcopy(lost)
missing["no_projects"] = ["/workspace/moved"]
p, calls = run(["handle", REPO], missing)
check("a project T3 does not have fails the run before it takes the slot",
      p.returncode == 1 and "no T3 project" in p.stderr and not tools(calls, "t3-thread-start")
      and saved() == {}, p.stderr)
configure(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}]\n")

shutil.rmtree(os.path.join(tmp, "state"))
broken = copy.deepcopy(BASE)
broken["bot_fails"] = "check"
p, calls = run(["handle", REPO], broken)
check("a workflow without its token fails before it starts a thread or takes the slot",
      p.returncode == 1 and "no token" in p.stderr and not tools(calls, "t3-thread-start") and saved() == {}, p.stderr)
broken["bot_fails"] = "thread"
p, calls = run(["handle", REPO], broken)
check("a thread that gets no bot fails the run without queueing it again",
      p.returncode == 1 and not tools(calls, "dagu") and not tools(calls, "t3-thread-wait"), p.stderr)
p, calls = run(["handle", REPO], broken)
check("and the next run does not message the thread again",
      p.returncode == 1 and not tools(calls, "t3-thread-start"), calls)
shutil.rmtree(os.path.join(tmp, "state"))

# -- other reviewer ----------------------------------------------------------------------
def thread(tid, day, number=5, **extra):
    return {"threadId": tid, "title": f"Renovate: {REPO}#{number} at {A[:7]} (0000{day})",
            "createdAt": f"2026-01-0{day}T00:00:00.000Z", "providerInstanceId": "antigravity",
            "settled": False, **extra}


def other_reviewer(threads, me="me", url=f"https://github.com/{REPO}/pull/5"):
    p, calls = run(["other-reviewer", url], dict(BASE, t3_list=threads),
                   env_extra={"T3CODE_THREAD_ID": me} if me else {})
    return p, p.stdout.strip(), calls


mine = thread("me", 5)
p, out, calls = other_reviewer([mine, thread("later-old", 3), thread("first", 2)], url=f"https://github.com/{REPO.lower()}/pull/5")
check("a new reviewer defers to the oldest active one for its pull request",
      p.returncode == 0 and out == "first", p.stdout + p.stderr)
check("the other reviewer is looked for in the repository's project",
      [c["args"] for c in tools(calls, "t3")] == [["thread", "list", "--project", "/workspace/example", "--json"]], calls)
p, out, calls = other_reviewer([mine, thread("newer", 6)])
check("the older of two reviewers does not give way", p.returncode == 0 and out == "", p.stdout + p.stderr)
for label, extra in (("a settled", {"settled": True}), ("an archived", {"archived": True})):
    p, out, calls = other_reviewer([mine, thread("old", 1, **extra)])
    check(f"{label} thread does not count as a reviewer", p.returncode == 0 and out == "", p.stdout + p.stderr)
p, out, calls = other_reviewer([mine, thread("codex", 1, providerInstanceId="codex"), thread("current", 2)])
check("an older active reviewer counts whichever provider it runs on",
      p.returncode == 0 and out == "codex", p.stdout + p.stderr)
p, out, calls = other_reviewer([mine, thread("old", 1, number=52)])
check("a reviewer of another pull request does not count", p.returncode == 0 and out == "", p.stdout + p.stderr)
for label, me in (("is not listed", "someone-else"), ("has no ID", None)):
    p, out, calls = other_reviewer([mine, thread("old", 1)], me=me)
    check(f"the check fails, and names no thread, when the caller {label}",
          p.returncode == 1 and out == "" and "not among the threads" in p.stderr, p.stdout + p.stderr)
p, out, calls = other_reviewer([mine], url=REPO)
check("the check needs a pull request URL", p.returncode == 1 and not calls, p.stderr)

# -- the review slot --------------------------------------------------------------------
one = copy.deepcopy(BASE)
one["prs"][REPO] = one["prs"][REPO][1:]  # #5 at A alone

one["start_fails"] = True
p, calls = run(["handle", REPO], one)
title = saved().get("launch", "")
check("a launch whose answer is lost keeps the slot, with its title recorded",
      p.returncode == 1 and saved().get("open") and title.startswith(f"Renovate: {REPO}#5 at {A[:7]} ("), saved())
one["start_fails"] = False
one["t3_list"] = [{"threadId": "thread-9", "title": title}, {"threadId": "thread-x", "title": title[:-9]}]
p, calls = run(["handle", REPO], one)
check("the next run adopts the thread that launch started, and starts no other",
      p.returncode == 0 and not tools(calls, "t3-thread-start") and saved().get("thread") == "thread-9"
      and tools(calls, "t3-thread-wait")[0]["args"] == ["thread-9"], p.stdout + p.stderr)
shutil.rmtree(os.path.join(tmp, "state"))
one["start_fails"] = True
p, calls = run(["handle", REPO], one)
one["start_fails"] = False
one["t3_list"] = []
p, calls = run(["handle", REPO], one)
check("a launch T3 never took is sent again", p.returncode == 0 and len(tools(calls, "t3-thread-start")) == 1, p.stderr)
# Through Broam it is the same request for the same head, which T3 Code runs once
hook = os.path.join(tmp, "hook.yml")
with open(hook, "w") as f:
    f.write("broam-url: http://127.0.0.1:9\ntoken: {value: t}\n")


def request_of(calls):
    [call] = tools(calls, "t3-thread-start")
    return [call["args"][call["args"].index(name) + 1] for name in ("--title", "--request-id")]


for label, broam, same in (("through Broam, as the same request", hook, True), ("without Broam, as another", "/dev/null", False)):
    shutil.rmtree(os.path.join(tmp, "state"))
    asked = []
    for one["start_fails"] in (True, True, False):
        p, calls = run(["handle", REPO], one, env_extra={"BROAM_HOOK_CONFIG": broam})
        asked.append(request_of(calls))
    check(f"a launch that T3 does not show is sent again {label}",
          p.returncode == 0 and len({tuple(a) for a in asked}) == (1 if same else 3) and "again" not in saved(), (asked, saved()))
moved = copy.deepcopy(one)
shutil.rmtree(os.path.join(tmp, "state"))
p, calls = run(["handle", REPO], dict(moved, start_fails=True), env_extra={"BROAM_HOOK_CONFIG": hook})
before = request_of(calls)
moved["prs"][REPO][0]["headRefOid"], moved["checks"][C], moved["pull"]["head"]["sha"] = C, ["pass"], C
moved["reviews"][0]["commit_id"] = C
p, calls = run(["handle", REPO], moved, env_extra={"BROAM_HOOK_CONFIG": hook})
check("another head is another request", p.returncode == 0 and request_of(calls) != before, p.stderr)
one["t3_list"] = [{"threadId": "x", "title": "t"}]

shutil.rmtree(os.path.join(tmp, "state"))
one["reviews"] = []
p, calls = run(["handle", REPO], one)
check("a finished turn with no verdict on the head keeps the slot",
      p.returncode == 1 and saved().get("open") and len(tools(calls, "t3-thread-wait")) > 1 and "no verdict" in p.stderr,
      p.stderr)
p, calls = run(["handle", REPO], one)
check("another completed turn without a verdict defers work after the first timeout",
      p.returncode == 0 and "review is still pending" in p.stderr and saved().get("open")
      and not tools(calls, "t3-thread-start") and not tools(calls, "dagu"), p.stderr)
one["reviews"] = BASE["reviews"]
p, calls = run(["handle", REPO], one)
check("a verdict on the head frees it", p.returncode == 0 and not saved().get("open")
      and saved().get("head") == A, p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
one["reviews"] = [{"user": {"login": "langley-gemini[bot]"}, "state": "COMMENTED", "commit_id": A, "body": "",
                   "submitted_at": "2026-01-01T00:00:00Z"}]
p, calls = run(["handle", REPO], one)
check("an inline reply on the head is not a verdict", p.returncode == 1 and saved().get("open"), p.stderr)
one["reviews"][0]["body"] = "Escalated: the reader failed twice"
one["reviews"][0]["user"]["login"] = "wyrd-gemini[bot]"
p, calls = run(["handle", REPO], one)
check("an escalation from another workspace's App keeps the slot",
      p.returncode == 0 and saved().get("open") and "no verdict" in p.stderr
      and "review is still pending" in p.stderr, p.stderr)
one["reviews"][0]["user"]["login"] = "langley-gemini[bot]"
p, calls = run(["handle", REPO], one)
check("an escalation review on the head frees the slot", p.returncode == 0 and not saved().get("open"), p.stderr)
one["reviews"] = BASE["reviews"]

shutil.rmtree(os.path.join(tmp, "state"))
p, calls = run(["handle", REPO], one)
newhead = copy.deepcopy(one)
newhead["prs"][REPO][0]["headRefOid"] = C
newhead["start_fails"] = True
p, calls = run(["handle", REPO], newhead)
check("a failed send of a new head keeps the slot, marked as being sent",
      p.returncode == 1 and saved().get("open") and saved().get("sending") == C and saved().get("prev_head") == A,
      saved())
newhead["start_fails"] = False
newhead["messages"] = [{"role": "user", "text": f"The pull request has a new head, {C}"}]
p, calls = run(["handle", REPO], newhead)
check("a send the thread got is waited on, not sent again",
      p.returncode == 0 and not tools(calls, "t3-thread-start") and "sending" not in saved()
      and saved().get("head") == C, p.stdout + p.stderr)
newhead["messages"] = []
for broam, count in ((hook, 1), ("/dev/null", 3)):
    shutil.rmtree(os.path.join(tmp, "state"))
    run(["handle", REPO], one)
    asked = []
    for newhead["start_fails"] in (True, True, False):
        p, calls = run(["handle", REPO], newhead, env_extra={"BROAM_HOOK_CONFIG": broam})
        asked.append(request_of(calls)[1])
    check(f"a send the thread does not show is {count} request(s)", p.returncode == 0 and len(set(asked)) == count
          and not {"again", "request"} & set(saved()), (asked, saved()))
shutil.rmtree(os.path.join(tmp, "state"))
p, calls = run(["handle", REPO], one)
newhead["start_fails"] = True
p, calls = run(["handle", REPO], newhead)
newhead["start_fails"] = False
p, calls = run(["handle", REPO], newhead)
start = tools(calls, "t3-thread-start")
check("a send the thread did not get is sent again, to the same thread",
      p.returncode == 0 and len(start) == 1 and start[0]["args"][start[0]["args"].index("--thread-id") + 1] == "thread-1"
      and C in start[0]["stdin"] and saved().get("head") == C, p.stdout + p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
one["wait"] = "timeout"
p, calls = run(["handle", REPO], one)
one["t3_down"] = True
p, calls = run(["handle", REPO], one)
check("T3 being down keeps the slot", p.returncode == 1 and saved().get("open"), p.stderr)
one["t3_down"] = False
one["gone"] = ["thread-1"]
one["thread"] = "thread-2"
one["wait"] = "ok"
p, calls = run(["handle", REPO], one)
start = tools(calls, "t3-thread-start")
check("a thread T3 no longer has frees the slot, and its head goes to a new thread",
      p.returncode == 0 and len(start) == 1 and "--thread-id" not in start[0]["args"]
      and "You are its reviewer" in start[0]["stdin"] and saved().get("thread") == "thread-2", p.stdout + p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
one["gone"] = []
one["thread"] = "thread-1"
one["wait"] = "timeout"
p, calls = run(["handle", REPO], one)
one["settled"] = ["thread-1"]
p, calls = run(["handle", REPO], one)
check("settling the thread frees the slot, and keeps its head reviewed",
      p.returncode == 0 and not tools(calls, "t3-thread-start") and not saved().get("open")
      and saved().get("head") == A and "thread" not in saved(), p.stdout + p.stderr)
shutil.rmtree(os.path.join(tmp, "state"))

# The thread is unsettled before the wait, then settles while a later queued run is cancelled.
race = copy.deepcopy(BASE)
race["prs"][REPO] = race["prs"][REPO][1:]
race["reviews"] = []
race["wait"] = "cancelled"
race["settle_after_wait"] = True
p, calls = run(["handle", REPO], race)
check("settlement during a cancelled wait frees the slot without losing the reviewed head",
      p.returncode == 0 and len(tools(calls, "t3-thread-start")) == 1 and not saved().get("open")
      and saved().get("head") == A and "thread" not in saved(), p.stdout + p.stderr)
p, calls = run(["handle", REPO], race)
check("a later handle does not start a duplicate review after settlement",
      p.returncode == 0 and not tools(calls, "t3-thread-start"), p.stdout + p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
race["settle_after_wait"] = False
race["archive_after_wait"] = True
p, calls = run(["handle", REPO], race)
check("archiving during a cancelled wait frees the slot and keeps the head",
      p.returncode == 0 and not saved().get("open") and saved().get("head") == A
      and "thread" not in saved(), p.stdout + p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
race["archive_after_wait"] = False
race["reviews_after_wait"] = BASE["reviews"]
p, calls = run(["handle", REPO], race)
check("a verdict during a cancelled wait frees the slot while the pull request remains open",
      p.returncode == 0 and not saved().get("open") and saved().get("head") == A
      and saved().get("thread") == "thread-1", p.stdout + p.stderr)
p, calls = run(["handle", REPO], race)
check("a later handle does not repeat a review with a verdict after cancellation",
      p.returncode == 0 and not tools(calls, "t3-thread-start"), p.stdout + p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
race.pop("reviews_after_wait")
race["pull"]["state"] = "closed"
p, calls = run(["handle", REPO], race)
check("a closed pull request makes a cancelled later run successful",
      p.returncode == 0 and not saved().get("open") and saved().get("head") == A, p.stdout + p.stderr)

shutil.rmtree(os.path.join(tmp, "state"))
race["pull"]["state"] = "open"
p, calls = run(["handle", REPO], race)
check("a cancelled unfinished review still fails and clears its head for retry",
      p.returncode == 1 and "ended cancelled" in p.stderr and not saved().get("open")
      and "head" not in saved() and len(tools(calls, "t3-thread-start")) == 1, p.stdout + p.stderr)
shutil.rmtree(os.path.join(tmp, "state"))

# Provider migration: saved threads from an older provider (e.g. codex) never block the slot
# or receive new heads; uncompleted heads are requeued onto the current reviewer provider.
state_file = os.path.join(tmp, "state", "repos", REPO.replace("/", "__") + ".json")
os.makedirs(os.path.dirname(state_file), exist_ok=True)
with open(state_file, "w") as f:
    json.dump({"5": {"head": A, "open": True, "repo": REPO, "thread": "old-codex"}}, f)
mig = copy.deepcopy(one)
mig["wait"] = "ok"
mig["providers"] = {"old-codex": "codex"}
mig["thread"] = "new-neon"
# An open Codex thread with only a Codex approval frees the slot and launches a fresh Antigravity thread
# (which then waits for an Antigravity/Claude verdict rather than reusing old-codex).
mig["reviews"] = [{"user": {"login": "langley-codex[bot]"}, "state": "APPROVED", "commit_id": A,
                   "submitted_at": "2026-01-01T00:00:00Z"}]
p, calls = run(["handle", REPO], mig)
start = tools(calls, "t3-thread-start")
check("an open thread from an older provider with only an old-provider approval frees the slot and launches a fresh reviewer",
      len(start) == 1 and "--thread-id" not in start[0]["args"]
      and start[0]["args"][start[0]["args"].index("--provider") + 1] == "antigravity"
      and saved().get("thread") == "new-neon", p.stdout + p.stderr)

# An open old-provider thread whose head already has a current-approver verdict frees the slot without re-reviewing.
shutil.rmtree(os.path.join(tmp, "state"))
os.makedirs(os.path.dirname(state_file), exist_ok=True)
with open(state_file, "w") as f:
    json.dump({"5": {"head": A, "open": True, "repo": REPO, "thread": "old-codex"}}, f)
mig_done = copy.deepcopy(mig)
mig_done["reviews"] = [{"user": {"login": "langley-claude[bot]"}, "state": "APPROVED", "commit_id": A,
                        "submitted_at": "2026-01-01T00:00:00Z"}]
p, calls = run(["handle", REPO], mig_done)
check("an open old-provider thread already approved by a current approver frees the slot without re-reviewing",
      p.returncode == 0 and not tools(calls, "t3-thread-start") and not saved().get("open")
      and saved().get("head") == A and "thread" not in saved(), p.stdout + p.stderr)

# If the old-provider thread is open in another repository, freeing it unblocks the current repository
# and queues the old repository for re-review on the current provider.
shutil.rmtree(os.path.join(tmp, "state"))
os.makedirs(os.path.dirname(state_file), exist_ok=True)
with open(state_file, "w") as f:
    json.dump({"5": {"head": A, "open": True, "repo": REPO, "thread": "old-codex"}}, f)
other_mig = copy.deepcopy(mig)
other_mig["prs"]["TheLangleys/second"] = [{"number": 1, "headRefOid": C,
                                           "url": "https://github.com/TheLangleys/second/pull/1"}]
other_mig["checks"][C] = ["pass"]
other_mig["reviews"] = [{"user": {"login": "langley-codex[bot]"}, "state": "APPROVED", "commit_id": A,
                         "submitted_at": "2026-01-01T00:00:00Z"},
                        {"user": {"login": "langley-gemini[bot]"}, "state": "APPROVED", "commit_id": C,
                         "submitted_at": "2026-01-01T00:00:00Z"}]
other_mig["pull_seq"] = [
    {"user": {"login": "renovate[bot]"}, "state": "open", "merged": False,
     "head": {"sha": A, "repo": {"full_name": REPO}}, "base": {"ref": "main"}},
    {"user": {"login": "renovate[bot]"}, "state": "open", "merged": False,
     "head": {"sha": C, "repo": {"full_name": "TheLangleys/second"}}, "base": {"ref": "main"}},
]
with open(config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}, TheLangleys/second]\n")
p, calls = run(["handle", "TheLangleys/second"], other_mig)
start = tools(calls, "t3-thread-start")
queued = [json.loads(c["stdin"]) for c in tools(calls, "dagu")]
check("an open old-provider thread in another repository frees the slot, unblocks the queue, and requeues its repo",
      p.returncode == 0 and len(start) == 1 and any("TheLangleys/second#1" in a for a in start[0]["args"])
      and {"REPO": REPO} in queued and not saved().get("open") and "thread" not in saved(), p.stdout + p.stderr)
with open(config, "w") as f:
    f.write(f"project: /workspace/example\noperator: someone\nrepos: [{REPO}]\n")

# A saved thread from an older provider receiving a new head starts a fresh thread instead of reusing it.
shutil.rmtree(os.path.join(tmp, "state"))
os.makedirs(os.path.dirname(state_file), exist_ok=True)
with open(state_file, "w") as f:
    json.dump({"5": {"head": A, "open": False, "repo": REPO, "thread": "old-codex"}}, f)
new_head_mig = copy.deepcopy(one)
new_head_mig["wait"] = "ok"
new_head_mig["providers"] = {"old-codex": "codex"}
new_head_mig["thread"] = "new-neon"
new_head_mig["prs"][REPO][0]["headRefOid"] = C
new_head_mig["checks"][C] = ["pass"]
new_head_mig["pull"]["head"]["sha"] = C
new_head_mig["reviews"] = [{"user": {"login": "langley-gemini[bot]"}, "state": "APPROVED", "commit_id": C,
                            "submitted_at": "2026-01-01T00:00:00Z"}]
p, calls = run(["handle", REPO], new_head_mig)
start = tools(calls, "t3-thread-start")
check("a new head for a saved thread from an older provider starts a fresh thread on the current provider",
      p.returncode == 0 and len(start) == 1 and "--thread-id" not in start[0]["args"]
      and start[0]["args"][start[0]["args"].index("--provider") + 1] == "antigravity"
      and "You are its reviewer" in start[0]["stdin"]
      and saved().get("thread") == "new-neon" and saved().get("head") == C, p.stdout + p.stderr)
shutil.rmtree(os.path.join(tmp, "state"))

# -- catch-up ----------------------------------------------------------------------------
p, calls = run(["catch-up"], BASE)
check("catch-up queues each listed repository with an open update",
      p.returncode == 0 and [json.loads(c["stdin"]) for c in tools(calls, "dagu")] == [{"REPO": REPO}], calls)

# -- merge -------------------------------------------------------------------------------
URL = f"https://github.com/{REPO}/pull/5"


def merge(fixture, head=A, base="main", base_sha=D, *, app_config=APP_CONFIG, url=URL):
    p, calls = run(["merge", url, head, base, base_sha], fixture, app_config=app_config)
    return p.returncode, p.stdout, calls


ok_fx = copy.deepcopy(BASE)
ok_fx["checks"][A] = ["pass", "skipping"]
code, out, calls = merge(ok_fx)
patch = [c for c in tools(calls, "gh") if "PATCH" in c["args"]]
check("an approved, green update merges by fast-forward",
      code == 0 and out.startswith("merged") and patch and "force=false" in patch[0]["args"]
      and patch[0]["args"][3] == f"repos/{REPO}/git/refs/heads/main", out)

mixed = copy.deepcopy(ok_fx)
mixed["pull"]["head"]["repo"]["full_name"] = REPO.lower()
code, out, calls = merge(mixed, url=URL.lower())
check("a case difference does not make the head a fork", code == 0 and out.startswith("merged"), out)
mixed["pull"]["head"]["repo"]["full_name"] = "another/example"
code, out, calls = merge(mixed)
check("a different owner still counts as a fork", "on a fork" in out and not any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

foreign_review = copy.deepcopy(ok_fx)
foreign_review["reviews"][0]["user"]["login"] = "wyrd-gemini[bot]"
code, out, calls = merge(foreign_review)
check("an approval from another workspace's App cannot merge",
      code == 4 and "no approving review from langley-gemini[bot] or langley-claude[bot]" in out
      and not any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

for label, app_config, reason in (
    ("missing App config", None, "cannot read"),
    ("malformed App config", "harnesses: [", "cannot read"),
    ("missing Claude mapping", APP_CONFIG.replace("  claude: langley-claude[bot]\n", ""), "harnesses.claude"),
    ("invalid Antigravity login", APP_CONFIG.replace("antigravity: langley-gemini[bot]", "antigravity: human"), "harnesses.antigravity"),
    ("unregistered Antigravity App", APP_CONFIG.replace("antigravity: langley-gemini[bot]", "antigravity: unknown[bot]"),
     "harnesses.antigravity must reference a login under apps"),
):
    p, calls = run(["handle", REPO], BASE, app_config=app_config)
    check(f"{label} stops handle before launching", p.returncode == 1
          and "/etc/gh-vault-agent-app-token/config.yml" in p.stderr and reason in p.stderr and not calls, p.stderr)
    code, out, calls = merge(ok_fx, app_config=app_config)
    check(f"{label} records a merge failure without calling GitHub", code == 1 and out.startswith("failed:")
          and "/etc/gh-vault-agent-app-token/config.yml" in out and reason in out and not tools(calls, "gh"), out)


def job(suite, conclusion, app="github-actions"):
    return {"name": "build", "app": {"slug": app}, "check_suite": {"id": suite},
            "status": "completed" if conclusion else "in_progress", "conclusion": conclusion}


def workflow_run(suite, workflow, conclusion, *, event="pull_request", branch="renovate/example", repository=1):
    return {"id": suite, "check_suite_id": suite, "workflow_id": workflow, "event": event,
            "head_branch": branch, "head_repository": {"id": repository},
            "created_at": f"2026-01-01T00:00:{suite:02}Z", "run_started_at": None, "run_attempt": 1,
            "status": "completed" if conclusion else "queued", "conclusion": conclusion}


rerun_fx = copy.deepcopy(ok_fx)
rerun_fx["check_run_pages"] = {A: [[job(2, "cancelled"), job(3, "success"), job(4, "success")],
                                  [job(1, "cancelled"), job(5, "skipped", "other-app")]]}
rerun_fx["workflow_run_pages"] = {A: [[workflow_run(1, 1, "cancelled"), workflow_run(4, 2, "success")],
                                     [workflow_run(3, 1, "success"), workflow_run(2, 1, "cancelled")]]}
code, out, calls = merge(rerun_fx)
check("cancelled runs superseded by a passing run of the same workflow allow the merge",
      code == 0 and out.startswith("merged") and any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

for label, change, reason in (
    ("a failing replacement job", lambda f: f["check_run_pages"][A][0].__setitem__(1, job(3, "failure")),
     "a check did not pass"),
    ("a pending replacement job", lambda f: f["check_run_pages"][A][0].__setitem__(1, job(3, None)),
     "a check is still running"),
    ("a more recent queued workflow without jobs", lambda f: f["workflow_run_pages"][A][0].append(
        workflow_run(6, 1, None)), "a check is still running"),
    ("a pending retry of the earliest run", lambda f: f["workflow_run_pages"][A][0][0].update(
        status="in_progress", conclusion=None, run_started_at="2026-01-01T00:00:06Z", run_attempt=2),
     "a check is still running"),
    ("a cancelled replacement job", lambda f: f["check_run_pages"][A][0].__setitem__(1, job(3, "cancelled")),
     "a check did not pass"),
    ("a failing job with the same name in another workflow", lambda f: f["check_run_pages"][A][0].__setitem__(
        2, job(4, "failure")), "a check did not pass"),
    ("a cancelled run of the same workflow triggered by push", lambda f: f["workflow_run_pages"][A][0].__setitem__(
        0, workflow_run(1, 1, "cancelled", event="push")), "a check did not pass"),
    ("a cancelled run of the same workflow from another branch", lambda f: f["workflow_run_pages"][A][0].__setitem__(
        0, workflow_run(1, 1, "cancelled", branch="topic")), "a check did not pass"),
    ("a cancelled run of the same workflow from a fork", lambda f: f["workflow_run_pages"][A][0].__setitem__(
        0, workflow_run(1, 1, "cancelled", repository=2)), "a check did not pass"),
    ("a failing job with the same name from a different app", lambda f: f["check_run_pages"][A][1].__setitem__(
        1, job(5, "failure", "other-app")), "a check did not pass"),
):
    fx = copy.deepcopy(rerun_fx)
    change(fx)
    code, out, calls = merge(fx)
    check(f"{label} refuses the merge", code == 4 and reason in out
          and not any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

fx = copy.deepcopy(rerun_fx)
fx["check_run_pages"][A][1][0] = job(1, "failure")
fx["check_run_pages"][A][0][1] = job(3, "skipped")
fx["workflow_run_pages"][A][0][0] = workflow_run(1, 1, "failure")
code, out, calls = merge(fx)
check("a skipped job in the current run supersedes the earlier failure",
      code == 0 and out.startswith("merged") and any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

fx = copy.deepcopy(rerun_fx)
fx["workflow_run_error"] = "gh: Resource not accessible by integration (HTTP 403)"
code, out, calls = merge(fx)
check("without Actions read access all cancelled check runs still refuse the merge",
      code == 4 and "a check did not pass" in out and not any("PATCH" in c["args"] for c in tools(calls, "gh")), out)
fx["check_run_pages"][A] = [[job(3, "success")]]
code, out, calls = merge(fx)
check("without Actions read access a passing check still allows the merge",
      code == 0 and out.startswith("merged") and any("PATCH" in c["args"] for c in tools(calls, "gh")), out)
fx["workflow_run_error"] = "gh: Not Found (HTTP 404)"
code, out, calls = merge(fx)
check("an inaccessible Actions endpoint leaves the check-run gate in place",
      code == 0 and out.startswith("merged") and any("PATCH" in c["args"] for c in tools(calls, "gh")), out)
fx["workflow_run_error"] = "gh: Bad Gateway (HTTP 502)"
code, out, calls = merge(fx)
check("an unexpected Actions read error fails the workflow",
      code == 1 and "HTTP 502" in out and not any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

cases = [
    ("a failed check refuses", lambda f: f["checks"].__setitem__(A, ["fail"]), 4, "refused"),
    ("a pending check refuses", lambda f: f["checks"].__setitem__(A, ["pending"]), 4, "refused"),
    ("another author refuses", lambda f: f["pull"]["user"].__setitem__("login", "someone"), 4, "refused"),
    ("a moved head is moved", lambda f: f["pull"]["head"].__setitem__("sha", C), 3, "moved"),
    ("a moved base is moved", lambda f: f.__setitem__("compare", "diverged"), 3, "moved"),
    ("a lost fast-forward race is moved", lambda f: f.__setitem__("patch", "notff"), 3, "moved"),
    ("an approval of another head refuses", lambda f: f["reviews"][0].__setitem__("commit_id", B), 4, "refused"),
    ("an approval from another identity refuses",
     lambda f: f["reviews"][0]["user"].__setitem__("login", "langley-automation[bot]"), 4, "refused"),
    ("a later request for changes refuses", lambda f: f["reviews"].append(
        {"user": {"login": "langley-gemini[bot]"}, "state": "CHANGES_REQUESTED", "commit_id": A,
         "submitted_at": "2026-02-01T00:00:00Z"}), 4, "refused"),
]
for label, mutate, want_code, want in cases:
    fx = copy.deepcopy(ok_fx)
    mutate(fx)
    code, out, calls = merge(fx)
    pushed = [c for c in tools(calls, "gh") if "PATCH" in c["args"]]
    check(label, code == want_code and out.startswith(want)
          and (not pushed or label.startswith("a lost")), f"{code} {out}")

fx = copy.deepcopy(ok_fx)
fx["reviews"] = [{"user": {"login": "langley-gemini[bot]"}, "state": "CHANGES_REQUESTED", "commit_id": C,
                  "submitted_at": "2026-01-01T00:00:00Z"},
                 {"user": {"login": "langley-claude[bot]"}, "state": "APPROVED", "commit_id": A,
                  "submitted_at": "2026-01-02T00:00:00Z"}]
code, out, calls = merge(fx)
check("an earlier request not enforced by GitHub permits a current-head approval", code == 0, out)
fx["patch"] = "review"
code, out, calls = merge(fx)
check("GitHub's blocking earlier request refuses without failing the workflow",
      code == 4 and "outstanding change request" in out and any("PATCH" in c["args"] for c in tools(calls, "gh")), out)

fx = copy.deepcopy(ok_fx)
fx["patch"] = "review"
code, out, calls = merge(fx)
check("a review that becomes blocking during the ref update is refused",
      code == 4 and "outstanding change request" in out and any("PATCH" in c["args"] for c in tools(calls, "gh")), out)
p, calls = run(["merge-run", URL, A, "main", D], fx, env_extra={"OPERATOR": "automation"})
check("a blocking review leaves the merge workflow step successful",
      p.returncode == 0 and p.stdout.startswith("refused") and "outstanding change request" in p.stdout, p.stdout)
fx["patch"] = "reviews"
code, out, calls = merge(fx)
check("multiple blocking reviews are refused", code == 4 and "outstanding change request" in out, out)
fx["patch"] = "rules"
code, out, calls = merge(fx)
check("an unrelated ref update failure still fails", code == 1 and "Repository rule violations" in out, out)

fx = copy.deepcopy(ok_fx)
moved_pull = copy.deepcopy(fx["pull"])
moved_pull["head"]["sha"] = C
fx["pull_seq"] = [fx["pull"], moved_pull]
code, out, calls = merge(fx)
check("a head that moves during the checks is moved, not merged",
      code == 3 and not [c for c in tools(calls, "gh") if "PATCH" in c["args"]], out)

fx = copy.deepcopy(ok_fx)
fx["checks"][A] = []
fx["commit_date"] = NOW
code, out, calls = merge(fx)
check("a head no check has started on yet is refused", code == 4 and "no check" in out, out)
fx["commit_date"] = OLD
code, out, calls = merge(fx)
check("an old head with no checks merges: the repository has no CI", code == 0, out)

fx = copy.deepcopy(ok_fx)
code, out, calls = merge(fx)
checked = [c["args"] for c in tools(calls, "gh") if any("/check-runs" in a for a in c["args"])]
check("checks are read for the approved commit", checked and any(f"/commits/{A}/" in a for a in checked[0]), checked)

p, calls = run(["merge", f"https://github.com/TheLangleys/other/pull/5", A, "main", D], ok_fx)
check("an unlisted repository is refused", p.returncode == 4 and "not listed" in p.stdout
      and not [c for c in tools(calls, "gh") if "PATCH" in c["args"]], p.stdout)

fx = copy.deepcopy(ok_fx)
fx["statuses"] = ["success", "failure"]
code, out, calls = merge(fx)
check("a failing commit status refuses", code == 4 and "did not pass" in out, out)
fx["statuses"], fx["statuses_listed"], fx["status_aggregate"] = ["success"], [], "failure"
code, out, calls = merge(fx)
check("a failing aggregate refuses, though no context on the page failed", code == 4 and "did not pass" in out, out)
fx["statuses"], fx["statuses_listed"], fx["status_aggregate"] = ["failure", "pending"], ["failure", "pending"], "failure"
code, out, calls = merge(fx)
check("a pending status refuses, though the aggregate reads failure", code == 4 and "still running" in out, out)
fx = copy.deepcopy(ok_fx)
fx["statuses"] = ["success"]
code, out, calls = merge(fx)
check("a passing commit status merges", code == 0, out)

fx = copy.deepcopy(ok_fx)
fx["pull"]["base"]["ref"] = "release"
code, out, calls = merge(fx)
check("a base other than the assessed one refuses, though the approval is on the head",
      code == 4 and "assessed against main" in out and not [c for c in tools(calls, "gh") if "PATCH" in c["args"]], out)
code, out, calls = merge(fx, base="release")
check("and the base it was assessed against must be the commit's branch too", code == 0, out)

fx = copy.deepcopy(ok_fx)
fx["base_tip"] = E
fx["compare_map"] = {f"{D}...{E}": "behind"}
code, out, calls = merge(fx)
check("a base rewound from the assessed commit refuses",
      code == 4 and "does not follow" in out and not [c for c in tools(calls, "gh") if "PATCH" in c["args"]], out)
fx["compare_map"] = {f"{D}...{E}": "ahead", f"{E}...{A}": "ahead"}
code, out, calls = merge(fx)
check("a base that moved on within the head merges", code == 0, out)
fx["compare_map"] = {f"{D}...{E}": "ahead", f"{E}...{A}": "diverged"}
code, out, calls = merge(fx)
check("a base that moved on past the head is moved", code == 3, out)

fx = copy.deepcopy(ok_fx)
retarget = copy.deepcopy(fx["pull"])
retarget["base"]["ref"] = "release"
fx["pull_seq"] = [fx["pull"], retarget]
code, out, calls = merge(fx)
check("a base retargeted during the checks refuses",
      code == 4 and "base changed" in out and not [c for c in tools(calls, "gh") if "PATCH" in c["args"]], out)

code, out, calls = merge(ok_fx, head="abc")
check("merge needs a full head", code == 1 and not calls, out)
code, out, calls = merge(ok_fx, base_sha="main")
check("merge needs the full base commit", code == 1 and not calls, out)
p, calls = run(["merge-run", URL, A, "main", D], ok_fx)
check("merge-run refuses outside the merge workflow", p.returncode == 1 and not calls, p.stderr)
p, calls = run(["merge-run", URL, A, "main", D], ok_fx,
               env_extra={"OPERATOR": "someone", "GIT_OPERATOR": "automation"})
check("the current operator takes precedence over the legacy automation selector",
      p.returncode == 1 and not calls, p.stderr)
p, calls = run(["merge-run", URL, A, "main", D], ok_fx, env_extra={"GIT_OPERATOR": "automation"})
check("merge-run still accepts the older Dagu base configuration",
      p.returncode == 0 and any("PATCH" in c["args"] for c in tools(calls, "gh")), p.stderr)

shutil.rmtree(tmp)
print(f"\n{len(failures)} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
