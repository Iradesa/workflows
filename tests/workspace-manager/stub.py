#!/usr/bin/env python3
"""One stub for t3, t3-thread-start, t3-thread-bot, notify-send and dagu, chosen by the name
it is called as. It answers from $WM_FIXTURE and logs each call to $WM_LOG."""
import json
import os
import sys

name, args = os.path.basename(sys.argv[0]), sys.argv[1:]
fx = json.load(open(os.environ["WM_FIXTURE"]))
stdin = "" if sys.stdin.isatty() else sys.stdin.read()
with open(os.environ["WM_LOG"], "a") as log:
    print(json.dumps({"tool": name, "args": args, "stdin": stdin,
                      "thread": os.environ.get("T3CODE_THREAD_ID"),
                      "operator_env": os.environ.get("OPERATOR"),
                      "legacy_operator_env": os.environ.get("GIT_OPERATOR")}), file=log)

if name == "t3" and args[:2] == ["thread", "show"]:
    thread = fx.get("threads", {}).get(args[2])
    if thread is None:
        print(f"Thread {args[2]} is no longer available.", file=sys.stderr)
        sys.exit(1)
    print(json.dumps({"thread": thread}))
elif name == "t3" and args[:2] == ["thread", "list"]:
    print(json.dumps({"threads": fx.get("list", [])}))
elif name == "t3-thread-bot":
    if fx.get("bot_fails"):
        print("t3-thread-bot: no token for the workflow", file=sys.stderr)
        sys.exit(1)
    if args == ["check"]:
        print("SIGNED_BY=the-signer")
elif name == "t3-thread-start":
    if fx.get("start_fails"):
        print("t3 timed out", file=sys.stderr)
        sys.exit(1)
    print(f"THREAD_ID={fx['new_thread']}\nLINK=t3://{fx['new_thread']}\nCREATED=1")
