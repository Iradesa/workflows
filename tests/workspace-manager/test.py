#!/usr/bin/env -S python3 -I
"""Exercises bin/workspace-manager against a scratch skills repository, with T3, t3-thread-bot,
notify-send and Dagu stubbed.

Usage: tests/workspace-manager/test.py
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(os.path.dirname(os.path.dirname(HERE)), "bin", "workspace-manager")
STANDARD = "standards/references/workspace.md"
REAL_GIT = os.path.join(subprocess.check_output(["git", "--exec-path"], text=True).strip(), "git")

tmp = tempfile.mkdtemp()
stubs = os.path.join(tmp, "bin")
os.mkdir(stubs)
for tool in ("t3", "t3-thread-start", "t3-thread-bot", "notify-send", "dagu"):
    os.symlink(os.path.join(HERE, "stub.py"), os.path.join(stubs, tool))
skills = os.path.join(tmp, "skills")
state_dir = os.path.join(tmp, "state")
failures = []


def git(*args):
    return subprocess.run([REAL_GIT, "-C", skills, *args], capture_output=True, text=True, check=True).stdout.strip()


def commit(path, text):
    full = os.path.join(skills, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "a") as f:
        f.write(text + "\n")
    git("add", path)
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", text)
    return git("rev-parse", "HEAD")


def run(args, fixture=None, env_extra=None):
    fx_path, log_path = os.path.join(tmp, "fixture.json"), os.path.join(tmp, "log.jsonl")
    with open(fx_path, "w") as f:
        json.dump(fixture or {"new_thread": "thread-1", "threads": {}}, f)
    open(log_path, "w").close()
    env = {"PATH": f"{stubs}:/usr/bin:/bin", "HOME": tmp, "WM_FIXTURE": fx_path, "WM_LOG": log_path,
           "BROAM_HOOK_CONFIG": "/dev/null",  # tests/broam has the cases with Broam
           "WORKSPACE_MANAGER_SKILLS": skills, "WORKSPACE_MANAGER_STATE": state_dir,
           **(env_extra or {})}
    out = subprocess.run([BIN, *args], capture_output=True, text=True, env=env)
    calls = [json.loads(line) for line in open(log_path)]
    return out, calls


def state():
    path = os.path.join(state_dir, "standard.json")
    return json.load(open(path)) if os.path.exists(path) else {}


def set_state(value):
    with open(os.path.join(state_dir, "standard.json"), "w") as f:
        json.dump(value, f)


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name)
    if not ok:
        failures.append(name)
        print("     " + str(detail)[:2000])


def starts(calls):
    return [c for c in calls if c["tool"] == "t3-thread-start"]


os.makedirs(skills)
git("init", "-q", "-b", "main")
first = commit(STANDARD, "# Workspace")

# Without the workflow's token, no thread starts that could not commit
out, calls = run(["standard"], {"new_thread": "thread-0", "threads": {}, "bot_fails": True})
check("no token: fails before it starts a thread or records one",
      out.returncode == 1 and "no token" in out.stderr and not starts(calls) and not state(), out.stderr)

# Never reconciled: one thread reads the whole standard, and the workflow gives it its agent's bot
out, calls = run(["standard"], env_extra={"OPERATOR": "automation", "GIT_OPERATOR": "automation"})
s = starts(calls)
check("never reconciled: starts one thread", out.returncode == 0 and len(s) == 1, out.stderr)
check("never reconciled: asks for the whole standard", s and "never been reconciled" in s[0]["stdin"] and first in s[0]["stdin"])
check("never reconciled: tells the thread to settle with t3_thread_organize",
      s and '`t3_thread_organize` using `action: "settle"`' in s[0]["stdin"], s)
check("never reconciled: on Neon at high effort on Antigravity, in the /workspace project",
      s and s[0]["args"][s[0]["args"].index("--provider") + 1] == "antigravity"
      and s[0]["args"][s[0]["args"].index("--model") + 1] == "gemini-4-neon"
      and "thought_level=high" in s[0]["args"]
      and s[0]["args"][s[0]["args"].index("--project") + 1] == "/workspace", s)
check("never reconciled: checks the token before the thread starts, then gives the thread its agent's bot",
      [c["args"] for c in calls if c["tool"] in ("t3-thread-bot", "t3-thread-start")]
      == [["check"], s[0]["args"], ["thread-1", "antigravity"]], calls)
check("never reconciled: names the signer of the token as the operator to contact",
      "operator to contact is the-signer" in s[0]["stdin"], s)
check("never reconciled: records the thread and target",
      state().get("thread") == "thread-1" and state().get("target") == first and "launch" not in state(), state())

# While its thread is open, no other starts
out, calls = run(["standard"], {"threads": {"thread-1": {}}, "new_thread": "thread-2"})
check("open thread: starts no other", out.returncode == 0 and not starts(calls), out.stdout + out.stderr)
check("open thread: gives it its agent's bot again, in case that failed before",
      [c["args"] for c in calls if c["tool"] == "t3-thread-bot"] == [["thread-1", "antigravity"]], calls)
out, calls = run(["standard"], {"threads": {"thread-1": {}}, "new_thread": "thread-2", "bot_fails": True})
check("open thread that gets no bot: fails the run and keeps the thread",
      out.returncode == 1 and "no token" in out.stderr and not starts(calls) and state().get("thread") == "thread-1", out.stderr)

# Recording: only the commit the job was started for
out, _ = run(["reconciled", "HEAD~0"])
check("reconciled: takes the target by any name", out.returncode == 0 and state().get("reconciled") == first
      and "thread" not in state(), out.stderr)
set_state({"thread": "thread-1", "target": first, "started": 0, "reconciled": None})
second = commit("README.md", "unrelated")
out, _ = run(["reconciled", second])
check("reconciled: refuses another commit", out.returncode == 1 and "not the commit" in out.stderr, out.stderr)
out, _ = run(["reconciled", "nope"])
check("reconciled: refuses a name that is no commit", out.returncode == 1 and "not a commit" in out.stderr)
set_state({"reconciled": first})

# A change elsewhere in skills is recorded with no agent
out, calls = run(["standard"])
check("unchanged standard: no thread, records the new commit",
      out.returncode == 0 and not starts(calls) and state().get("reconciled") == second, out.stdout + out.stderr)
out, calls = run(["standard"])
check("current: nothing to do", out.returncode == 0 and not starts(calls) and "current" in out.stdout)

# A change to the standard starts a thread that reads the changes since the last commit
third = commit(STANDARD, "- a new rule")
out, calls = run(["standard"])
s = starts(calls)
check("changed standard: starts a thread with the commits since", len(s) == 1 and second in s[0]["stdin"]
      and third in s[0]["stdin"] and "never" not in s[0]["stdin"], out.stderr)

# A thread settled, archived or lost before it recorded: the next run starts again
for shown, label in (({"settled": True}, "settled"), ({"archived": True}, "archived"), (None, "lost")):
    set_state({"reconciled": second, "thread": "thread-1", "target": third, "started": 0})
    threads = {"thread-1": shown} if shown is not None else {}
    out, calls = run(["standard"], {"threads": threads, "new_thread": "thread-2"})
    check(f"{label} thread: starts again", len(starts(calls)) == 1 and state().get("thread") == "thread-2",
          out.stdout + out.stderr)

# A thread open for a day notifies once
import time
set_state({"reconciled": second, "thread": "thread-1", "target": third, "started": time.time() - 2 * 86400})
out, calls = run(["standard"], {"threads": {"thread-1": {}}})
check("stale thread: notifies", [c["tool"] for c in calls].count("notify-send") == 1 and not starts(calls))
out, calls = run(["standard"], {"threads": {"thread-1": {}}})
check("stale thread: notifies only once", "notify-send" not in [c["tool"] for c in calls])

# A launch whose answer is lost is adopted by its title, or started again when none began
set_state({"reconciled": second})
out, calls = run(["standard"], {"start_fails": True})
title = state().get("launch")
check("lost launch: fails and keeps the title", out.returncode == 1 and title and "thread" not in state(), state())
out, calls = run(["standard"], {"list": [{"title": title, "threadId": "thread-9"}], "threads": {"thread-9": {}}})
check("lost launch: adopts the thread by its title",
      not starts(calls) and state().get("thread") == "thread-9"
      and any(c["tool"] == "t3-thread-bot" and c["args"][0] == "thread-9" for c in calls), out.stdout + out.stderr)
set_state({"reconciled": second, "launch": "Workspace standard: x (abcdef)", "target": third, "started": 0})
out, calls = run(["standard"], {"list": [], "new_thread": "thread-3"})
check("lost launch that started nothing: starts again", len(starts(calls)) == 1 and state().get("thread") == "thread-3")
# Through Broam it is the same request for the same commit, which T3 Code runs once
with open(os.path.join(tmp, "hook.yml"), "w") as f:
    f.write("broam-url: http://127.0.0.1:9\ntoken: {value: t}\n")
through_broam = {"BROAM_HOOK_CONFIG": os.path.join(tmp, "hook.yml")}
set_state({"reconciled": first, "launch": "Workspace standard: x (abcdef)", "target": second, "started": 0})
for fails in (True, False):
    out, calls = run(["standard"], {"new_thread": "thread-3", "threads": {}, "list": [], "start_fails": fails}, through_broam)
    s = starts(calls)
    check("lost launch through Broam: asks again for the same", len(s) == 1 and second in s[0]["stdin"]
          and [s[0]["args"][s[0]["args"].index(n) + 1] for n in ("--title", "--request-id")] == ["Workspace standard: x (abcdef)"] * 2, s or out.stderr)
check("lost launch through Broam: records its thread", state().get("thread") == "thread-3" and "launch" not in state(), state())
set_state({"reconciled": second, "launch": "t", "target": third, "started": 0})
out, calls = run(["standard"], {"list": [{"title": "t", "id": "a"}, {"title": "t", "id": "b"}]})
check("lost launch with two threads: fails", out.returncode == 1 and not starts(calls), out.stderr)

# A reconciled commit no longer in main's history: the whole standard is read again
set_state({"reconciled": "0" * 40})
out, calls = run(["standard"])
s = starts(calls)
check("rewritten history: reads the whole standard", len(s) == 1 and "never been reconciled" in s[0]["stdin"], out.stderr)

# enqueue: queues the installed workflow, and does nothing before it is installed
dag = os.path.join(tmp, "standard-workspace-manager.yml")
out, calls = run(["enqueue"], env_extra={"WORKSPACE_MANAGER_STANDARD_DAG": dag})
check("enqueue: not installed yet", out.returncode == 0 and not calls, out.stderr)
open(dag, "w").close()
out, calls = run(["enqueue"], env_extra={"WORKSPACE_MANAGER_STANDARD_DAG": dag})
check("enqueue: queues the workflow", out.returncode == 0 and calls and calls[0]["tool"] == "dagu"
      and calls[0]["args"][-1] == dag, calls)

shutil.rmtree(tmp)
if failures:
    print(f"FAILED: {len(failures)} checks", file=sys.stderr)
    sys.exit(1)
print("PASSED")
