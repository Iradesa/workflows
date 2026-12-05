#!/usr/bin/env python3
"""Orderings of bin/bounded-run that need a signal at an exact point, driven in-process:
bounded-run is loaded as a module, and a cancellation is injected where the ordering puts
it. Every injected cancellation must end bounded-run by that signal, and one that lands
after CMD was reaped must signal no process at all.

Usage: python3 -I tests/bounded-run/orderings.py
"""
import importlib.machinery
import importlib.util
import os
import signal
import sys
import unittest
import warnings
from unittest import mock

# An injected cancellation unwinds main() in-process, leaving its pipes to the collector
warnings.simplefilter("ignore", ResourceWarning)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def load():
    loader = importlib.machinery.SourceFileLoader("bounded_run", os.path.join(ROOT, "bin", "bounded-run"))
    spec = importlib.util.spec_from_loader("bounded_run", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class Died(Exception):
    def __init__(self, signum):
        super().__init__(signum)
        self.signum = signum


class Orderings(unittest.TestCase):
    def setUp(self):
        self.br = load()
        self.saved = {s: signal.getsignal(s) for s in self.br.CANCELS}
        self.died = mock.patch.object(self.br, "die_by", side_effect=lambda n: (_ for _ in ()).throw(Died(n)))
        self.died.start()
        self.signals = []  # every signal bounded-run sends to a process, still sent
        real_send = signal.pidfd_send_signal
        self.send = mock.patch.object(self.br.signal, "pidfd_send_signal",
                                      side_effect=lambda fd, n: (self.signals.append(n), real_send(fd, n)))
        self.send.start()

    def tearDown(self):
        mock.patch.stopall()
        for s, h in self.saved.items():
            signal.signal(s, h)

    def cancel(self, signum=signal.SIGTERM):
        self.br.on_cancel(signum, None)

    def run_main(self, argv):
        with self.assertRaises(Died) as caught:
            self.br.main(argv)
        return caught.exception.signum

    def test_signal_before_a_failed_launch(self):
        def popen(*_a, **_k):
            self.cancel()
            raise FileNotFoundError(2, "No such file or directory")
        with mock.patch.object(self.br.subprocess, "Popen", side_effect=popen):
            self.assertEqual(self.run_main(["5", "/nonexistent"]), signal.SIGTERM)

    def test_signal_during_setup_that_fails(self):
        def pidfd_open(_pid, *_a):
            self.cancel(signal.SIGHUP)
            raise OSError(38, "Function not implemented")
        with mock.patch.object(self.br.os, "pidfd_open", side_effect=pidfd_open):
            self.assertEqual(self.run_main(["5", "true"]), signal.SIGHUP)

    def test_signal_before_a_launch_that_works(self):
        real = self.br.subprocess.Popen
        def popen(*a, **k):
            self.cancel(signal.SIGINT)
            return real(*a, **k)
        with mock.patch.object(self.br.subprocess, "Popen", side_effect=popen):
            self.assertEqual(self.run_main(["5", "sleep", "5"]), signal.SIGINT)
        self.assertIn(signal.SIGKILL, self.signals, "the started command is killed")

    def test_signal_after_reaping_signals_nobody(self):
        real = self.br.reap
        def reap(pid, end):
            status = real(pid, end)
            self.cancel()
            return status
        with mock.patch.object(self.br, "reap", side_effect=reap), \
                mock.patch.object(self.br.os, "killpg", side_effect=AssertionError("killpg")), \
                mock.patch.object(self.br.os, "kill", side_effect=AssertionError("kill")):
            self.assertEqual(self.run_main(["5", "true"]), signal.SIGTERM)
        self.assertEqual(self.signals, [], "nothing is signalled once the command is reaped")

    def test_signal_during_output_delivery(self):
        real_select = self.br.select.select
        calls = []
        def select(r, w, x, t):
            calls.append(w)
            if w and len(calls) == 1:
                self.cancel()
            return real_select(r, w, x, t)
        r, w = os.pipe()
        saved = os.dup(1)
        os.dup2(w, 1)
        try:
            with mock.patch.object(self.br.select, "select", side_effect=select), \
                    mock.patch.object(self.br.os, "kill", side_effect=AssertionError("kill")):
                self.assertEqual(self.run_main(["5", "printf", "x" * 10]), signal.SIGTERM)
        finally:
            os.dup2(saved, 1)
            os.close(saved)
            os.close(w)
            os.close(r)
        self.assertEqual(self.signals, [], "nothing is signalled during delivery")


if __name__ == "__main__":
    unittest.main(verbosity=2, warnings="ignore")
