"""Asks Broam (https://github.com/wyrd-company/broam) for the scripts in this folder.

Broam divides the weekly limits of the coding-agent subscriptions into budgets. This is
the caller's side of its automation interface, docs/specifications/http-api.openapi.yml
there: `POST /v1/starts` says everything that a caller has to do.

A workspace has Broam when its hook file does: $BROAM_HOOK_CONFIG, or /etc/broam/hook.yml
and then ~/.config/broam/hook.yml, whose values win. `broam-hook setup` writes the second.
With no file, or none that names `broam-url`, `load()` gives None and nobody asks. The same
goes for an address without a `token`: the workspace has yet to join, or its join failed.

What a workspace does with Broam's events is in /workflows/local/broam.yml
($BROAM_WORKFLOWS_CONFIG); skills/broam describes it.
"""

from __future__ import annotations

import contextlib
import fcntl
import http.client
import json
import os
import re
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Iterator
from urllib.parse import quote, urlsplit

FIRST_ANSWER = 5.0  # seconds for the first request, which is sent twice
SILENCE = 120.0  # seconds without an answer after which a waiting start is given up
POLL = 50  # seconds that one request waits for an admission


class Misconfigured(Exception):
    """This workspace's own settings cannot be used."""


class Silent(Exception):
    """Broam gave no answer: none at all, a status from 500 up, or one that is not its own."""

    never_arrived = False  # whether it is sure that no request reached Broam


class Refused(Exception):
    """Broam's answer with a status from 400 to 499."""

    def __init__(self, status: int, code: str, message: str) -> None:
        super().__init__(f"{message} ({code})")
        self.status, self.code = status, code


class StillWaiting(Exception):
    """The start still waits, and the caller waits no longer."""


def env(name: str, default: str) -> str:
    return os.environ.get(name) or default


class Kept:
    """Small files in `folder`, which is in ~/.local/state, and a copy of each in Dagu's folder.

    A rebuild of the container empties most of ~/.local/state and keeps Dagu's folder, where
    Dagu leaves alone what is not its own. The files are used where they always were, so a
    process of a version without copies shares them. `sync` brings the copies back after a
    rebuild, and takes over what such a process wrote or removed.

    `places` are the folders in `folder` that have files, and `names` is what a finished file
    is called. A folder that somebody chose, also by XDG_STATE_HOME, has no copies."""

    def __init__(self, folder: str, places: tuple[str, ...], names: str, *, is_chosen: bool = False) -> None:
        self.folder, self.places, self.names = folder, places, re.compile(names)
        is_chosen = is_chosen or bool(os.environ.get("XDG_STATE_HOME"))
        self.copies = None if is_chosen else os.path.join(os.path.expanduser("~/.local/share/dagu"), os.path.basename(folder))

    @contextlib.contextmanager
    def alone(self) -> Iterator[None]:
        os.makedirs(self.folder, exist_ok=True)
        with open(os.path.join(self.folder, "copying"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def files(self, folder: str) -> dict[str, tuple[int, int]]:
        found = {}
        for place in self.places:
            try:
                names = os.listdir(os.path.join(folder, place))
            except FileNotFoundError:
                continue
            for name in filter(self.names.fullmatch, names):
                with contextlib.suppress(FileNotFoundError):  # removed just now
                    about = os.stat(os.path.join(folder, place, name))
                    found[os.path.join(place, name)] = about.st_mtime_ns, about.st_size
        return found

    def put(self, path: str, data: bytes, mtime: int | None = None) -> int:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if mtime is not None:
            os.utime(tmp, ns=(mtime, mtime))
        mtime = os.stat(tmp).st_mtime_ns
        os.replace(tmp, path)
        return mtime

    def copy(self, name: str, source: str, target: str) -> None:
        with contextlib.suppress(FileNotFoundError):  # removed just now
            with open(os.path.join(source, name), "rb") as f:
                data, mtime = f.read(), os.fstat(f.fileno()).st_mtime_ns
            self.put(os.path.join(target, name), data, mtime)

    def sync(self) -> None:
        """Before anything is read, or told to anybody. Raises OSError when the files or their
        copies cannot be used."""
        if self.copies is None:
            return
        with self.alone():
            self.put(os.path.join(self.copies, "written"), b"")
            there, copied = self.files(self.folder), self.files(self.copies)
            is_restored = os.path.join(self.folder, "copied")  # gone with the rest at a rebuild
            if not os.path.exists(is_restored):
                for name in copied.keys() - there.keys():
                    self.copy(name, self.copies, self.folder)
                open(is_restored, "w").close()
                there = self.files(self.folder)
            for name, about in there.items():
                if copied.get(name) != about:
                    self.copy(name, self.folder, self.copies)
            for name in copied.keys() - there.keys():
                os.remove(os.path.join(self.copies, name))

    def write(self, path: str, text: str) -> None:
        with self.alone():
            mtime = self.put(path, text.encode())
            if self.copies is not None:
                self.put(os.path.join(self.copies, os.path.relpath(path, self.folder)), text.encode(), mtime)

    def drop(self, path: str) -> None:
        with self.alone():
            for one in (path, self.copies and os.path.join(self.copies, os.path.relpath(path, self.folder))):
                with contextlib.suppress(FileNotFoundError):
                    if one:
                        os.remove(one)


def read_yaml(path: str) -> dict[str, Any]:
    # Trowel and Dagu's notification command run with a short PATH
    yq = shutil.which("yq") or "/home/linuxbrew/.linuxbrew/bin/yq"
    try:
        out = subprocess.run([yq, "-o=json", ".", path], capture_output=True, text=True)
    except OSError as exc:
        raise Misconfigured(f"{path} cannot be read: {exc}") from exc
    if out.returncode != 0:
        # Its message can quote the line, and the file can hold a token
        raise Misconfigured(f"{path} is not YAML that yq can read")
    value = json.loads(out.stdout or "null") or {}
    if not isinstance(value, dict):
        raise Misconfigured(f"{path} has to hold settings by their names")
    return value


def hook_files() -> list[str]:
    named = os.environ.get("BROAM_HOOK_CONFIG")
    if named:
        return [named]
    own = os.environ.get("XDG_CONFIG_HOME") or ""
    own = own if os.path.isabs(own) else os.path.expanduser("~/.config")
    return ["/etc/broam/hook.yml", os.path.join(own, "broam/hook.yml")]


def beside(file: str, path: str) -> str:
    """A path in a settings file: `~/` is the home folder, and a relative one starts at the file's."""
    return os.path.join(os.path.dirname(os.path.abspath(file)), os.path.expanduser(path))


def read_token(source: Any, vault: Any, file: str) -> str:
    if not isinstance(source, dict) or len(source) != 1:
        raise Misconfigured(f"{file}: `token` has to name one source")
    [(kind, value)] = source.items()
    if kind == "value":
        text = str(value)
    elif kind == "file":
        try:
            with open(beside(file, str(value)), encoding="utf-8") as f:
                text = f.read()
        except OSError as exc:
            raise Misconfigured(f"the token's file {value} cannot be read: {exc.strerror}") from exc
    elif kind == "command":
        text = printed([str(part) for part in value], file)
    elif kind == "vault" and (vault or {}).get("address") and ((vault.get("auth") or {}).get("mode") or "none") == "none":
        address = str(vault["address"])
        text = printed(["bao", "kv", "get", f"-mount={value.get('mount') or 'secret'}", f"-field={value['key']}",
                        str(value["path"])], file, BAO_ADDR=address, VAULT_ADDR=address)
    else:
        raise Misconfigured(f"{file}: these scripts read `token` from `value`, `file`, `command`, or `vault` "
                            "with an address and no sign-in")
    if not text.strip():
        raise Misconfigured(f"{file}: the source of `token` is empty")
    if not re.fullmatch(r"[!-~]+", text.strip()):  # else the error about the header quotes it
        raise Misconfigured(f"{file}: the source of `token` gives more than one word of plain text")
    return text.strip()


def printed(command: list[str], file: str, **more: str) -> str:
    try:
        out = subprocess.run(command, capture_output=True, text=True, timeout=10, env={**os.environ, **more},
                             cwd=os.path.dirname(os.path.abspath(file)))
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Misconfigured(f"{command[0]}, which gives the token, failed: {type(exc).__name__}") from exc
    if out.returncode != 0:  # what it printed can hold the token
        raise Misconfigured(f"{command[0]}, which gives the token, failed with status {out.returncode}")
    return out.stdout


def hook_settings() -> tuple[dict[str, Any], dict[str, str]]:
    """The settings, and the file that each came from."""
    settings: dict[str, Any] = {}
    came_from: dict[str, str] = {}
    for path in hook_files():
        if os.path.exists(path):
            values = read_yaml(path)
            settings.update(values)
            came_from.update({name: path for name in values})
    return settings, came_from


def load() -> Broam | None:
    """Broam as this workspace reaches it, or None when nothing gives its address."""
    settings, came_from = hook_settings()
    if not settings.get("broam-url") or "token" not in settings:
        return None
    ca = settings.get("ca-file")
    return Broam(
        str(settings["broam-url"]),
        read_token(settings.get("token"), settings.get("vault"), came_from.get("token", came_from["broam-url"])),
        beside(came_from["ca-file"], str(ca)) if ca else None,
    )


class Broam:
    def __init__(self, url: str, token: str, ca_file: str | None = None) -> None:
        self.url = url.rstrip("/")
        self._token = token
        self._ca_file = ca_file

    # Straight to Broam as its hook asks it: through no proxy of the environment, which
    # would see the token, and to no address that a redirect names
    def _exchange(self, method: str, path: str, body: Any, timeout: float) -> tuple[int, bytes]:
        at = urlsplit(self.url)
        if at.scheme == "https":
            context = ssl.create_default_context()
            if self._ca_file:
                context.load_verify_locations(self._ca_file)
            connection: http.client.HTTPConnection = http.client.HTTPSConnection(
                at.hostname or "", at.port, timeout=timeout, context=context)
        else:
            connection = http.client.HTTPConnection(at.hostname or "", at.port, timeout=timeout)
        try:
            headers = {"authorization": f"Bearer {self._token}", "accept": "application/json"}
            data = None
            if body is not None:
                headers["content-type"] = "application/json"
                data = json.dumps(body).encode()
            connection.request(method, at.path + path, body=data, headers=headers)
            answer = connection.getresponse()
            return answer.status, answer.read()
        finally:
            connection.close()

    def call(self, method: str, path: str, body: Any = None, *, timeout: float = FIRST_ANSWER) -> Any:
        """Broam's answer. Raises Refused, or Silent after `timeout` seconds in all: a name
        that does not resolve and an answer that trickles in are over by then as well."""
        got: list[Any] = []

        def ask() -> None:
            try:
                got.append(self._exchange(method, path, body, timeout))
            except (OSError, http.client.HTTPException, ValueError) as exc:
                got.append(exc)

        asking = threading.Thread(target=ask, daemon=True)
        asking.start()
        asking.join(timeout)
        if not got:
            raise Silent(f"no answer within {timeout:g} seconds")
        if isinstance(got[0], Exception):
            silent = Silent(str(got[0]) or type(got[0]).__name__)
            silent.never_arrived = isinstance(got[0], (ConnectionRefusedError, socket.gaierror))
            raise silent
        status, raw = got[0]
        if status == 204:
            return None
        try:
            value = json.loads(raw)
        except ValueError:
            value = None
        if status == 200 and isinstance(value, dict):
            return value
        error = value.get("error") if isinstance(value, dict) else None
        if 400 <= status < 500 and isinstance(error, dict) and error.get("code"):
            raise Refused(status, str(error["code"]), str(error.get("message") or ""))
        raise Silent(f"status {status}, which is no answer of Broam's")

    def start(
        self,
        request: dict[str, Any],
        *,
        wait_limit: float | None,
        say: Callable[[str], None],
    ) -> dict[str, Any]:
        """The admitted start for `request`, after waiting for it when Broam says to. Raises
        Silent when Broam cannot be reached, as `POST /v1/starts` defines that, Refused, and
        StillWaiting once the start has waited `wait_limit` seconds."""
        began = time.monotonic()
        answer = self._ask(request)
        heard = time.monotonic()
        said = ""
        while answer["status"] == "waiting":
            words = waiting_words(answer)
            if words != said:
                say(f"waits for its budget: {words}")
                said = words
            now = time.monotonic()
            left = POLL if wait_limit is None else began + wait_limit - now
            if left <= 0:
                raise StillWaiting(words)
            silence = heard + SILENCE - now
            if silence <= 0:
                raise Silent(f"no answer for {SILENCE:g} seconds")
            wait = int(max(1, min(POLL, left, silence)))
            path = f"/v1/starts/{quote(answer['start'], safe='')}?wait={wait}"
            try:
                answer = checked(self.call("GET", path, timeout=min(wait + 5, silence)))
                heard = time.monotonic()
            except Silent:
                time.sleep(1)
            except Refused as exc:
                if exc.code != "unknown-start":
                    raise
                answer = self._ask(request)  # it lost what it knew, and asking again puts it back
                heard = time.monotonic()
        return answer

    def _ask(self, request: dict[str, Any]) -> dict[str, Any]:
        never_arrived = True
        for last in (False, True):
            try:
                return checked(self.call("POST", "/v1/starts", request))
            except Silent as exc:
                exc.never_arrived = never_arrived = never_arrived and exc.never_arrived
                if last:
                    raise
        raise AssertionError

    def withdraw(self, start: str) -> bool:
        """Gives a start up. False when its run has begun, so that it cannot be."""
        try:
            self.call("DELETE", f"/v1/starts/{quote(start, safe='')}")
        except Refused as exc:
            if exc.code == "start-begun":
                return False
            if exc.code != "unknown-start":  # withdrawn before
                raise
        return True

    def gates(self) -> list[dict[str, Any]]:
        return self.call("GET", "/v1/gates", timeout=15)["gates"]

    def work_type(self, thread: str) -> str:
        """The kind of work that Broam has a thread down for, or nothing."""
        try:
            known = self.call("GET", f"/v1/budgets?thread={quote(thread, safe='')}").get("thread") or {}
        except (Silent, Refused):
            return ""
        return str(((known.get("label") or {}).get("work-type") or {}).get("value") or "")


def checked(answer: Any) -> dict[str, Any]:
    """An answer about a start that has what its reader needs. Another is none of Broam's."""
    needed = {
        "waiting": ("start",),
        "admitted": ("start", "model", "thread-id", "command-id", "message-id"),
    }.get(answer.get("status") if isinstance(answer, dict) else None)
    if needed is None or any(not answer.get(name) for name in needed):
        raise Silent("an answer about a start that Broam does not define")
    return answer


def waiting_words(answer: dict[str, Any]) -> str:
    reasons = "; ".join(str(one.get("text")) for one in answer.get("reasons") or []) or "Broam gives no reason"
    reopens = answer.get("reopens") or {}
    if not reopens.get("at"):
        return reasons
    return f"{reasons}. Free {'about ' if reopens.get('about') else ''}{when(reopens['at'])}"


def when(time_in_utc: str) -> str:
    """`2027-03-10T09:00:00Z` as `2027-03-10 09:00 UTC`."""
    return f"{time_in_utc[:16].replace('T', ' ')} UTC"


def has_broam() -> bool:
    """Whether starts go through Broam here, also when they fail because its settings are wrong.
    It reads no token, which can take a while."""
    try:
        return bool(hook_settings()[0].get("broam-url"))
    except Misconfigured:
        return True


def workflows_config() -> tuple[str, dict[str, Any]]:
    path = env("BROAM_WORKFLOWS_CONFIG", "/workflows/local/broam.yml")
    return path, (read_yaml(path) if os.path.exists(path) else {})


def fail_after(seconds: int, what: str) -> None:
    """Ends this process when it is not done in so many seconds. 0 takes that back. A DAG's
    own timeout would count the wait for a budget as well."""
    def over(*_: Any) -> None:
        print(f"{what}: not done after {seconds} seconds", file=sys.stderr)
        raise SystemExit(1)

    signal.signal(signal.SIGALRM, over)
    signal.alarm(seconds)


@contextlib.contextmanager
def no_deadline(seconds: int, what: str) -> Iterator[None]:
    """Around a start that may wait for a budget: `fail_after` stands still for it, and
    begins anew. In a workspace without Broam it goes on."""
    try:
        waits = load() is not None
    except Misconfigured:  # the start says so
        waits = False
    if waits:
        fail_after(0, what)
    try:
        yield
    finally:
        if waits:
            fail_after(seconds, what)
