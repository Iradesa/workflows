#!/usr/bin/env python3
"""T3 command fixture for the upstream-watch delivery test."""

import json
import sys
from pathlib import Path


root = Path(__file__).resolve().parent.parent
threads_file = root / "threads.json"
threads = json.loads(threads_file.read_text())
resource, command, *args = sys.argv[1:]
assert resource == "thread", sys.argv

if command == "list":
    project = args[args.index("--project") + 1]
    print(json.dumps([thread for thread in threads.values() if thread["project"] == project]))
elif command == "show":
    if args[0] not in threads:
        sys.exit(1)
    print(json.dumps({"thread": threads[args[0]], "messages": []}))
elif command in ("start", "send"):
    assert args[-1] == "-", sys.argv
    if command == "start":
        tid = "generated-thread"
        assert tid not in threads, sys.argv
        threads[tid] = {"threadId": tid, "title": args[args.index("--title") + 1],
                        "project": args[-2], "status": "completed", "link": "fixture"}
        threads_file.write_text(json.dumps(threads))
        print(json.dumps({"thread": threads[tid]}))
    else:
        tid = args[0]
        assert tid in threads, sys.argv
    with (root / "deliveries.jsonl").open("a") as log:
        print(json.dumps([command, tid, sys.stdin.read()]), file=log)
else:
    raise AssertionError(sys.argv)
