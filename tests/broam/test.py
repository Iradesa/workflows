#!/usr/bin/env python3
"""Runs bin/t3-thread-start and bin/broam-events against a stand-in for Broam's HTTP interface
and stubs for t3, t3c, dagu and notify-send (tests/broam/stubs/tool), each case in a folder of
its own.

Usage: tests/broam/test.py [-v] [TestCase.test_name ...]
Without arguments it runs all cases, in eight processes.
"""
import base64
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "bin"))
import broam_client  # noqa: E402

CODEX = {"provider-instance": "codex", "model": "gpt-6.2-sol"}
CLAUDE = {"provider-instance": "claudeAgent", "model": "claude-opus-5-6"}
REASON = {"kind": "budget", "text": "Checkout has used its 40% of Claude's week", "pool": "claude/7d"}


class StandIn:
    """Broam's starts, gates and labels. A start is admitted at once, unless `waits` says for how
    many answers it waits first. `answers` has (status, body) to give next instead, or None for silence."""

    def __init__(self):
        self.calls, self.starts, self.answers, self.waits, self.pick = [], {}, [], 0, 0
        self.gates, self.labels, self.name = [], {}, {}  # `name`: what T3 Code calls a model
        self.reopens = {"at": "2027-03-08T12:30:00Z", "about": True}
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def answer(self):
                size = int(self.headers.get("content-length") or 0)
                body = json.loads(self.rfile.read(size)) if size else None
                outer.calls.append((self.command, self.path, body, self.headers.get("authorization")))
                status, value = outer.answers.pop(0) if outer.answers else outer.of(self.command, self.path, body)
                if status is None:
                    time.sleep(value)
                    return
                raw = b"" if value is None else json.dumps(value).encode()
                self.send_response(status)
                self.send_header("content-length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            do_GET = do_POST = do_DELETE = answer

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True).start()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()

    def of(self, method, path, body):
        if path == "/v1/gates":
            return 200, {"at": "2027-03-05T16:00:00Z", "gates": self.gates}
        if path.startswith("/v1/budgets?thread="):
            label = self.labels.get(path.partition("=")[2])
            return (200, {"thread": {"label": label}}) if label else error(404, "unknown-thread")
        if path == "/v1/starts":
            start = self.starts.setdefault(f"start-{body['request-id']}", dict(body, asked=0))
            return self.start(f"start-{body['request-id']}", start)
        name = path.removeprefix("/v1/starts/").partition("?")[0].replace("%2F", "/")
        if name not in self.starts:
            return error(404, "unknown-start")
        if method == "DELETE":
            del self.starts[name]
            return 204, None
        return self.start(name, self.starts[name])

    def start(self, name, start):
        start["asked"] += 1
        about = {"start": name, "request-id": start["request-id"]}
        if start["asked"] <= self.waits:
            return 200, {**about, "status": "waiting", "reasons": [REASON], "reopens": self.reopens}
        short, model = start["request-id"].replace("/", "_"), start["models"][self.pick]
        return 200, {**about, "status": "admitted", "dispatch": "caller", "owner": "storefront",
                     "budget": {"id": "storefront", "name": "Storefront"}, "model": {**model, "model": self.name.get(model["model"], model["model"])},
                     "thread-id": start.get("thread") or f"broam-{short}", "command-id": f"broam-{short}-command",
                     "message-id": f"broam-{short}-message"}

    def asked(self, method="POST"):
        return [body if method == "POST" else path for how, path, body, _ in self.calls if how == method]


def error(status, code):
    return status, {"error": {"code": code, "message": f"This is {code}."}}


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="broam-test-"))
        self.addCleanup(shutil.rmtree, self.dir)
        self.broam = StandIn()
        self.addCleanup(self.broam.stop)
        (self.dir / "bin").mkdir()
        for name in ("t3", "t3c", "dagu", "notify-send", "ntfy"):  # bin/notify-send calls ntfy, which would publish
            (self.dir / "bin" / name).symlink_to(ROOT / "tests/broam/stubs/tool")
        self.write("hook.yml", f"broam-url: {self.broam.url}\ntoken: {{value: brm_test}}\n")
        self.write("broam.yml", "")
        (self.dir / ".t3/userdata").mkdir(parents=True)
        self.write(".t3/userdata/server-runtime.json", json.dumps({"origin": "http://t3.test"}))
        self.write(".t3/userdata/environment-id", "workspace-1")
        self.env = {
            "PATH": f"{self.dir}/bin:{ROOT}/bin:{os.environ['PATH']}", "HOME": str(self.dir), "STUB": str(self.dir),
            "BROAM_HOOK_CONFIG": str(self.dir / "hook.yml"), "BROAM_WORKFLOWS_CONFIG": str(self.dir / "broam.yml"),
            "BROAM_EVENTS_DAGS": str(self.dir), "BROAM_EVENTS_WORKSPACE_CONFIG": str(self.dir / "workspace.yml"),
            "BROAM_EVENTS_TROWEL_CONFIG": str(self.dir / "trowel/config.yml"),
        }

    def write(self, name, text):
        (self.dir / name).write_text(text)

    def calls(self, *start):
        """The arguments of each stub call that begins so."""
        file = self.dir / "calls.jsonl"
        lines = [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []
        found = []
        for line in lines:
            args = line["args"][3:] if line["tool"] == "t3c" and "--connect-timeout" in line["args"] else line["args"]
            if [line["tool"], *args][:len(start)] == list(start):
                found.append(dict(line, args=args))
        return found

    @property
    def STATE(self):
        return self.dir / ".local/state/t3-thread-start"

    @property
    def KEPT(self):
        return self.dir / ".local/share/dagu/t3-thread-start"

    def rebuild(self):
        """What a rebuild leaves of ~/.local for these scripts: Dagu's folder, which is a mount. T3 Code's is one too."""
        dagu, kept = self.dir / ".local/share/dagu", self.dir / "kept"
        dagu.rename(kept)
        shutil.rmtree(self.dir / ".local")
        dagu.parent.mkdir(parents=True)
        kept.rename(dagu)

    def threads(self):
        file = self.dir / "t3code.json"
        return json.loads(file.read_text())["threads"] if file.exists() else {}

    def has_thread(self, thread, title="Work", **more):
        state = {"threads": {thread: {"threadId": thread, "title": title, "link": f"https://t3/{thread}", "status": "completed",
                                      "providerInstanceId": "codex", "model": "gpt-6.2-sol", "latestRunId": "run-0", "messages": 0,
                                      **more}}, "commands": {}}
        self.write("t3code.json", json.dumps(state))

    def run_tool(self, *args, stdin="", env=None):
        return subprocess.run(args, input=stdin, capture_output=True, text=True, timeout=60, cwd=self.dir,
                              env={**self.env, **(env or {})})


def flag(call, name):
    args = call["args"]
    return args[args.index(name) + 1] if name in args else None


class Starts(Case):
    MODEL = ("--provider", "codex", "--model", "gpt-6.2-sol", "--option", "reasoningEffort=high")

    def start(self, *args, code=0, model=MODEL, request="work-1", env=None):
        request_id = ("--request-id", request) if request else ()
        out = self.run_tool("t3-thread-start", "--project", str(self.dir), "--title", "Work", *model, *request_id, *args,
                            "--message", "-", stdin="Do it.", env=env)
        self.assertEqual(out.returncode, code, out.stderr)
        self.said = out.stderr
        return dict(line.split("=", 1) for line in out.stdout.splitlines())

    # -- Without Broam -------------------------------------------------------------------

    def test_without_a_hook_file_nothing_changes(self):
        """The same calls of t3 and the same output with every option for Broam as with none."""
        off = {"BROAM_HOOK_CONFIG": str(self.dir / "none.yml")}
        plain = self.start("--worktree", "main", "--branch", "b", request=None, env=off)
        first = self.calls("t3")
        (self.dir / "t3code.json").unlink()
        (self.dir / "calls.jsonl").unlink()
        more = self.start("--worktree", "main", "--branch", "b", "--also", "claudeAgent/claude-opus-5-6", "--owner", "storefront",
                          "--work-type", "review", "--workflow", "w", "--wait-limit", "5", "--deadline", "120", env=off)
        self.assertEqual(more, plain)
        self.assertEqual(self.calls("t3"), first)
        self.assertEqual(plain, {"THREAD_ID": "stock-0", "LINK": "https://t3/stock-0", "CREATED": "true"})
        self.assertEqual((self.calls("t3c"), self.broam.calls, self.said), ([], [], ""))

    def test_a_hook_file_without_an_address_is_no_broam(self):
        self.write("hook.yml", "token: {value: brm_test}\n")
        self.assertEqual(self.start()["THREAD_ID"], "stock-0")

    # -- The login of t3c ------------------------------------------------------------------

    def test_a_start_has_a_login_of_its_own_and_makes_it_once(self):
        """The one that is current may only read."""
        for request in ("work-1", "work-2"):
            self.start("--no-reuse-by-title", request=request)
        [made] = self.calls("t3", "auth", "pairing", "create")
        self.assertEqual([made["args"][at + 1] for at, one in enumerate(made["args"]) if one == "--scope"],
                         ["orchestration:read", "orchestration:operate"])
        self.assertEqual(sorted(self.threads()), ["broam-work-1", "broam-work-2"])
        self.assertFalse((self.dir / "logins.json").exists())  # t3c's usual configuration is left alone

    def test_a_login_that_was_revoked_is_made_again(self):
        self.start()
        logins = self.STATE / "t3c/logins.json"
        logins.write_text(json.dumps([dict(one, authenticated=False) for one in json.loads(logins.read_text())]))
        self.start("--no-reuse-by-title", request="work-2")
        self.assertEqual((len(self.calls("t3", "auth", "pairing", "create")), len(self.threads())), (2, 2))

    def test_without_a_login_nothing_is_asked_and_nothing_starts(self):
        self.write("no-login", "")
        for more in ({}, {"env": {"BROAM_HOOK_CONFIG": str(self.dir / "hook.yml")}}):
            self.start(code=1, **more)
        self.assertIn("t3 made no login for t3c", self.said)
        self.assertEqual((self.broam.calls, self.threads()), ([], {}))
        (self.dir / "no-login").unlink()
        self.start()
        self.assertEqual(list(self.threads()), ["broam-work-1"])

    def test_a_login_ends_in_time(self):
        """Two starts at once, of which one waits for the other's."""
        self.write("no-login", "30")
        began = time.monotonic()
        starts = [subprocess.Popen(["t3-thread-start", "--project", str(self.dir), "--title", title, *self.MODEL, "--request-id", title,
                                    "--timeout", "3", "--message", "Do it."], env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                  for title in ("One", "Two")]
        self.assertEqual([one.wait(20) for one in starts], [1, 1])
        self.assertLess(time.monotonic() - began, 8)

    def test_starts_at_once_make_one_login(self):
        starts = [subprocess.Popen(["t3-thread-start", "--project", str(self.dir), "--title", f"Work {at}", *self.MODEL, "--request-id", f"work-{at}",
                                    "--message", "Do it."], env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for at in range(6)]
        self.assertEqual([one.wait(40) for one in starts], [0] * 6)
        self.assertEqual((len(self.calls("t3", "auth", "pairing", "create")), len(self.threads())), (1, 6))

    def test_the_login_is_not_led_astray_by_the_settings_of_its_caller(self):
        self.start(env={"T3C_CREDENTIAL_STORE": "vault", "T3C_CONFIG": "/none.yml", "T3_TOKEN": "x", "T3_SERVER_URL": "http://other.test"})
        self.assertEqual(list(self.threads()), ["broam-work-1"])

    def test_records_are_copied_and_a_login_made_without_a_start(self):
        self.start(env=self.OF_BEFORE)
        self.assertFalse(self.KEPT.exists())
        (self.STATE / "t3c/logins.json").unlink()
        out = self.run_tool("t3-thread-start", "--prepare")
        self.assertEqual((out.returncode, out.stdout + out.stderr, len(self.records(self.KEPT))), (0, "", 1))
        self.assertEqual((len(self.threads()), (self.STATE / "t3c/logins.json").exists()), (1, True))

    def test_nothing_makes_a_login_without_broam(self):
        self.assertEqual(self.run_tool("t3-thread-start", "--prepare", env={"BROAM_HOOK_CONFIG": "/dev/null"}).returncode, 0)
        self.assertEqual((self.calls("t3"), self.calls("t3c")), ([], []))

    def test_a_token_of_two_lines_is_refused_and_not_shown(self):
        self.write("token", "brm_first\nbrm_second\n")
        self.write("hook.yml", f"broam-url: {self.broam.url}\ntoken: {{file: token}}\n")
        self.start(code=1)
        self.assertIn("more than one word", self.said)
        self.assertNotIn("brm_", self.said)

    def test_an_address_without_a_token_is_no_broam(self):
        """The workspace has yet to join, or its join failed."""
        self.write("hook.yml", f"broam-url: {self.broam.url}\n")
        self.assertEqual((self.start()["THREAD_ID"], self.broam.calls), ("stock-0", []))
        self.write("hook.yml", f"broam-url: {self.broam.url}\ntoken: {{}}\n")
        self.start(code=1)
        self.assertIn("`token` has to name one source", self.said)

    def test_without_broam_a_deadline_ends_the_call(self):
        self.has_thread("other")
        lock = subprocess.Popen(["flock", str(self.dir / "lock"), "sleep", "30"])  # t3 hangs on it
        self.addCleanup(lock.wait)
        self.addCleanup(lock.kill)
        time.sleep(0.2)
        self.start("--deadline", "1", code=1, env={"BROAM_HOOK_CONFIG": str(self.dir / "none.yml")})
        self.assertIn("not done after 1 seconds", self.said)

    # -- A start that Broam admits ---------------------------------------------------------

    def test_an_admitted_start_has_its_model_and_three_ids(self):
        out = self.start("--worktree", "main", "--branch", "b", "--workflow", "accessibility-pass")
        [asked] = self.broam.asked()
        self.assertEqual(asked, {"request-id": "work-1", "project": "project-1", "work-type": "accessibility-pass",
                                 "workflow": "accessibility-pass", "models": [CODEX]})
        self.assertEqual({call[3] for call in self.broam.calls}, {"Bearer brm_test"})
        [sent] = self.calls("t3c", "thread", "start")
        self.assertEqual(sent["args"][2:], [
            "--thread-id", "broam-work-1", "--project", "project-1", "--title", "Work", "--worktree", "--base-ref", "main",
            "--start-from-origin", "--branch", "b", "--provider", "codex", "--model", "gpt-6.2-sol", "--command-id", "broam-work-1-command",
            "--message-id", "broam-work-1-message", "--prompt-file", "-", "--model-option", "reasoningEffort=high"])
        self.assertTrue(sent["stdin"].startswith("[automation, not from a human operator]") and sent["stdin"].endswith("Do it."))
        self.assertEqual(self.calls("t3", "thread", "start"), [])
        self.assertEqual(out, {"THREAD_ID": "broam-work-1", "LINK": "https://t3/broam-work-1", "CREATED": "true"})

    def test_only_the_models_that_the_caller_lists_and_the_one_that_broam_picks(self):
        self.broam.pick = 1
        self.start("--also", "claudeAgent/claude-opus-5-6,effort=high,thinking=true")
        self.assertEqual(self.broam.asked()[0]["models"], [CODEX, CLAUDE])
        [sent] = self.calls("t3c", "thread", "start")
        self.assertEqual((flag(sent, "--provider"), flag(sent, "--model")), ("claudeAgent", "claude-opus-5-6"))
        self.assertEqual(sent["args"][-4:], ["--model-option", "effort=high", "--model-option", "thinking=true"])

    def test_a_model_that_broam_names_otherwise_keeps_its_options(self):
        self.write("models.json", json.dumps({"claudeAgent": [{"slug": "claude-opus-5-6", "aliases": ["opus", "claude-opus-5.6"]}]}))
        self.broam.name = {"opus": "claude-opus-5-6", "GPT-6.2-Sol": "gpt-6.2-sol"}
        self.start(model=("--provider", "claudeAgent", "--model", "opus", "--option", "effort=high"))
        self.start("--no-reuse-by-title", model=("--provider", "codex", "--model", "GPT-6.2-Sol", "--option", "effort=low"), request="work-2")
        self.assertEqual([(flag(sent, "--model"), flag(sent, "--model-option")) for sent in self.calls("t3c", "thread", "start")],
                         [("claude-opus-5-6", "effort=high"), ("gpt-6.2-sol", "effort=low")])
        self.assertEqual(self.broam.asked("DELETE"), [])

    def test_a_model_that_the_caller_lists_no_longer_is_not_used(self):
        """Broam keeps the models of the first request with an ID."""
        for launch in ((), ("--launch-id", "launch-1", "--workflow", "w")):
            with self.subTest(launch):
                name = launch[1] if launch else "work-1"
                self.broam.pick = 1
                self.broam.of("POST", "/v1/starts", {"request-id": name, "models": [CODEX, CLAUDE]})
                self.broam.pick = 0
                self.broam.starts[f"start-{name}"]["models"] = [CLAUDE]
                self.start("--no-reuse-by-title", *launch, request=None if launch else name)
                self.assertIn("admitted for claude-opus-5-6 on claudeAgent, which this call does not list", self.said)
                [sent] = self.calls("t3c", "thread", "start")
                self.assertEqual(flag(sent, "--provider"), "codex")
                self.assertEqual(self.broam.asked("DELETE"), [f"/v1/starts/start-{name}"])
                first, *_, second = self.broam.asked()
                self.assertRegex(second["request-id"], f"^{name}/[0-9a-f]{{16}}$")
                self.assertEqual(second, {**first, "request-id": second["request-id"]})
                self.broam.calls.clear()
                (self.dir / "calls.jsonl").unlink()

    def test_a_caller_that_names_no_model_takes_the_projects(self):
        self.write("default-model.json", json.dumps({"instanceId": "codex", "model": "gpt-6.2-sol",
                                                     "options": [{"id": "reasoningEffort", "value": "low"}]}))
        self.start(model=())
        self.assertEqual(self.broam.asked()[0]["models"], [CODEX])
        self.assertEqual(self.calls("t3c", "thread", "start")[0]["args"][-1], "reasoningEffort=low")

    def test_what_cannot_be_asked_for_starts_once_and_says_so(self):
        first = self.start("--no-reuse-by-title", model=())
        self.assertIn("starts without asking Broam: the call names no model", self.said)
        self.assertEqual(self.start("--no-reuse-by-title", model=()), first)
        [sent, _] = self.calls("t3c", "thread", "start")
        self.assertEqual((flag(sent, "--provider"), flag(sent, "--model")), (None, None))
        self.assertEqual((self.broam.asked(), [one["messages"] for one in self.threads().values()]), ([], [1]))

    def test_an_owner_is_named_only_when_the_caller_gives_one(self):
        self.start("--owner", "docs-site")
        [asked] = self.broam.asked()
        self.assertEqual((asked["owner"], asked["project"]), ("docs-site", "project-1"))
        self.assertIn("begins with gpt-6.2-sol on codex, and counts in Storefront", self.said)

    # -- Waiting, a refusal and silence ----------------------------------------------------

    def test_it_waits_and_then_starts(self):
        self.broam.waits = 3
        self.assertEqual(self.start()["THREAD_ID"], "broam-work-1")
        self.assertEqual((len(self.broam.asked()), len(self.broam.asked("GET"))), (1, 3))
        self.assertRegex(self.broam.asked("GET")[0], r"^/v1/starts/start-work-1\?wait=50$")
        self.assertIn("waits for its budget: Checkout has used its 40% of Claude's week. Free about 2027-03-08 12:30 UTC", self.said)
        self.assertEqual(self.said.count("waits for its budget"), 1)

    def test_a_start_that_waits_for_no_known_time_says_only_why(self):
        self.broam.waits, self.broam.reopens = 2, None
        self.start("--wait-limit", "0", code=75)
        self.assertIn("still waits for its budget: Checkout has used its 40% of Claude's week\n", self.said)
        self.start()
        self.assertIn("waits for its budget: Checkout has used its 40% of Claude's week\n", self.said)
        self.assertEqual(len(self.threads()), 1)

    def test_a_start_that_broam_lost_while_it_waited_is_asked_for_again(self):
        self.broam.waits = 1
        self.broam.answers = [self.broam.start("start-work-1", dict(models=[CODEX], asked=0) | {"request-id": "work-1"}),
                              error(404, "unknown-start")]
        self.start()
        self.assertEqual(len(self.broam.asked()), 2)

    def test_a_caller_that_waits_no_longer(self):
        self.broam.waits = 99
        self.start("--wait-limit", "0", code=75)
        self.assertEqual((self.threads(), len(self.broam.calls)), ({}, 1))
        self.assertIn("still waits for its budget: Checkout", self.said)

    def test_a_refusal_starts_nothing(self):
        for status, code in ((422, "unknown-provider-instance"), (422, "unknown-model"), (401, "unknown-token"), (400, "invalid-request")):
            with self.subTest(code):
                self.broam.answers = [error(status, code)]
                self.start(code=1)
                self.assertIn(f"Broam refuses the start: This is {code}.", self.said)
        self.assertEqual(self.threads(), {})

    def test_when_broam_is_stopped_ordinary_work_starts_with_the_first_model(self):
        self.broam.stop()
        out = self.start("--also", "claudeAgent/claude-opus-5-6")
        [sent] = self.calls("t3c", "thread", "start")
        self.assertEqual((flag(sent, "--provider"), out["CREATED"]), ("codex", "true"))
        self.assertTrue(out["THREAD_ID"].startswith("start-"))
        self.assertIn("starts without it", self.said)

    def test_an_answer_that_is_not_broams_is_none(self):
        self.broam.answers = [(502, {"error": "bad gateway"}), (403, {"message": "a proxy"})]
        self.assertTrue(self.start()["THREAD_ID"].startswith("start-"))
        self.assertEqual(len(self.broam.asked()), 2)

    # -- A repeat after a lost answer ------------------------------------------------------

    def test_a_lost_answer_is_repeated_with_the_same_ids(self):
        self.write("t3c-codes", "8 lost\n")
        out = self.start()
        first, second = self.calls("t3c", "thread", "start")
        self.assertEqual(first, second)
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {out["THREAD_ID"]: 1})

    def test_a_repeated_call_starts_no_second_thread_or_turn(self):
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n")
        self.start("--no-reuse-by-title", code=1)
        self.assertIn("--request-id 'work-1' joins the run", self.said)
        out = self.start("--no-reuse-by-title")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-work-1": 1})
        self.assertEqual((out["THREAD_ID"], out["CREATED"]), ("broam-work-1", "true"))

    def test_a_repeated_call_joins_its_run_when_broam_stopped_in_between(self):
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n")
        self.start("--no-reuse-by-title", code=1)
        self.broam.stop()
        self.assertEqual(self.start("--no-reuse-by-title")["THREAD_ID"], "broam-work-1")
        self.assertEqual(len(self.threads()), 1)

    def test_a_repeated_call_joins_its_run_when_broam_came_back_in_between(self):
        self.broam.answers = [(503, None)] * 2
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n")
        self.start("--no-reuse-by-title", code=1)
        out = self.start("--no-reuse-by-title")
        self.assertTrue(out["THREAD_ID"].startswith("start-"))
        self.assertEqual((len(self.threads()), len(self.broam.asked())), (1, 2))

    def test_a_lost_command_keeps_its_ids_while_t3_code_does_not_show_its_thread(self):
        """Broam is back, and the first command can still be on its way."""
        for codes in ("8 lost\n8 lost\n8 lost\n", "8\n8\n8\n", "8\n10\n"):
            with self.subTest(codes):
                self.broam.answers = [(503, None)] * 2
                self.write("t3c-codes", codes)
                self.write("hidden", "")
                self.start("--no-reuse-by-title", request=codes, code=1)
                out = self.start("--no-reuse-by-title", request=codes)
                self.assertTrue(out["THREAD_ID"].startswith("start-"))
                self.assertEqual(len({flag(call, "--command-id") for call in self.calls("t3c", "thread", "start")}), 1)
                self.assertEqual([one["messages"] for one in self.threads().values()], [1])
                for name in ("t3code.json", "calls.jsonl", "hidden"):
                    (self.dir / name).unlink()

    def test_a_repeat_that_fails_leaves_the_lost_command_as_it_is(self):
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n10\n")
        for _ in range(2):
            self.start("--no-reuse-by-title", code=1)
        self.assertEqual(self.broam.asked("DELETE"), [])
        self.broam.stop()
        self.assertEqual(self.start("--no-reuse-by-title")["THREAD_ID"], "broam-work-1")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-work-1": 1})

    def test_a_retried_dagu_run_is_the_same_request(self):
        for _ in range(2):
            self.start("--no-reuse-by-title", request=None, env={"DAG_RUN_ID": "run-1", "DAG_NAME": "w"})
        self.start("--no-reuse-by-title", request=None, env={"DAG_RUN_ID": "run-2", "DAG_NAME": "w"})
        self.assertEqual(len(self.threads()), 2)
        self.assertTrue(self.broam.asked()[0]["request-id"].startswith("w/run-1/"))

    def test_ids_that_t3_code_refuses_are_withdrawn_and_asked_for_anew(self):
        self.write("t3c-codes", "11\n")
        self.assertEqual(self.start()["THREAD_ID"], "broam-work-1-2")
        self.assertEqual([call[:2] for call in self.broam.calls],
                         [("POST", "/v1/starts"), ("DELETE", "/v1/starts/start-work-1"), ("POST", "/v1/starts")])

    def test_refused_ids_of_a_run_that_began_are_that_run(self):
        self.write("t3c-codes", "11\n")
        self.broam.answers = [self.broam.of("POST", "/v1/starts", {"request-id": "work-1", "models": [CODEX]}), error(409, "start-begun")]
        self.assertEqual(self.start()["THREAD_ID"], "broam-work-1")
        self.assertEqual(len(self.broam.asked()), 1)

    def test_a_command_that_created_nothing_gives_its_start_back(self):
        self.write("t3c-codes", "10\n")
        self.start(code=1)
        self.assertEqual((self.broam.starts, len(self.calls("t3c", "thread", "start"))), ({}, 1))

    def test_an_old_t3c_is_refused_before_anything_is_asked(self):
        self.start(code=1, env={"STUB_T3C": "0.3.4"})
        self.assertIn("need t3c 0.3.5 or newer, and here is 0.3.4", self.said)
        self.assertEqual((self.broam.calls, self.threads()), ([], {}))

    # -- A thread that exists --------------------------------------------------------------

    def test_a_message_for_a_thread_goes_through_its_start(self):
        self.has_thread("thread-8b71")
        self.broam.labels["thread-8b71"] = {"owner": {"value": "storefront/checkout-epic"}, "work-type": {"value": "building"},
                                            "operator": {"value": None}}
        out = self.start("--thread-id", "thread-8b71", "--send-if-exists", "More.", model=())
        self.assertEqual(self.broam.asked(), [{"request-id": "work-1/thread-8b71", "work-type": "building", "thread": "thread-8b71", "models": [CODEX]}])
        [sent] = self.calls("t3c", "thread", "start")
        self.assertEqual((flag(sent, "--thread"), flag(sent, "--thread-id"), flag(sent, "--title"), sent["stdin"]),
                         ("thread-8b71", None, None, "More."))
        self.assertEqual((out["CREATED"], self.calls("t3", "thread", "send")), ("false", []))
        self.start("--thread-id", "thread-8b71", "--send-if-exists", "More.", model=())
        self.assertEqual(self.threads()["thread-8b71"]["messages"], 1)

    def test_a_thread_that_is_reused_without_a_message_asks_nothing(self):
        self.has_thread("thread-1")
        self.assertEqual(self.start()["THREAD_ID"], "thread-1")
        self.assertEqual((self.broam.calls, self.threads()["thread-1"]["messages"]), ([], 0))

    def test_a_thread_that_closed_while_the_start_waited_gets_no_message(self):
        self.has_thread("thread-1")
        self.broam.waits = 1
        settle = self.broam.start

        def settled(name, start):
            if start["asked"] == 1 and start.get("thread"):
                self.has_thread("thread-1", settled=True)
            return settle(name, start)
        self.broam.start = settled
        out = self.start("--send-message-if-exists")
        self.assertEqual((out["THREAD_ID"], out["CREATED"]), ("broam-work-1", "true"))
        self.assertEqual((list(self.broam.starts), self.threads()["thread-1"]["messages"]), (["start-work-1"], 0))

    def test_a_start_for_a_thread_that_is_gone_is_given_back(self):
        self.has_thread("thread-1")
        admit = self.broam.start

        def gone(name, start):
            (self.dir / "t3code.json").unlink()
            return admit(name, start)
        self.broam.start = gone
        self.start("--send-message-if-exists", code=1)
        self.assertEqual((self.broam.starts, len(self.broam.asked("DELETE"))), ({}, 1))

    def test_a_failed_turn_is_not_sent_again_in_place_of_a_lost_answer(self):
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n")
        self.start("--retry-failed-turn", code=1)
        state = json.loads((self.dir / "t3code.json").read_text())
        state["threads"]["broam-work-1"]["status"] = "failed"
        self.write("t3code.json", json.dumps(state))
        self.assertEqual(self.start("--retry-failed-turn")["THREAD_ID"], "broam-work-1")
        self.assertEqual(self.threads()["broam-work-1"]["messages"], 1)
        self.start("--retry-failed-turn")
        self.assertEqual(self.threads()["broam-work-1"]["messages"], 1)
        self.start("--retry-failed-turn", request="work-1-again")  # the caller has seen that it failed
        self.assertEqual(self.threads()["broam-work-1"]["messages"], 2)

    def test_a_failed_turn_is_sent_again_once(self):
        self.has_thread("thread-1", status="failed")
        self.start("--retry-failed-turn")
        self.start("--retry-failed-turn")
        self.assertEqual((self.broam.asked()[0]["request-id"], self.threads()["thread-1"]["messages"]), ("work-1/thread-1/run-0", 1))

    # -- Ready work ------------------------------------------------------------------------

    def ready(self, *args, **more):
        return self.start("--launch-id", "launch-41b7", "--workflow", "w", *args, request=None, **more)

    NOTHING = {"THREAD_ID": "", "LINK": "", "CREATED": "false"}

    def test_ready_work_begins_with_its_launch_id(self):
        self.ready()
        [asked] = self.broam.asked()
        self.assertEqual(asked, {"request-id": "launch-41b7", "launch-id": "launch-41b7", "workflow": "w", "project": "project-1",
                                 "work-type": "w", "models": [CODEX]})
        self.assertEqual(self.ready("--no-reuse-by-title")["CREATED"], "true")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-launch-41b7": 1})

    def test_what_follows_ready_work_is_for_one_run(self):
        """Broam can release one launch twice before it has begun, once for each provider."""
        first, second = {"DAG_RUN_ID": "run-1"}, {"DAG_RUN_ID": "run-2"}
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n")
        self.ready("--no-reuse-by-title", code=1, env=first)  # nobody follows the thread yet
        self.assertEqual(self.ready("--no-reuse-by-title", env=second)["CREATED"], "true")
        self.assertEqual(self.ready("--no-reuse-by-title", env=second)["CREATED"], "true")  # retried
        self.assertEqual(self.ready("--no-reuse-by-title", env=first), self.NOTHING)
        self.assertIn("another run began this launch in the thread broam-launch-41b7", self.said)
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-launch-41b7": 1})

    def test_ready_work_of_an_owner_names_neither_project_nor_workflow(self):
        self.start("--launch-id", "launch-3e9a", request=None)
        [asked] = self.broam.asked()
        self.assertEqual(set(asked), {"request-id", "launch-id", "work-type", "models"})

    def test_ready_work_of_an_owner_takes_no_launch_that_it_cannot_begin(self):
        self.write("projects.json", "[]")
        self.start("--launch-id", "launch-3e9a", request=None, code=1)
        self.assertIn("T3 Code has no project for", self.said)
        self.assertEqual(self.broam.calls, [])

    def test_ready_work_that_fails_before_it_is_sent_gives_its_launch_back(self):
        state = self.dir / ".local/state/t3-thread-start"
        admit = self.broam.start

        def unwritable(name, start):
            (state / "begun").mkdir(mode=0o500, exist_ok=True)
            return admit(name, start)
        self.broam.start = unwritable
        self.ready("--no-reuse-by-title", code=1)
        self.assertEqual((self.broam.starts, len(self.broam.asked("DELETE")), self.calls("t3c", "thread", "start")), ({}, 1, []))

    def test_ready_work_that_finds_a_thread_starts_no_other(self):
        """The thread is gone from the list by the time that it could be looked for again."""
        self.has_thread("thread-1")
        self.write("hide-next", "")
        out = self.ready()
        self.assertEqual((out["THREAD_ID"], out["CREATED"]), ("thread-1", "false"))
        self.assertEqual((self.broam.calls, self.calls("t3", "thread", "start")), ([], []))

    CLAIMED = ".local/state/t3-thread-start/claimed"

    def no_delete(self, times):
        """Broam answers so many withdrawals with 503."""
        of, left = self.broam.of, [None] * times
        self.broam.of = lambda method, path, body: (503, left.pop()) if method == "DELETE" and left else of(method, path, body)

    def test_ready_work_is_given_back_when_t3c_does_not_even_start(self):
        admit = self.broam.start

        def without_t3c(name, start):
            (self.dir / "bin/t3c").unlink(missing_ok=True)
            return admit(name, start)
        self.broam.start = without_t3c
        self.ready(code=1, env={"PATH": f"{self.dir}/bin:{ROOT}/bin:/usr/bin:/bin"})
        self.assertIn("t3c does not start", self.said)
        self.assertEqual(self.broam.starts, {})

    def test_ready_work_is_given_back_once_broam_takes_it(self):
        self.write("t3c-codes", "10\n")
        self.no_delete(1)
        self.ready(code=1)
        self.assertEqual((self.broam.starts, len(self.broam.asked("DELETE")), list((self.dir / self.CLAIMED).iterdir())), ({}, 2, []))

    def test_ready_work_that_is_still_claimed_is_not_asked_for_with_other_ids(self):
        """T3 Code refuses the IDs, and Broam stops before it takes the start back."""
        self.write("t3c-codes", "11\n")
        of = self.broam.of

        def stops(method, path, body):
            if method == "DELETE":
                threading.Thread(target=self.broam.stop).start()
                time.sleep(0.2)
                return 503, None
            return of(method, path, body)
        self.broam.of = stops
        self.ready(code=1, env={"T3_THREAD_START_GIVE_BACK": "0"})
        [claim] = (self.dir / self.CLAIMED).iterdir()
        self.assertEqual(json.loads(claim.read_text())["request-id"], "launch-41b7")

    def test_ready_work_whose_admission_was_lost_is_given_back(self):
        of, lost = self.broam.of, [None] * 2

        def loses(method, path, body):
            answer = of(method, path, body)
            return (503, lost.pop()) if lost else answer
        self.broam.of = loses
        self.assertEqual(self.ready(), self.NOTHING)
        self.assertEqual((self.broam.starts, len(self.broam.asked("DELETE")), list((self.dir / self.CLAIMED).iterdir())), ({}, 1, []))

    def test_a_token_that_was_replaced_does_not_end_a_claim(self):
        self.write("t3c-codes", "10\n")
        of, refused = self.broam.of, [error(401, "unknown-token")] * 2
        self.broam.of = lambda method, path, body: refused.pop() if refused and (method == "DELETE" or len(refused) == 1) else of(method, path, body)
        self.ready(code=1, env={"T3_THREAD_START_GIVE_BACK": "0"})
        self.assertEqual(self.ready(), self.NOTHING)
        self.assertEqual(list(self.broam.starts), ["start-launch-41b7"])
        self.start("--no-reuse-by-title")
        self.assertEqual(list(self.broam.starts), ["start-work-1"])

    def test_the_next_start_gives_back_what_an_earlier_one_could_not(self):
        self.write("t3c-codes", "10\n")
        self.no_delete(2)
        self.ready(code=1, env={"T3_THREAD_START_GIVE_BACK": "0"})
        self.assertIn("the next start here gives it back", self.said)
        self.assertEqual(self.ready(), self.NOTHING)  # not before Broam has taken it back
        self.start("--no-reuse-by-title")
        self.assertEqual((list(self.broam.starts), list((self.dir / self.CLAIMED).iterdir())), (["start-work-1"], []))
        self.assertEqual(self.ready("--no-reuse-by-title")["CREATED"], "true")

    def test_ready_work_that_stops_waiting_is_given_back(self):
        self.broam.waits = 99
        self.assertEqual(self.ready("--wait-limit", "0"), self.NOTHING)
        self.assertEqual(self.broam.starts, {})

    def claimed_and_rebuilt(self):
        """Ready work that Broam admitted, and its container was gone before anything was sent."""
        self.write("t3c-codes", "10\n")
        self.no_delete(1)
        self.ready("--no-reuse-by-title", code=1, env={"T3_THREAD_START_GIVE_BACK": "0"})
        self.assertEqual(("start-launch-41b7" in self.broam.starts, self.threads()), (True, {}))
        self.rebuild()

    def test_ready_work_claimed_before_a_rebuild_is_given_back_by_the_next_start(self):
        self.claimed_and_rebuilt()
        self.start("--no-reuse-by-title")
        self.assertEqual((list(self.broam.starts), list((self.dir / self.CLAIMED).iterdir())), (["start-work-1"], []))
        self.ready("--no-reuse-by-title")  # Broam releases it again
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-work-1": 1, "broam-launch-41b7": 1})

    def test_ready_work_claimed_before_a_rebuild_begins_once_after_it(self):
        self.claimed_and_rebuilt()
        for _ in range(2):
            self.ready("--no-reuse-by-title")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-launch-41b7": 1})
        self.assertEqual(list((self.dir / self.CLAIMED).iterdir()), [])

    OF_BEFORE = property(lambda self: {"XDG_STATE_HOME": str(self.dir / ".local/state")})  # the same files and locks, and no copies

    def held_start(self, *args):
        """A start of the version before that asked Broam, and has yet to hear that it is admitted."""
        asked, let_go, answer = threading.Event(), threading.Event(), self.broam.start

        def slow(name, start):
            if start.get("launch-id") == "launch-1" and not asked.is_set():
                asked.set()
                let_go.wait(20)
            return answer(name, start)
        self.broam.start = slow
        held = subprocess.Popen(["t3-thread-start", "--project", str(self.dir), "--title", "Ready", *self.MODEL, "--launch-id", "launch-1",
                                 "--message", "Do it."], env={**self.env, **self.OF_BEFORE}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(held.wait)
        self.addCleanup(held.kill)
        self.addCleanup(let_go.set)
        self.assertTrue(asked.wait(10))
        return held, let_go

    def records(self, folder):
        return sorted(path.relative_to(folder).as_posix() for path in folder.glob("*/*") if path.parent.name not in ("threads", "t3c"))

    def test_records_of_the_version_before_still_count(self):
        """What one start claimed and another sent, and only the record has the IDs that were sent."""
        self.write("t3c-codes", "8 lost\n8 lost\n8 lost\n")
        self.start("--no-reuse-by-title", code=1, env=self.OF_BEFORE)  # T3 Code has it, and its answer was lost
        self.write("t3c-codes", "10\n")
        self.no_delete(1)
        self.ready("--no-reuse-by-title", code=1, env={"T3_THREAD_START_GIVE_BACK": "0", **self.OF_BEFORE})
        self.assertFalse(self.KEPT.exists())
        self.broam.stop()
        self.start("--no-reuse-by-title")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-work-1": 1})
        self.assertEqual((len(self.records(self.KEPT)), self.records(self.KEPT)), (2, self.records(self.STATE)))

    def test_a_start_of_the_version_before_goes_on_beside_this_one(self):
        """Its claim is not taken for one left behind, and what it writes and removes later is taken over."""
        self.start()
        held, let_go = self.held_start()
        self.start("--no-reuse-by-title", request="work-2")
        self.assertEqual((self.broam.asked("DELETE"), len(self.records(self.KEPT))), ([], 3))  # its claim, and both that were sent
        let_go.set()
        self.assertEqual(held.wait(20), 0)
        self.start("--no-reuse-by-title", request="work-3")
        self.rebuild()
        self.start("--no-reuse-by-title", request="work-3")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()},
                         {"broam-work-1": 1, "broam-work-2": 1, "broam-launch-1": 1, "broam-work-3": 1})
        self.assertEqual((self.records(self.STATE), [name for name in self.records(self.KEPT) if "claimed" in name]), (self.records(self.KEPT), []))

    def test_what_this_version_writes_is_kept_while_the_version_before_is_at_work(self):
        self.held_start()
        self.claimed_and_rebuilt()
        self.start("--no-reuse-by-title", request="work-2")
        self.assertNotIn("start-launch-41b7", self.broam.starts)

    def test_a_restore_that_was_ended_halfway_is_made_again(self):
        self.start()
        self.start("--no-reuse-by-title", request="work-2")
        self.rebuild()
        [first, _] = sorted((self.KEPT / "begun").iterdir())
        (self.STATE / "begun").mkdir(parents=True)
        shutil.copy2(first, self.STATE / "begun")
        self.start("--no-reuse-by-title", request="work-3")
        self.assertEqual((len(self.records(self.STATE)), self.records(self.KEPT)), (3, self.records(self.STATE)))

    def test_records_that_cannot_be_read_stop_the_start(self):
        """Also while another start is at work."""
        self.held_start()
        operators, before = self.STATE / "operators", len(self.broam.calls)
        operators.mkdir(exist_ok=True)
        operators.chmod(0)
        self.addCleanup(operators.chmod, 0o700)
        self.start(code=1)
        self.assertIn("cannot be used", self.said)
        self.assertEqual((len(self.broam.calls), self.threads()), (before, {}))

    def test_ready_work_that_began_as_its_container_went_does_not_begin_twice(self):
        self.write("kill-parents", "")
        self.run_tool("sh", "-c", '"$@"; :', "step",  # which is killed with it
                      "t3-thread-start", "--project", str(self.dir), "--title", "Work", *self.MODEL, "--launch-id", "launch-41b7",
                      "--workflow", "w", "--no-reuse-by-title", "--message", "Do it.")
        self.assertFalse((self.dir / "kill-parents").exists())
        self.rebuild()
        self.start("--no-reuse-by-title")  # other work, which gives back only what did not begin
        self.assertIn("start-launch-41b7", self.broam.starts)
        self.ready("--no-reuse-by-title")
        self.assertEqual({thread: one["messages"] for thread, one in self.threads().items()}, {"broam-launch-41b7": 1, "broam-work-1": 1})

    def test_ready_work_whose_process_was_ended_is_given_back_by_the_next_start(self):
        self.broam.waits = 1
        asked, let_go = threading.Event(), threading.Event()
        answer = self.broam.start

        def slow(name, start):
            if start["asked"] == 1 and start.get("launch-id"):
                asked.set()
                let_go.wait(20)
            return answer(name, start)
        self.broam.start = slow
        waiting = subprocess.Popen(["t3-thread-start", "--project", str(self.dir), "--title", "Ready", *self.MODEL, "--launch-id", "launch-1",
                                    "--message", "Do it."], env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(waiting.wait)
        self.addCleanup(waiting.kill)
        self.assertTrue(asked.wait(10))
        self.broam.waits = 0
        self.start()  # its process is still at work, so this leaves it alone
        self.assertIn("start-launch-1", self.broam.starts)
        waiting.kill()
        waiting.wait()
        let_go.set()
        self.start("--no-reuse-by-title", request="work-2")
        self.assertEqual(list(self.broam.starts), ["start-work-1", "start-work-2"])

    def test_a_command_on_record_that_was_not_sent_goes_with_its_claim(self):
        """The process ended between the two."""
        self.write("t3c-codes", "8\n8\n8\n")
        self.ready("--no-reuse-by-title", code=1)
        [begun] = (self.dir / ".local/state/t3-thread-start/begun").iterdir()
        (self.dir / self.CLAIMED).mkdir(exist_ok=True)
        (self.dir / self.CLAIMED / begun.name).write_text(json.dumps(json.loads(begun.read_text())["request"]))
        self.start("--no-reuse-by-title")
        self.assertEqual((list(self.broam.starts), begun.exists()), (["start-work-1"], False))

    def test_ready_work_begins_nothing_without_an_admission(self):
        waiting = self.broam.start("s", dict(models=[CODEX], asked=-9) | {"request-id": "r"})
        self.broam.waits = 1
        waiting = self.broam.start("s", dict(models=[CODEX], asked=0) | {"request-id": "r"})
        for answers in ([error(409, "launch-taken")], [error(409, "launch-over")], [waiting, error(409, "launch-over")], [(503, None)] * 2):
            with self.subTest(answers[-1]):
                self.broam.answers = list(answers)
                self.assertEqual(self.ready(), self.NOTHING)
                self.assertIn("nothing begins", self.said)
        self.broam.waits = 99
        self.assertEqual(self.ready("--wait-limit", "0"), self.NOTHING)
        self.broam.stop()
        self.assertEqual(self.ready(), self.NOTHING)
        self.assertEqual(self.ready(env={"BROAM_HOOK_CONFIG": str(self.dir / "none.yml")}), self.NOTHING)
        self.assertEqual(self.threads(), {})

    def test_ready_work_that_does_not_fit_its_item_fails(self):
        self.broam.answers = [error(422, "launch-mismatch")]
        self.ready(code=1)

    def test_ready_work_whose_ids_are_refused_keeps_its_launch_id(self):
        self.write("t3c-codes", "11\n")
        self.assertEqual(self.ready()["THREAD_ID"], "broam-launch-41b7-2")
        self.assertEqual(list(dict.fromkeys((one["request-id"], one["launch-id"]) for one in self.broam.asked())),
                         [("launch-41b7", "launch-41b7"), ("launch-41b7-2", "launch-41b7")])
        self.assertEqual(self.broam.asked("DELETE"), ["/v1/starts/start-launch-41b7"])


class Silence(Case):
    """How long Broam may be silent, with its times made shorter in this process."""

    REQUEST = {"request-id": "r", "owner": "o", "work-type": "t", "models": [CODEX]}

    def setUp(self):
        super().setUp()
        for name, value in (("FIRST_ANSWER", 0.3), ("SILENCE", 2.0)):
            self.addCleanup(setattr, broam_client, name, getattr(broam_client, name))
            setattr(broam_client, name, value)
        broam_client.Broam.call.__kwdefaults__["timeout"] = 0.3
        self.addCleanup(broam_client.Broam.call.__kwdefaults__.__setitem__, "timeout", 5.0)

    def ask(self):
        return broam_client.Broam(self.broam.url, "t").start(self.REQUEST, wait_limit=None, say=lambda _: None)

    def test_the_first_request_is_sent_twice(self):
        self.broam.answers = [(None, 1), (None, 1)]
        began = time.monotonic()
        with self.assertRaises(broam_client.Silent):
            self.ask()
        self.assertAlmostEqual(time.monotonic() - began, 0.6, delta=0.25)
        self.assertEqual(len(self.broam.asked()), 2)

    def test_the_second_request_is_enough(self):
        self.broam.answers = [(None, 1)]
        self.assertEqual(self.ask()["status"], "admitted")

    def test_a_start_that_waits_outlasts_a_short_silence_and_not_a_long_one(self):
        self.broam.waits = 1
        self.broam.answers = [self.broam.of("POST", "/v1/starts", self.REQUEST), (503, None)]
        self.assertEqual(self.ask()["status"], "admitted")
        self.broam.answers = [self.broam.start("s", dict(self.REQUEST, asked=0)), *[(503, None)] * 9]
        began = time.monotonic()
        with self.assertRaises(broam_client.Silent):
            self.ask()
        self.assertGreater(time.monotonic() - began, 1.9)

    def test_the_times_are_those_of_the_specification(self):
        self.doCleanups()
        self.assertEqual((broam_client.FIRST_ANSWER, broam_client.SILENCE, broam_client.POLL), (5.0, 120.0, 50))


class Tokens(Case):
    def token(self, text):
        self.write("hook.yml", f"broam-url: http://b\n{text}")
        self.addCleanup(os.environ.pop, "BROAM_HOOK_CONFIG", None)
        os.environ["BROAM_HOOK_CONFIG"] = str(self.dir / "hook.yml")
        return broam_client.load()._token

    def test_each_source(self):
        self.write("token", "from-file\n")
        self.assertEqual(self.token("token: {file: token}\n"), "from-file")
        self.assertEqual(self.token("token: {command: [echo, from-command]}\n"), "from-command")

    def test_a_token_that_cannot_be_read_names_no_secret(self):
        for text in ("token: {command: [sh, -c, 'echo secret; exit 3']}\n", "token: {file: missing}\n", "token: {}\n", "token: [secret\n"):
            with self.subTest(text), self.assertRaises(broam_client.Misconfigured) as caught:
                self.token(text)
            self.assertNotIn("secret", str(caught.exception))


class Callers(Case):
    """The scripts that start threads themselves."""

    def triage(self, command, now, limit=25, **event):
        self.write("triage.json", json.dumps({
            "enabled": True, "workspace": "build-box", "t3_project": str(self.dir), "t3_provider": "codex", "t3_model": "gpt-6.2-sol",
            "t3_options": [], "state_dir": str(self.dir / "triage"), "command_timeout_sec": limit, "dagu_log_roots": [str(self.dir)],
            "dagu_data_dir": str(self.dir), "recovery_backoff_base_sec": 3600}))
        out = self.run_tool("dagu-failure-triage", command, "--config", str(self.dir / "triage.json"),
                            env={"DAGU_TRIAGE_NOW": str(now), "NTFY_TOPIC": "topic", **event})
        self.assertEqual(out.returncode, 0, out.stderr)

    def test_triage_queues_what_has_to_wait_and_asks_for_the_same_start_again(self):
        self.broam.waits = 2
        self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1")
        self.assertEqual(self.threads(), {})
        [alert] = self.calls("ntfy")
        self.assertIn("waits for its budget: Checkout has used its 40% of Claude's week", " ".join(alert["args"]))
        self.assertNotIn("T3 unavailable", " ".join(alert["args"]))
        self.triage("recover", 1_700_000_300)
        self.assertEqual(self.threads(), {})
        self.triage("recover", 1_700_000_600)
        [thread] = self.threads().values()
        self.assertEqual((thread["title"], thread["messages"]), ("Dagu triage [build-box]: nightly #1", 1))
        asked = self.broam.asked()
        self.assertEqual((len({one["request-id"] for one in asked}), asked[0]["workflow"], asked[0]["work-type"]),
                         (1, "dagu-failure-triage", "failure-triage"))

    def test_triage_renews_every_launch_that_waits_and_still_tells_of_an_outage(self):
        self.broam.waits = 99
        dags = [f"nightly-{n}" for n in range(7)]  # more than the threads that triage starts in an hour
        for n, dag in enumerate(dags):
            self.triage("handle", 1_700_000_000 + n, EVENT_TYPE="dag.run.failed", DAG_NAME=dag, DAG_RUN_ID="r1", ATTEMPT_ID="a1")
        for tick in range(1, 4):
            self.broam.calls.clear()
            self.triage("recover", 1_700_000_000 + 300 * tick)
            self.assertEqual(len({one["request-id"] for one in self.broam.asked()}), 7, tick)
        self.assertEqual(len(self.calls("ntfy")), 1)
        self.write("t3c-codes", "8\n8\n8\n")
        self.broam.waits = 0
        self.triage("recover", 1_700_001_200)
        self.assertIn("T3 unavailable", " ".join(self.calls("ntfy")[-1]["args"]))
        self.triage("recover", 1_700_006_000)
        self.assertEqual(len(self.threads()), 5)

    def triaged(self, said="", limit=25, **env):
        """A failure gets its thread, at the latest with the next recovery run. The alert before that says why."""
        began = time.monotonic()
        self.triage("handle", 1_700_000_000, limit, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1", **env)
        self.assertLess(time.monotonic() - began, limit)
        if not self.threads():
            alert = " ".join(self.calls("ntfy")[-1]["args"])
            self.assertIn("T3 unavailable", alert)
            self.assertIn(said, alert)
            self.triage("recover", 1_700_003_700, **env)
        [thread] = self.threads().values()
        self.assertEqual((thread["title"], thread["messages"]), ("Dagu triage [build-box]: nightly #1", 1))

    def test_triage_starts_when_broam_does_not_answer(self):
        self.broam.answers = [(None, 60)] * 9
        self.triaged()

    def test_triage_starts_when_broam_answers_after_15_seconds(self):
        of = self.broam.of
        self.broam.of = lambda *asked: time.sleep(15) or of(*asked)
        self.triaged()

    def test_triage_starts_when_broam_refuses_the_token(self):
        self.broam.of = lambda *_: error(401, "unknown-token")
        self.triaged("Reason: Broam refused the start.")

    def test_triage_starts_when_the_token_cannot_be_read(self):
        self.write("hook.yml", "broam-url: http://x\ntoken: {}\n")
        self.triaged("Reason: the settings for Broam cannot be used.")

    def test_triage_starts_without_a_login_and_its_alert_names_that(self):
        self.write("no-login", "")
        self.triaged(self.NO_LOGIN)

    NO_LOGIN = "Reason: t3-thread-start could not make its login for T3 Code."

    def test_triage_starts_when_the_login_takes_too_long(self):
        self.write("no-login", "60")
        self.triaged(self.NO_LOGIN)

    def test_triage_with_little_time_still_names_a_slow_login(self):
        self.write("no-login", "60")
        self.triaged(self.NO_LOGIN, limit=10, STUB_T3C_SLOW="1.5")

    def test_triage_starts_with_an_old_t3c_and_names_it(self):
        self.triaged(self.NO_LOGIN, STUB_T3C="0.3.4")

    def test_triage_repeats_a_try_that_ran_out_of_time_as_the_same_request(self):
        of, slow = self.broam.of, [12]
        self.broam.of = lambda *asked: (slow and time.sleep(slow.pop())) or of(*asked)
        self.triage("handle", 1_700_000_000, 10, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1")
        [incident] = json.loads((self.dir / "triage/state.json").read_text())["incidents"].values()
        self.assertEqual((incident["state"], incident["broam_tries"]), ("pending", 1))
        self.triage("recover", 1_700_003_700)
        [asked, *more] = self.broam.asked()
        self.assertEqual(({one["request-id"] for one in more}, self.calls("t3", "thread", "start")), ({asked["request-id"]}, []))
        self.assertEqual(len(self.threads()), 1)

    def test_triage_starts_when_t3_code_refuses_the_login(self):
        self.write("t3c-refuses", "")
        self.triaged("Reason: T3 Code refused the login of t3-thread-start.")

    def test_triage_tries_broam_again_for_the_next_failure(self):
        self.write("t3c-codes", "10\n")
        self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1")
        self.triage("recover", 1_700_003_700)
        self.triage("handle", 1_700_003_800, EVENT_TYPE="dag.run.failed", DAG_NAME="weekly", DAG_RUN_ID="r2", ATTEMPT_ID="a2")
        self.assertEqual((len(self.calls("t3", "thread", "start")), len(self.calls("t3c", "thread", "start")), len(self.threads())), (1, 2, 2))

    def test_triage_tries_a_failed_turn_again_as_another_request(self):
        self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1",
                    STUB_TURN="failed")
        [thread] = self.threads()
        self.assertEqual(self.threads()[thread]["messages"], 1)
        self.triage("recover", 1_700_004_000)
        self.assertEqual({one: value["messages"] for one, value in self.threads().items()}, {thread: 2})
        self.assertEqual(len({one["request-id"] for one in self.broam.asked()}), 2)

    def test_triage_finds_the_thread_whose_turn_failed_by_its_id(self):
        event = dict(EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1", STUB_TURN="failed")
        for change, threads in (({"title": "Renamed"}, [2]), ({"settled": True}, [1, 1])):
            with self.subTest(change):
                self.triage("handle", 1_700_000_000, **event)
                state = json.loads((self.dir / "t3code.json").read_text())
                [thread] = state["threads"].values()
                thread.update(change)
                self.write("t3code.json", json.dumps(state))
                self.triage("recover", 1_700_004_000)
                self.assertEqual([one["messages"] for one in self.threads().values()], threads)
                shutil.rmtree(self.dir / "triage")
                (self.dir / "t3code.json").unlink()

    def test_triage_waits_while_it_cannot_tell_what_became_of_the_failed_thread(self):
        self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1",
                    STUB_TURN="failed")
        for n, down in enumerate(("t3-down", "show-fails"), 1):  # the second with a list that does not have it either
            self.write(down, "")
            self.triage("recover", 1_700_000_000 + 10_000 * n)
            (self.dir / down).unlink()
            self.assertEqual([one["messages"] for one in self.threads().values()], [1])
        self.triage("recover", 1_700_040_000)
        self.assertEqual([one["messages"] for one in self.threads().values()], [2])

    def test_triage_goes_by_whether_there_is_a_broam_now(self):
        """The address came or went since the turn failed."""
        there, gone = {}, {"BROAM_HOOK_CONFIG": "/dev/null"}
        for before, after in ((there, gone), (gone, there)):
            with self.subTest(after=after):
                self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1",
                            STUB_TURN="failed", **before)
                code = json.loads((self.dir / "t3code.json").read_text())
                if after is gone:  # as before there was a Broam: by its title, without a look at the thread
                    self.write("look-fails", "")
                else:
                    [thread] = code["threads"].values()
                    thread["title"] = "Renamed"
                    self.write("t3code.json", json.dumps(code))
                self.triage("recover", 1_700_010_000, **after)
                self.assertEqual([one["messages"] for one in self.threads().values()], [2])
                [incident] = json.loads((self.dir / "triage/state.json").read_text())["incidents"].values()
                self.assertEqual(incident["state"], "open")
                (self.dir / "look-fails").unlink(missing_ok=True)
                shutil.rmtree(self.dir / "triage")
                (self.dir / "t3code.json").unlink()

    def test_triage_that_is_ended_while_it_replaces_a_thread_replaces_it_once(self):
        self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1",
                    STUB_TURN="failed")
        code = json.loads((self.dir / "t3code.json").read_text())
        [failed] = code["threads"].values()
        failed["settled"] = True
        self.write("t3code.json", json.dumps(code))
        # Ended once T3 Code has the replacement, so the state is what was saved before that
        saved = self.dir / "triage/state.json"
        self.write("kill-parents", "")
        self.run_tool("dagu-failure-triage", "recover", "--config", str(self.dir / "triage.json"),
                      env={"DAGU_TRIAGE_NOW": "1700010000", "NTFY_TOPIC": "topic"})
        self.assertFalse((self.dir / "kill-parents").exists())
        [incident] = json.loads(saved.read_text())["incidents"].values()
        self.assertEqual((incident["failed_thread_id"], incident["state"]), ("", "pending"))
        code = json.loads((self.dir / "t3code.json").read_text())
        self.assertEqual(len(code["threads"]), 2)
        list(code["threads"].values())[1]["title"] = "Renamed"
        self.write("t3code.json", json.dumps(code))
        self.triage("recover", 1_700_020_000)
        self.assertEqual([one["messages"] for one in self.threads().values()], [1, 1])

    def test_triage_leaves_time_for_its_alert(self):
        """T3 Code is slow or the token is, T3 Code says nothing after that, and the alert takes a while."""
        for limit, slow, token in ((20, "3.7 30", "true"), (25, "0 30", "sleep 6.2")):
            with self.subTest(token):
                self.triage("handle", 1_700_000_000, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r1", ATTEMPT_ID="a1",
                            STUB_TURN="failed")
                (self.dir / "calls.jsonl").unlink()
                state = self.dir / "triage/state.json"
                state.write_text(state.read_text().replace('"last_alert_at"', '"was"'))
                self.write("hook.yml", f"broam-url: {self.broam.url}\ntoken: {{command: [sh, -c, '{token}; echo brm_test']}}\n")
                began = time.monotonic()
                self.triage("handle", 1_700_010_000, limit, EVENT_TYPE="dag.run.failed", DAG_NAME="nightly", DAG_RUN_ID="r2",
                            ATTEMPT_ID="a1", STUB_SLOW=slow, STUB_ALERT="8")
                self.assertLess(time.monotonic() - began, limit + 1)
                self.assertEqual(len(self.calls("ntfy")), 1)
                shutil.rmtree(self.dir / "triage")
                for name in ("t3code.json", "slow-seen"):
                    (self.dir / name).unlink()

    def test_a_deadline_stands_still_while_a_start_may_wait(self):
        """As in dependency-updates and workspace-manager."""
        code = ("import sys, time; sys.path.insert(0, sys.argv[1]); import broam_client as b; b.fail_after(1, 'job')\n"
                "with b.no_deadline(1, 'job'): time.sleep(1.5)\nprint('waited', flush=True); time.sleep(3); print('late')")
        for config, said in (("hook.yml", "waited\n"), ("none.yml", "")):
            with self.subTest(config):
                out = self.run_tool("python3", "-c", code, str(ROOT / "bin"), env={"BROAM_HOOK_CONFIG": str(self.dir / config)})
                self.assertEqual((out.returncode, out.stdout, out.stderr), (1, said, "job: not done after 1 seconds\n"))

    def test_every_start_names_its_workflow(self):
        """Without it nobody can mark the workflow as ready."""
        for script in ("dagu-failure-triage", "dependency-updates", "workspace-manager"):
            with self.subTest(script):
                self.assertIn('"--workflow"', (ROOT / "bin" / script).read_text())
        for dag in (ROOT / "sub-dags").glob("*.yml"):
            text = dag.read_text()
            if "dag: t3-thread-start\n" in text:
                with self.subTest(dag.name):
                    self.assertIn("        WORKFLOW: ", text)


GATE = {"budget": "storefront", "pool": "claude/7d", "state": "closed", "reasons": [REASON],
        "reopens": {"at": "2027-03-10T09:00:00Z", "about": False}}
OPEN = dict(GATE, state="open", reasons=[], reopens=None)
RESET = {"id": "event-1063", "type": "broam.reset.due", "at": "2027-03-08T18:00:00Z", "provider": {"id": "claude", "name": "Claude"},
         "because": "runs-out", "claim-by": "2097-03-09T16:00:00Z", "expires-at": "2097-03-12T00:00:00Z", "pool": "claude/7d"}
READY = {"id": "event-1051", "type": "broam.ready.released", "at": "2027-03-07T09:41:00Z", "launch-id": "launch-41b7", "owner": "storefront",
         "item": {"kind": "workflow", "workflow": "accessibility-pass", "workspace": {"id": "workspace-1", "name": "build-box"}}}


class Events(Case):
    def setUp(self):
        super().setUp()
        self.write("pass.yml", "steps: []\n")
        self.write("broam.yml", "gates: [storefront]\nresets: true\nready:\n  workflows: {accessibility-pass: pass}\n  owners: {docs-site: pass}\n")

    def handle(self, event, code=0):
        out = self.run_tool("broam-events", "handle", env={"EVENT_B64": base64.b64encode(json.dumps(event).encode()).decode()})
        self.assertEqual(out.returncode, code, out.stderr)
        return out.stdout + out.stderr

    def gate(self, kind, gate, event_id="event-1"):
        return {"id": event_id, "type": f"broam.gate.{kind}", "at": "2027-03-07T09:12:40Z", "gate": gate}

    def told(self):
        return [flag(call, "--title") for call in self.calls("notify-send")]

    # -- From Trowel to the workflow ---------------------------------------------------------

    def test_an_event_reaches_its_workflow_word_for_word(self):
        event = dict(RESET, provider={"id": "claude", "name": "`id` $(id) ${HOME}"})
        out = self.run_tool("broam-events", "receive", stdin=json.dumps(event))
        self.assertEqual(out.returncode, 0, out.stderr)
        [queued] = self.calls("dagu", "enqueue")
        self.assertEqual(queued["args"][-1], "/workflows/main/sub-dags/broam-event.yml")
        self.assertEqual(json.loads(base64.b64decode(json.loads(queued["stdin"])["EVENT_B64"])), event)

    def test_what_is_not_turned_on_or_not_known_does_nothing(self):
        later = {"id": "event-2001", "type": "broam.week.began", "at": "2027-03-10T09:00:20Z"}
        self.write("broam.yml", "")
        for event in (RESET, READY, self.gate("closed", GATE), later):
            self.assertEqual(self.run_tool("broam-events", "receive", stdin=json.dumps(event)).returncode, 0)
            self.handle(event)
        self.assertEqual((self.calls("dagu"), self.told(), self.broam.calls), ([], [], []))

    # -- Held resets -------------------------------------------------------------------------

    def test_a_reminder_is_told_once_however_often_it_comes(self):
        """Each call is a new process, so what was told is known after a restart."""
        for _ in range(3):
            self.handle(RESET)
        self.assertEqual(self.told(), ["Claude holds a reset that is worth claiming"])
        said = flag(self.calls("notify-send")[0], "--message")
        self.assertIn("run out about 2097-03-09 16:00 UTC", said)
        self.assertIn("Nothing claims it by itself", said)
        self.handle(dict(RESET, id="event-1064", because="expires", pool=None))
        self.assertEqual(len(self.told()), 2)

    def test_a_reminder_that_reached_nobody_is_told_later(self):
        self.write("notify-fails", "")
        self.handle(RESET, code=1)
        (self.dir / "notify-fails").unlink()
        self.handle(RESET)
        self.assertEqual(len(self.told()), 2)

    def test_a_reminder_for_a_reset_that_is_gone_is_not_told(self):
        self.handle(dict(RESET, **{"expires-at": "2020-03-12T00:00:00Z"}))
        self.assertEqual(self.told(), [])

    # -- Gates -------------------------------------------------------------------------------

    def test_a_gate_is_read_again_and_told_once_for_each_change(self):
        self.broam.gates = [GATE]
        closed = self.gate("closed", GATE)
        self.handle(closed)
        self.handle(closed)
        self.broam.gates = [OPEN]
        self.handle(closed)  # late: it is open by now
        self.handle(self.gate("opened", OPEN, "event-2"))
        self.assertEqual(self.told(), ["Budget storefront is closed on claude/7d", "Budget storefront is open on claude/7d"])
        self.assertIn("It opens 2027-03-10 09:00 UTC", flag(self.calls("notify-send")[0], "--message"))

    def test_two_gates_that_change_together_are_both_told(self):
        """Each event finds the other's gate changed as well."""
        for config, told in (("gates: [storefront]\n", 1), ("gates: all\n", 3)):
            self.write("broam.yml", config)
            first = dict(GATE, budget="docs-site")
            self.broam.gates = [first, GATE]
            self.handle(self.gate("closed", first))
            self.handle(self.gate("closed", GATE, "event-2"))
            self.assertEqual(len(self.told()), told)
            (self.dir / ".local/state/broam-events/gates.json").unlink()
        self.assertEqual(set(self.told()), {"Budget storefront is closed on claude/7d", "Budget docs-site is closed on claude/7d"})

    def test_a_rebuild_tells_nothing_twice(self):
        self.broam.gates = [GATE]
        for _ in range(2):
            self.handle(self.gate("closed", GATE))
            self.handle(RESET)
            self.rebuild()
        self.assertEqual(len(self.told()), 2)

    def test_what_the_version_before_told_is_not_told_again(self):
        self.broam.gates = [GATE]
        state = self.dir / ".local/state/broam-events"
        self.handle(self.gate("closed", GATE))
        self.handle(RESET)
        shutil.rmtree(self.dir / ".local/share")
        (state / "copied").unlink()
        self.handle(self.gate("closed", GATE))
        self.handle(RESET)
        self.assertEqual(len(self.told()), 2)

    def test_nobody_is_told_what_could_not_be_kept(self):
        """Or a retry after a rebuild would tell it again."""
        self.broam.gates = [GATE]
        copies = self.dir / ".local/share/dagu/broam-events"
        copies.mkdir(parents=True, mode=0o500)
        self.addCleanup(copies.chmod, 0o700)
        self.handle(RESET, code=1)
        self.assertEqual(self.told(), [])
        copies.chmod(0o700)
        self.handle(RESET)
        self.rebuild()
        self.handle(RESET)
        self.assertEqual(len(self.told()), 1)

    def test_a_folder_that_was_chosen_has_a_history_of_its_own(self):
        self.handle(RESET)
        for told, chosen in ((2, "other/broam-events"), (3, ".local/state/chosen")):
            self.env["BROAM_EVENTS_STATE"] = str(self.dir / chosen)
            for _ in range(2):
                self.handle(RESET)
            self.assertEqual(len(self.told()), told)
        self.assertEqual([path.name for path in (self.dir / ".local/share/dagu").iterdir()], ["broam-events"])

    def test_only_the_gates_that_were_asked_for(self):
        other = dict(GATE, budget="docs-site")
        self.broam.gates = [other]
        self.handle(self.gate("closed", other))
        self.assertEqual(self.told(), [])
        self.write("broam.yml", "gates: all\n")
        self.handle(self.gate("closed", other))
        self.assertEqual(self.told(), ["Budget docs-site is closed on claude/7d"])

    def test_the_gate_of_a_removed_budget_is_forgotten(self):
        self.broam.gates = [GATE]
        self.handle(self.gate("closed", GATE))
        removed = {"id": "event-3", "type": "broam.gate.removed", "at": "2027-03-08T11:20:00Z", "budget": "storefront", "pool": "claude/7d"}
        state = self.dir / ".local/state/broam-events/gates.json"
        self.handle(removed)  # late: the budget is back
        self.assertEqual(json.loads(state.read_text()), {"storefront claude/7d": "closed"})
        self.broam.gates = []
        self.handle(removed)
        self.assertEqual(json.loads(state.read_text()), {})
        self.broam.gates = [GATE]
        self.handle(self.gate("closed", GATE, "event-4"))
        self.assertEqual(len(self.told()), 2)

    def test_a_gate_that_cannot_be_read_fails_for_a_retry(self):
        self.broam.stop()
        self.handle(self.gate("closed", GATE), code=1)

    # -- Ready work --------------------------------------------------------------------------

    def test_ready_work_is_queued_once_for_each_event(self):
        self.handle(READY)
        self.assertIn("was queued before", self.handle(READY))
        self.handle(dict(READY, id="event-1052"))
        first, repeat, second = self.calls("dagu", "enqueue")
        self.assertEqual((flag(first, "--run-id"), first["args"][-1]), (flag(repeat, "--run-id"), str(self.dir / "pass.yml")))
        self.assertNotEqual(flag(first, "--run-id"), flag(second, "--run-id"))
        self.assertEqual(json.loads(first["stdin"]), {"LAUNCH_ID": "launch-41b7", "WORKFLOW": "accessibility-pass"})

    def test_ready_work_of_an_owner(self):
        self.handle(dict(READY, owner="docs-site", item={"kind": "owner"}))
        self.assertEqual(json.loads(self.calls("dagu", "enqueue")[0]["stdin"]), {"LAUNCH_ID": "launch-41b7", "WORKFLOW": ""})

    def test_ready_work_that_is_not_here(self):
        elsewhere = dict(READY, item=dict(READY["item"], workspace={"id": "workspace-2", "name": "docs-box"}))
        self.assertIn("another workspace", self.handle(elsewhere))
        self.handle(dict(READY, item=dict(READY["item"], workflow="another")))
        self.handle(dict(READY, item={"kind": "owner"}))
        self.assertEqual(self.calls("dagu"), [])

    # -- Trowel ------------------------------------------------------------------------------

    @unittest.skipUnless(shutil.which("trowel"), "trowel is not installed")
    def test_the_snippet_follows_what_is_turned_on(self):
        (self.dir / "trowel/conf.d").mkdir(parents=True)
        self.write("trowel/config.yml", "server: {listen: ':9090'}\nnats: {url: 'nats://127.0.0.1:4222', name: t}\n")
        self.write("workspace.yml", "workspace: build-box\n")
        snippet = self.dir / "trowel/conf.d/50-broam-events.yml"

        def trowel():
            out = self.run_tool("broam-events", "trowel")
            self.assertEqual(out.returncode, 0, out.stderr)
            return snippet.read_text() if snippet.exists() else None
        text = trowel()
        self.assertEqual([line.split()[-1] for line in text.splitlines() if "subject:" in line],
                         ["broam.gate.>", "broam.reset.due", "broam.ready.released"])
        self.assertIn("- name: build-box-broam-resets", text)
        self.write("broam.yml", "resets: true\n")
        self.assertNotIn("broam.gate", trowel())
        self.write("broam.yml", "")
        self.assertIsNone(trowel())

    def test_gates_and_ready_work_need_broams_address(self):
        (self.dir / "hook.yml").unlink()
        out = self.run_tool("broam-events", "trowel")
        self.assertEqual((out.returncode, "broam-hook setup" in out.stderr), (1, True))

    def test_a_configuration_that_means_nothing_is_refused(self):
        for text in ("gates: storefront\n", "resets: maybe\n", "ready: {workflows: {w: no-such-dag}}\n", "ready: {workflow: {w: pass}}\n"):
            with self.subTest(text):
                self.write("broam.yml", text)
                self.assertEqual(self.run_tool("broam-events", "check").returncode, 1)


def in_parts(count=8):
    names = [test.id().removeprefix("__main__.") for suite in unittest.defaultTestLoader.loadTestsFromModule(sys.modules["__main__"])
             for test in suite]
    parts = [subprocess.Popen([sys.executable, __file__, *names[part::count]], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
             for part in range(count)]
    said = [part.communicate()[0] for part in parts]
    failed = [text for text, part in zip(said, parts) if part.returncode != 0]
    print("\n".join(failed) + f"{len(names)} tests, {'FAILED' if failed else 'all passed'}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(in_parts()) if len(sys.argv) == 1 else unittest.main()
