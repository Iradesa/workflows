#!/usr/bin/env python3
"""A caller of bounded-run with a stdout it controls, for tests/bounded-run/bounded-run.sh.

Usage: caller.py MODE ARGS...  (ARGS: bounded-run's own)
  closed        stdout is a pipe whose read end is already closed
  stalled       stdout is a pipe nobody reads
  stalled-term  as stalled, and SIGTERM to bounded-run after 0.3 s
Prints "<status> <seconds>": the exit status (-N when signal N ended it) and how long
bounded-run took.
"""
import os
import signal
import subprocess
import sys
import threading
import time

mode, args = sys.argv[1], sys.argv[2:]
r, w = os.pipe()
if mode == "closed":
    os.close(r)
start = time.monotonic()
p = subprocess.Popen(args, stdout=w)
os.close(w)
if mode == "stalled-term":
    threading.Timer(0.3, lambda: p.send_signal(signal.SIGTERM)).start()
code = p.wait()
print(code, f"{time.monotonic() - start:.2f}")
