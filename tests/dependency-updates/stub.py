#!/usr/bin/env python3
"""Redirect yq's system App config to a fixture. Other tools answer from $DU_FIXTURE
and log each call to $DU_LOG."""
import json
import os
import subprocess
import sys

name, args = os.path.basename(sys.argv[0]), sys.argv[1:]
if name == "yq":
    if args[-1] == "/etc/gh-vault-agent-app-token/config.yml":
        args[-1] = os.environ["DU_APP_CONFIG"]
    os.execv(os.environ["DU_REAL_YQ"], ["yq", *args])

fx = json.load(open(os.environ["DU_FIXTURE"]))
stdin = "" if sys.stdin.isatty() else sys.stdin.read()
with open(os.environ["DU_LOG"], "a") as log:
    print(json.dumps({"tool": name, "args": args, "stdin": stdin,
                      "repo": os.environ.get("GH_REPO"), "thread": os.environ.get("T3CODE_THREAD_ID"),
                      "operator_env": os.environ.get("OPERATOR"),
                      "legacy_operator_env": os.environ.get("GIT_OPERATOR")}), file=log)


def out(value):
    print(value if isinstance(value, str) else json.dumps(value))
    sys.exit(0)


def counter(key):
    """How many times this key was asked for before, kept beside the log."""
    path = os.environ["DU_LOG"] + "." + key
    n = int(open(path).read()) if os.path.exists(path) else 0
    open(path, "w").write(str(n + 1))
    return n


RUN = {"pass": ("completed", "success"), "fail": ("completed", "failure"),
       "skipping": ("completed", "skipped"), "pending": ("in_progress", None)}
repo = os.environ.get("GH_REPO", "")
if name == "gh":
    if args[:2] == ["pr", "list"]:
        out(fx["prs"].get(repo, []))
    if args[0] == "api":
        path = next(a for a in args[1:] if a.startswith("repos/"))
        if "/check-runs" in path:
            sha = path.split("/commits/")[1].split("/")[0]
            if sha in fx.get("check_run_pages", {}):
                out([{"check_runs": page} for page in fx["check_run_pages"][sha]])
            buckets = fx["checks"].get(sha) or []
            out([{"check_runs": [{"status": RUN[b][0], "conclusion": RUN[b][1]} for b in buckets]}])
        if "/actions/runs?" in path:
            if error := fx.get("workflow_run_error"):
                sys.exit(error)
            sha = path.split("head_sha=")[1].split("&")[0]
            out([{"workflow_runs": page} for page in fx["workflow_run_pages"][sha]])
        if path.split("?")[0].endswith("/status"):
            states = fx.get("statuses", [])  # each context's latest state
            agg = ("failure" if {"failure", "error"} & set(states) else
                   "pending" if "pending" in states or not states else "success")
            out([{"total_count": len(states), "state": fx.get("status_aggregate", agg),
                  "statuses": [{"state": st} for st in fx.get("statuses_listed", states)]}])
        if "/commits/" in path:
            out(fx["commit_date"])
        if path.endswith("/reviews"):
            out([fx.get("reviews_after_wait", fx["reviews"]) if os.path.exists(os.environ["DU_LOG"] + ".wait")
                 else fx["reviews"]])
        if "/compare/" in path:
            out({"status": fx.get("compare_map", {}).get(path.split("/compare/")[1], fx["compare"])})
        if "/git/ref/" in path:
            out({"object": {"sha": fx.get("base_tip", fx["base_sha"])}})
        if "/git/refs/" in path:
            if fx["patch"] == "ok":
                out({"object": {"sha": args[-3][4:]}})
            if fx["patch"] == "rules":
                print('{"message":"Repository rule violations found","status":"422"}')
                sys.exit(1)
            if fx["patch"] in ("review", "reviews"):
                count = "1 review" if fx["patch"] == "review" else "2 reviews"
                out_message = f"Repository rule violations found\n\n{count} requesting changes and 1 approving review by reviewers with write access.\n\n"
                print(json.dumps({"message": out_message, "status": "422"}))
                print(f"gh: {out_message} (HTTP 422)", file=sys.stderr)
                sys.exit(1)
            print('{"message":"Update is not a fast forward","status":"422"}')
            sys.exit(1)
        if "/pulls/" in path:
            seq = fx.get("pull_seq")
            out(seq[min(counter("pull"), len(seq) - 1)] if seq else fx["pull"])
    sys.exit(f"stub gh: unexpected {args}")
if name == "dagu":
    if args[-1].endswith("dependency-updates-merge.yml"):
        # Run the merge workflow's step as Dagu would: with the automation identity
        params = json.loads(stdin)
        run_id = args[args.index("--run-id") + 1]
        env = dict(os.environ, OPERATOR="automation", DAG_RUN_ID=run_id)
        subprocess.run([os.environ["DU_BIN"], "merge-run", params["URL"], params["HEAD"], params["BASE"],
                        params["BASE_SHA"]], env=env)
    sys.exit(0)
if name == "t3":
    if args[:2] == ["thread", "show"]:
        if args[2] in fx.get("gone", []):
            print(f"Thread {args[2]} is no longer available.", file=sys.stderr)
            sys.exit(1)
        if fx.get("t3_down"):
            print("connect ECONNREFUSED", file=sys.stderr)
            sys.exit(1)
        provider = fx.get("providers", {}).get(args[2], "antigravity")
        out({"thread": {"threadId": args[2], "providerInstanceId": provider, "status": "idle",
                        "settled": args[2] in fx.get("settled", []) or
                        (fx.get("settle_after_wait") and os.path.exists(os.environ["DU_LOG"] + ".wait")),
                        "archived": fx.get("archive_after_wait", False) and
                        os.path.exists(os.environ["DU_LOG"] + ".wait")},
             "messages": fx.get("messages", [])})
    if args[:2] == ["thread", "list"]:
        if args[args.index("--project") + 1] in fx.get("no_projects", []):
            print(f"No T3 Code project matches '{args[3]}'. Pass a project id or a path inside a project.")
            sys.exit(0)
        out(fx.get("t3_list", []))
    sys.exit(f"stub t3: unexpected {args}")
if name == "t3-thread-start":
    if fx.get("start_fails"):
        print("t3-thread-start: t3 thread start timed out", file=sys.stderr)
        sys.exit(1)
    tid = args[args.index("--thread-id") + 1] if "--thread-id" in args else fx["thread"]
    out(f"THREAD_ID={tid}\nLINK=t3://thread/{tid}\nCREATED=true")
if name == "t3-thread-wait":
    counter("wait")
    result = fx.get("wait", "ok")
    if result == "ok":
        out("STATUS=completed")
    if diagnostic := fx.get("wait_diagnostic"):
        print(diagnostic, file=sys.stderr)
    status = fx.get("wait_timeout_status", "waiting")
    message = {
        "ended": "ended failed: boom",
        "cancelled": "ended cancelled:",
        "error": "t3 thread show failed 3 times in a row",
        "timeout": f"still {status} after {os.environ['T3_THREAD_WAIT_TIMEOUT']}s",
    }[result]
    print(f"thread {args[0]} {message}", file=sys.stderr)
    sys.exit(1)
if name == "t3-thread-bot":
    if fx.get("bot_fails") == (args[0] == "check" and "check" or "thread"):
        print("t3-thread-bot: no token for the workflow", file=sys.stderr)
        sys.exit(1)
    out("")
sys.exit(f"stub: unknown tool {name}")
