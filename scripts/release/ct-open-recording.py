#!/usr/bin/env python3
"""Open a recording with an installed CodeTracer and require its first step.

  ct-open-recording.py replay --recording DIR --expect PATH:LINE -- PROGRAM
  ct-open-recording.py window --recording DIR --expect PATH:LINE \
      [--expect-text TEXT] [--screenshot FILE.png] -- CT [ARG...]

`replay` starts PROGRAM (the shipped `replay-server`) the way CodeTracer's
session manager does: `PROGRAM dap-server <socket>`, with this script listening
on the socket. It sends the session manager's requests (initialize, launch,
configurationDone), waits for the `stopped` event and asks for the stack: its
top frame must be PATH:LINE.

`window` starts `CT --remote-debugging-port=N [ARG...] replay -t DIR`, which is
what a user types plus a port to read the page through, and waits until the
page itself shows PATH:LINE as the current location (and, with --expect-text,
draws that source text in a visible editor). The first start asks whether to
install CodeTracer; that question is answered with its "Dismiss" button.

PATH is the end of the path, from a `/` on: what comes before it is the folder
the recording was made in.

Exit status 0 only when the expected step was seen. An early exit of the
started program, a refused request, another location and a timeout all fail,
each with the reason and the end of the program's own output. Python standard
library only: ct-verify-packages.sh runs this inside clean containers.
"""

import argparse
import base64
import json
import os
import re
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request


class Failed(Exception):
    """The recording did not open as required."""


class PageNotReady(Failed):
    """A page gave no answer this time: it is loading, or a dialog that closed."""


class Child:
    """The started program, in a process group of its own, output to a file."""

    def __init__(self, argv, directory, cwd=None):
        self.argv = argv
        self.log_path = os.path.join(directory, "program.log")
        with open(self.log_path, "wb") as log:
            try:
                self.process = subprocess.Popen(
                    argv, cwd=cwd, stdin=subprocess.DEVNULL, stdout=log,
                    stderr=subprocess.STDOUT, start_new_session=True)
            except OSError as error:
                raise Failed(f"{argv[0]} could not be started: {error}") from error

    def require_running(self):
        code = self.process.poll()
        if code is not None:
            raise Failed(f"{os.path.basename(self.argv[0])} ended early "
                         f"with status {code}")

    def output_tail(self, size=4000):
        with open(self.log_path, "rb") as log:
            log.seek(0, os.SEEK_END)
            log.seek(max(0, log.tell() - size))
            return log.read().decode("utf-8", "replace").strip()

    def stop(self):
        # The group exists as long as any member does, also after the leader
        # has gone; its id is this child's pid and nobody else's.
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(self.process.pid, sig)
            except ProcessLookupError:
                break
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        self.process.wait()


class Deadline:
    def __init__(self, seconds):
        self.seconds = seconds
        self.end = time.monotonic() + seconds

    def check(self, waiting_for):
        if time.monotonic() >= self.end:
            raise Failed(f"timed out after {self.seconds} s waiting for {waiting_for}")


def receive(connection, size, child, deadline, waiting_for):
    """Exactly `size` bytes, failing on EOF, an early exit or the deadline."""
    data = b""
    while len(data) < size:
        deadline.check(waiting_for)
        try:
            chunk = connection.recv(size - len(data))
        except socket.timeout:
            child.require_running()
            continue
        except OSError as error:
            raise Failed(f"the connection broke while waiting for {waiting_for}: "
                         f"{error}") from error
        if not chunk:
            time.sleep(0.2)
            child.require_running()
            raise Failed(f"the connection was closed while waiting for {waiting_for}")
        data += chunk
    return data


# ── the replay program, over the Debug Adapter Protocol ──────────────────────


class Dap:
    def __init__(self, connection, child, deadline):
        self.connection = connection
        self.child = child
        self.deadline = deadline
        self.sequence = 0
        self.events = []

    def read(self, waiting_for):
        header = b""
        while not header.endswith(b"\r\n\r\n"):
            header += receive(self.connection, 1, self.child, self.deadline, waiting_for)
        match = re.search(rb"Content-Length: *(\d+)", header, re.IGNORECASE)
        if match is None:
            raise Failed(f"malformed message header {header!r}")
        return json.loads(receive(self.connection, int(match.group(1)), self.child,
                                  self.deadline, waiting_for))

    def request(self, command, arguments):
        self.sequence += 1
        body = json.dumps({"type": "request", "seq": self.sequence,
                           "command": command, "arguments": arguments}).encode()
        self.connection.sendall(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        waiting_for = f"the answer to {command}"
        while True:
            message = self.read(waiting_for)
            if message.get("type") == "event":
                self.events.append(message)
            elif (message.get("type") == "response"
                  and message.get("request_seq") == self.sequence):
                if message.get("success") is not True:
                    raise Failed(f"{command} was refused: {json.dumps(message)[:1500]}")
                return message.get("body") or {}

    def wait_for_event(self, name):
        while True:
            for message in self.events:
                if message.get("event") == name:
                    return
            self.events.append(self.read(f"the {name} event"))


def recording_file(directory):
    names = sorted(n for n in os.listdir(directory) if n.endswith(".ct"))
    if len(names) != 1:
        raise Failed(f"{directory} must hold exactly one .ct recording, found {names}")
    return names[0]


def is_expected(got, expected):
    return got == expected or got.endswith("/" + expected)


def check_replay(options, directory):
    socket_path = os.path.join(directory, "replay.sock")
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(socket_path)
    listener.listen(1)
    listener.settimeout(0.5)
    deadline = Deadline(options.timeout)
    child = Child(options.command + ["dap-server", socket_path], directory)
    try:
        while True:
            deadline.check("the replay program to connect")
            try:
                connection, _ = listener.accept()
                break
            except socket.timeout:
                child.require_running()
        connection.settimeout(0.5)
        dap = Dap(connection, child, deadline)
        dap.request("initialize", {})
        dap.request("launch", {"traceFolder": options.recording, "program": "main",
                               "pid": os.getpid(),
                               "trace_file": recording_file(options.recording)})
        dap.request("configurationDone", {})
        dap.wait_for_event("stopped")
        frames = dap.request("stackTrace", {"threadId": 1}).get("stackFrames") or []
        if not frames:
            raise Failed("the replay program stopped, but its stack is empty")
        top = frames[0]
        got = f"{(top.get('source') or {}).get('path')}:{top.get('line')}"
        if not is_expected(got, options.expect):
            raise Failed(f"the first step is {got}, expected {options.expect}")
        return f"the replay program stopped at {got}"
    except Failed as error:
        raise Failed(f"{error}\n--- output of {options.command[0]}:\n"
                     f"{child.output_tail()}") from error
    finally:
        child.stop()


# ── the window, read through its own page ────────────────────────────────────

# What the page shows: the location the status bar holds (`path:line#ticks`;
# rendered also where the design hides it) and the text of the editors that
# have a box on the screen. Monaco draws spaces as U+00A0.
PAGE_STATE = r"""(() => {
  const text = (e) => (e.textContent || '').replace(/\u00a0/g, ' ').trim();
  const location = document.querySelector('.location-path');
  const lines = [...document.querySelectorAll('.monaco-editor .view-line')]
    .filter((e) => { const b = e.getBoundingClientRect(); return b.width > 0 && b.height > 0; })
    .map(text).filter((t) => t.length > 0);
  return JSON.stringify({
    title: document.title,
    dismissed: (() => {
      if (document.title !== 'Install CodeTracer') return false;
      const button = [...document.querySelectorAll('button, [class*=button]')]
        .find((e) => text(e) === 'Dismiss');
      if (button === undefined) return false;
      button.click();
      return true;
    })(),
    location: location === null ? null : text(location),
    lines: lines.slice(0, 200),
    body: document.body === null ? '' : document.body.innerText.slice(0, 1500),
  });
})()"""


class Page:
    """One DevTools connection: a WebSocket client for text messages."""

    def __init__(self, url, child, deadline):
        match = re.fullmatch(r"ws://([^:/]+):(\d+)(/.*)", url)
        if match is None:
            raise Failed(f"unexpected page address {url}")
        host, port, path = match.group(1), int(match.group(2)), match.group(3)
        self.child = child
        self.deadline = deadline
        self.sequence = 0
        self.connection = socket.create_connection((host, port), timeout=10)
        self.connection.settimeout(0.5)
        key = base64.b64encode(os.urandom(16)).decode()
        self.connection.sendall(
            f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\n"
            f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n".encode())
        header = b""
        while not header.endswith(b"\r\n\r\n"):
            header += self._receive(1)
        if b" 101 " not in header.split(b"\r\n", 1)[0]:
            raise PageNotReady(f"the page refused the connection: {header[:200]!r}")

    def _receive(self, size):
        try:
            return receive(self.connection, size, self.child, self.deadline,
                           "the page to answer")
        except Failed as error:
            self.child.require_running()
            self.deadline.check("the page to answer")
            raise PageNotReady(str(error)) from error

    def _send(self, payload, opcode=1):
        mask = os.urandom(4)
        size = len(payload)
        if size < 126:
            header = struct.pack("!BB", 0x80 | opcode, 0x80 | size)
        elif size < 65536:
            header = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, size)
        else:
            header = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, size)
        self.connection.sendall(
            header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def _message(self):
        data = b""
        while True:
            first, second = self._receive(2)
            size = second & 0x7F
            if size == 126:
                size = struct.unpack("!H", self._receive(2))[0]
            elif size == 127:
                size = struct.unpack("!Q", self._receive(8))[0]
            payload = self._receive(size)
            opcode = first & 0x0F
            if opcode == 8:
                raise PageNotReady("the page closed the connection")
            if opcode == 9:
                self._send(payload, opcode=10)
            elif opcode in (0, 1, 2):
                data += payload
                if first & 0x80:
                    return json.loads(data)

    def call(self, method, **params):
        self.sequence += 1
        self._send(json.dumps({"id": self.sequence, "method": method,
                               "params": params}).encode())
        while True:
            message = self._message()
            if message.get("id") == self.sequence:
                if "error" in message:
                    raise PageNotReady(f"{method}: {message['error']}")
                return message["result"]

    def state(self):
        result = self.call("Runtime.evaluate", expression=PAGE_STATE, returnByValue=True)
        if "exceptionDetails" in result:
            raise PageNotReady(f"reading the page failed: {result['exceptionDetails']}")
        return json.loads(result["result"]["value"])


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def page_addresses(port):
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(f"http://127.0.0.1:{port}/json/list", timeout=5) as answer:
            targets = json.load(answer)
    except (OSError, ValueError):
        return []
    return [target["webSocketDebuggerUrl"] for target in targets
            if target.get("type") == "page" and "webSocketDebuggerUrl" in target
            and not target.get("url", "").startswith("devtools:")]


def save_screenshot(page, path):
    try:
        page.deadline = Deadline(20)
        picture = page.call("Page.captureScreenshot", format="png")["data"]
        with open(path, "wb") as out:
            out.write(base64.b64decode(picture))
    except (Failed, OSError) as error:
        print(f"no screenshot: {error}", file=sys.stderr)


def check_window(options, directory):
    port = free_port()
    argv = (options.command[:1] + [f"--remote-debugging-port={port}"]
            + options.command[1:] + ["replay", "-t", options.recording])
    wanted = f"the window to show {options.expect}" + (
        f" with `{options.expect_text}`" if options.expect_text else "")
    deadline = Deadline(options.timeout)
    # Started in an empty folder, so that a source the window shows can only
    # come from the recording's own copies.
    elsewhere = os.path.join(directory, "elsewhere")
    os.mkdir(elsewhere)
    child = Child(argv, directory, cwd=elsewhere)
    pages = {}
    states = {}
    unread = None
    try:
        while True:
            deadline.check(wanted)
            child.require_running()
            addresses = page_addresses(port)
            for address in [a for a in pages if a not in addresses]:
                del pages[address], states[address]
            for address in addresses:
                try:
                    if address not in pages:
                        pages[address] = Page(address, child, deadline)
                        states[address] = None
                    state = states[address] = pages[address].state()
                except (PageNotReady, OSError) as error:
                    unread = str(error)
                    pages.pop(address, None)
                    states.pop(address, None)
                    continue
                location = (state["location"] or "").split("#", 1)[0]
                shown = (options.expect_text is None
                         or any(options.expect_text in line for line in state["lines"]))
                if is_expected(location, options.expect) and shown:
                    return f"the window shows {location}" + (
                        f" and draws `{options.expect_text}`" if options.expect_text else "")
            time.sleep(0.5)
    except Failed as error:
        seen = json.dumps(list(states.values()))[:3000]
        raise Failed(f"{error}\n--- the pages: {seen}\n"
                     f"--- the last failed look at a page: {unread}\n--- output of {argv[0]}:\n"
                     f"{child.output_tail()}") from error
    finally:
        if pages and options.screenshot:
            save_screenshot(list(pages.values())[-1], options.screenshot)
        child.stop()


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("mode", choices=("replay", "window"))
    parser.add_argument("--recording", required=True)
    parser.add_argument("--expect", required=True, metavar="PATH:LINE")
    parser.add_argument("--expect-text")
    parser.add_argument("--screenshot")
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("command", nargs="+")
    options = parser.parse_args()
    # The programs start in folders of their own.
    options.recording = os.path.abspath(options.recording)
    check = check_replay if options.mode == "replay" else check_window
    with tempfile.TemporaryDirectory(prefix="ct-open-") as directory:
        try:
            print(f"ok  {check(options, directory)}")
        except Failed as error:
            print(f"FAILED ({options.mode}): {error}", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
