"""``DaemonConnection`` speaks the daemon's wire protocol over a real socket.

The connection is the Python API's whole boundary with the backend-manager
daemon. These tests pin what the daemon receives and what a caller gets back:

* framing: the DAP base protocol, a ``Content-Length`` header that counts the
  bytes of a UTF-8 JSON body
  (https://microsoft.github.io/debug-adapter-protocol/overview#base-protocol),
  including a body longer than one read, several messages in one read, a
  frame without the header, and a daemon that closes in mid-message;
* ``send_request``: the DAP request it writes, numbered 1, 2, ... as the DAP
  specification numbers a client's messages, the response it returns (the
  one whose ``request_seq`` is its ``seq``; events and other responses are
  skipped), and ``hostSourceReads``, added only to requests that name a
  trace (``tracePath``) and never to the caller's own dict;
* reaching the daemon by socket path, or through a connection the daemon
  handed to a confined script as an inherited descriptor (``socket_fd``),
  the ``TraceError`` when neither works, and ``close``;
* the parts of ``default_daemon_socket_path`` that
  ``test_daemon_socket_path.py`` cannot reach on a Linux host: the Windows and
  macOS defaults, and environment values that are not valid Unicode.

No mocks: each test plays the daemon on the other end of a real Unix socket,
``socket.socketpair()`` for an inherited descriptor and a listening socket for
a path. The daemon's side writes its whole answer before the call that reads
it, then shuts its writing side, so no test needs a thread or a timer: a read
that would wait for bytes that never come gets end of file and fails. (One
test uses a socket that keeps message boundaries, to show that an empty read
ends ``receive()``; its comment says why.)
"""

from __future__ import annotations

import json
import os
import re
import shutil
import socket
import sys
import tempfile
import warnings
from pathlib import Path
from typing import Callable, Iterator

import pytest

from codetracer.connection import DaemonConnection, default_daemon_socket_path
from codetracer.exceptions import TraceError

pytestmark = pytest.mark.skipif(
    not hasattr(socket, "AF_UNIX"), reason="the daemon connection is a Unix domain socket"
)

DAEMON_VARIABLES = (
    "CODETRACER_DAEMON_SOCK",
    "CODETRACER_DAEMON_SOCKET",
    "CODETRACER_DAEMON_CONFIG",
    "CODETRACER_TMP_PATH",
    "CODETRACER_HOME",
)

#: Socket buffer room for the longest message a test writes before the
#: connection reads it (macOS gives a Unix socket 8 KiB by default).
BUFFER_BYTES = 1 << 18

PING = {"type": "request", "command": "ct/ping", "seq": 1}


@pytest.fixture(autouse=True)
def env(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> pytest.MonkeyPatch:
    """No daemon variable set, HOME and TMPDIR in scratch.

    A connection made without a socket path then resolves a socket in scratch,
    never a running daemon's.
    """
    for name in DAEMON_VARIABLES:
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("HOME", str(tmp_path / "user-home"))
    monkeypatch.setenv("TMPDIR", str(tmp_path / "tmpdir"))
    return monkeypatch


def frame(message: dict) -> bytes:
    """*message* as the daemon writes it (``DapParser::to_bytes`` in
    ``src/backend-manager/src/dap_parser.rs``): compact UTF-8 JSON with
    non-ASCII text unescaped, after a ``Content-Length`` that counts bytes."""
    body = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return b"Content-Length: %d\r\n\r\n" % len(body) + body


def output_event(seq: int, text: str) -> dict:
    """An ``output`` event, which the daemon may send at any time."""
    return {"seq": seq, "type": "event", "event": "output", "body": {"output": text}}


def answer(request_seq: int, command: str, seq: int = 100) -> dict:
    """The daemon's successful response to the request numbered *request_seq*."""
    return {
        "seq": seq,
        "type": "response",
        "request_seq": request_seq,
        "success": True,
        "command": command,
    }


def drain(daemon: socket.socket) -> tuple[bytes, bool]:
    """The bytes the connection has written to *daemon* so far, and whether
    the connection has closed its side.

    Reads without waiting: a Unix socket has queued what one side writes on
    the other side before the write returns.
    """
    data = b""
    while True:
        try:
            chunk = daemon.recv(65536, socket.MSG_DONTWAIT)
        except BlockingIOError:
            return data, False
        if not chunk:
            return data, True
        data += chunk


def frames_received(daemon: socket.socket) -> list[dict]:
    """The messages the connection has sent to *daemon*, read as the daemon does."""
    data, _ = drain(daemon)
    messages = []
    while data:
        header, end_of_header, rest = data.partition(b"\r\n\r\n")
        assert end_of_header, f"no end of header in {data!r}"
        field = re.fullmatch(rb"Content-Length: (\d+)", header)
        assert field, f"not a DAP header: {header!r}"
        length = int(field.group(1))
        assert len(rest) >= length, f"the body is shorter than {length} bytes: {rest!r}"
        messages.append(json.loads(rest[:length].decode("utf-8")))
        data = rest[length:]
    return messages


@pytest.fixture
def connect_inherited() -> Iterator[Callable[..., tuple[DaemonConnection, socket.socket]]]:
    """Connect as a confined script does: through an inherited descriptor.

    Returns ``(connection, daemon)``: a connected :class:`DaemonConnection`
    that adopted one end of a socket pair (``socket_fd``), and the other end,
    which the test reads and writes as the daemon.
    """
    connections: list[DaemonConnection] = []
    daemon_ends: list[socket.socket] = []

    def connect(**options) -> tuple[DaemonConnection, socket.socket]:
        daemon, script_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        daemon_ends.append(daemon)
        for end in (daemon, script_end):
            end.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, BUFFER_BYTES)
            end.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, BUFFER_BYTES)
        connection = DaemonConnection(socket_fd=script_end.detach(), **options)
        connections.append(connection)
        connection.connect()
        return connection, daemon

    yield connect
    for connection in connections:
        connection.close()
    for daemon in daemon_ends:
        daemon.close()


@pytest.fixture
def socket_dir(tmp_path: Path) -> Iterator[Path]:
    """A directory whose socket paths fit ``sun_path`` (104 bytes on macOS)."""
    if len(str(tmp_path / "d.sock")) < 100:
        yield tmp_path
        return
    short = Path(tempfile.mkdtemp(prefix="ct-", dir="/tmp"))
    yield short
    shutil.rmtree(short, ignore_errors=True)


@pytest.fixture
def listener(socket_dir: Path) -> Iterator[tuple[Path, socket.socket]]:
    """A daemon listening at a socket path; its ``accept()`` never waits."""
    path = socket_dir / "d.sock"
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(str(path))
    server.listen(4)
    server.setblocking(False)
    yield path, server
    server.close()


# ---------------------------------------------------------------------------
# Framing
# ---------------------------------------------------------------------------


def test_send_writes_the_message_after_a_content_length_header(connect_inherited):
    connection, daemon = connect_inherited()
    message = {
        "type": "request",
        "command": "ct/open-trace",
        "seq": 7,
        "arguments": {"tracePath": "/recordings/naïve"},
    }
    connection.send(message)
    data, closed = drain(daemon)
    header, _, body = data.partition(b"\r\n\r\n")
    assert header == b"Content-Length: %d" % len(body)
    assert json.loads(body.decode("utf-8")) == message
    assert not closed


def test_receive_returns_a_message_whose_length_counts_utf8_bytes(connect_inherited):
    connection, daemon = connect_inherited()
    # Non-ASCII text makes the body longer in bytes than in characters.
    message = output_event(3, "naïve → ✓\n")
    daemon.sendall(frame(message))
    # Nothing follows: receive() must stop at the end of the message rather
    # than read on (it would get end of file).
    daemon.shutdown(socket.SHUT_WR)
    assert connection.receive() == message


@pytest.mark.parametrize(
    "before, after, part",
    [
        (b"Content-Length: 2\r\n", b"\r\n{}", "header"),
        (b"Content-Length: 2\r\n\r\n{", b"}", "body"),
    ],
    ids=["mid-header", "mid-body"],
)
def test_receive_stops_at_an_empty_read(before, after, part):
    # An empty read is how a socket says the daemon has closed. On the daemon's
    # stream socket nothing can follow it, so a receive() that read on would
    # spin for ever; on a socket that keeps message boundaries an empty record
    # can have more after it, which shows in one call, without a timer, that
    # receive() stops at the empty read.
    try:
        daemon, script_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    except (AttributeError, OSError):
        pytest.skip("no SOCK_SEQPACKET Unix sockets on this platform")
    connection = DaemonConnection(socket_fd=script_end.detach())
    try:
        connection.connect()
        for record in (before, b"", after):
            daemon.send(record)
        with pytest.raises(TraceError, match=f"closed while reading message {part}"):
            connection.receive()
    finally:
        connection.close()
        daemon.close()


def test_messages_that_arrive_in_one_read_are_returned_one_at_a_time(connect_inherited):
    connection, daemon = connect_inherited()
    messages = [output_event(seq, f"line {seq}\n") for seq in (1, 2, 3)]
    daemon.sendall(b"".join(frame(message) for message in messages))
    daemon.shutdown(socket.SHUT_WR)
    assert [connection.receive() for _ in messages] == messages
    # The daemon closed after the last one.
    with pytest.raises(TraceError, match="closed while reading message header"):
        connection.receive()


def test_a_message_longer_than_one_read_is_put_together(connect_inherited):
    connection, daemon = connect_inherited()
    # A source file's text: far more than one read of the socket returns.
    message = dict(answer(1, "ct/py-read-source"), body={"text": "x = 1\n" * 10_000})
    daemon.sendall(frame(message))
    daemon.shutdown(socket.SHUT_WR)
    assert connection.receive() == message


@pytest.mark.parametrize(
    "header",
    [b"Content-Type: application/json\r\n\r\n", b"\r\n\r\n"],
    ids=["another-field", "no-field"],
)
def test_a_frame_without_a_content_length_header_is_refused(connect_inherited, header):
    connection, daemon = connect_inherited()
    daemon.sendall(header + b"{}")
    daemon.shutdown(socket.SHUT_WR)
    with pytest.raises(TraceError, match="Missing Content-Length header"):
        connection.receive()


@pytest.mark.parametrize(
    "written, part",
    [
        (b"Content-Length: 12\r\n", "header"),
        (b'Content-Length: 12\r\n\r\n{"seq":', "body"),
    ],
    ids=["mid-header", "mid-body"],
)
def test_a_daemon_that_closes_in_mid_message_is_an_error(connect_inherited, written, part):
    connection, daemon = connect_inherited()
    daemon.sendall(written)
    daemon.shutdown(socket.SHUT_WR)
    with pytest.raises(TraceError, match=f"closed while reading message {part}"):
        connection.receive()


# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------


def test_send_request_returns_the_response_to_its_own_request(connect_inherited):
    connection, daemon = connect_inherited()
    expected = dict(answer(1, "ct/ping", seq=3), body={"pong": True})
    daemon.sendall(
        # An event whose own seq happens to be the request's: not an answer.
        frame(output_event(1, "loading\n"))
        # The answer to some other request.
        + frame(answer(99, "ct/py-locals", seq=2))
        + frame(expected)
    )
    daemon.shutdown(socket.SHUT_WR)
    assert connection.send_request("ct/ping") == expected
    # A DAP request; without arguments it has no ``arguments`` field.
    assert frames_received(daemon) == [PING]


def test_each_request_carries_the_next_sequence_number(connect_inherited):
    # "The seq for the first message sent by a client ... is 1, and for each
    # subsequent message is 1 greater" (DAP specification, ProtocolMessage:
    # https://microsoft.github.io/debug-adapter-protocol/specification).
    connection, daemon = connect_inherited()
    first, second = answer(1, "ct/ping", seq=1), answer(2, "ct/ping", seq=2)
    daemon.sendall(frame(first) + frame(second))
    daemon.shutdown(socket.SHUT_WR)
    assert connection.send_request("ct/ping") == first
    assert connection.send_request("ct/ping") == second
    assert [request["seq"] for request in frames_received(daemon)] == [1, 2]


@pytest.mark.parametrize(
    "options, allowed",
    [({}, False), ({"host_source_reads": False}, False), ({"host_source_reads": True}, True)],
    ids=["default", "off", "on"],
)
def test_a_request_naming_a_trace_carries_the_host_read_setting(
    connect_inherited, options, allowed
):
    connection, daemon = connect_inherited(**options)
    assert connection.host_source_reads is allowed
    daemon.sendall(frame(answer(1, "ct/py-stack-trace")))
    daemon.shutdown(socket.SHUT_WR)
    arguments = {"tracePath": "/recordings/calc"}
    connection.send_request("ct/py-stack-trace", arguments)
    # The daemon keeps one session per trace AND setting, so a request that
    # names a trace says which setting it is for.
    assert frames_received(daemon) == [
        {
            "type": "request",
            "command": "ct/py-stack-trace",
            "seq": 1,
            "arguments": {"tracePath": "/recordings/calc", "hostSourceReads": allowed},
        }
    ]
    assert arguments == {"tracePath": "/recordings/calc"}  # the caller's dict is unchanged


def test_a_request_that_names_no_trace_is_sent_as_given(connect_inherited):
    # Requests the daemon forwards to a backend name no trace, and some backend
    # argument schemas refuse a field they do not know.
    connection, daemon = connect_inherited(host_source_reads=True)
    daemon.sendall(frame(answer(1, "stackTrace")))
    daemon.shutdown(socket.SHUT_WR)
    connection.send_request("stackTrace", {"threadId": 1})
    assert frames_received(daemon)[0]["arguments"] == {"threadId": 1}


def test_sequence_numbers_start_at_one_and_go_up_by_one(tmp_path):
    connection = DaemonConnection(tmp_path / "d.sock")
    assert [connection.next_seq() for _ in range(3)] == [1, 2, 3]


# ---------------------------------------------------------------------------
# Reaching the daemon, and closing
# ---------------------------------------------------------------------------


def test_a_socket_path_and_an_inherited_descriptor_exclude_each_other(tmp_path):
    with pytest.raises(ValueError, match="not both"):
        DaemonConnection(socket_path=tmp_path / "d.sock", socket_fd=3)


def test_a_connection_that_never_connected_refuses_to_send_or_receive():
    connection = DaemonConnection()
    with pytest.raises(TraceError, match="Not connected"):
        connection.send(PING)
    with pytest.raises(TraceError, match="Not connected"):
        connection.receive()
    connection.close()  # allowed, and does nothing


def test_connect_opens_one_connection_to_the_socket_path(listener):
    path, server = listener
    connection = DaemonConnection(socket_path=path)
    try:
        connection.connect()
        connection.connect()  # already connected: nothing happens
        accepted, _ = server.accept()
        with accepted:
            connection.send(PING)
            assert frames_received(accepted) == [PING]
        with pytest.raises(BlockingIOError):
            server.accept()  # the second connect() opened no second connection
    finally:
        connection.close()


@pytest.mark.parametrize("stale", [False, True], ids=["no-socket-file", "stale-socket-file"])
def test_connect_raises_trace_error_naming_the_socket_when_no_daemon_listens(
    socket_dir, stale
):
    path = socket_dir / "d.sock"
    if stale:
        # A daemon that has exited leaves its socket file; connecting is refused.
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as gone:
            gone.bind(str(path))
    connection = DaemonConnection(socket_path=path)
    with pytest.raises(TraceError, match=re.escape(str(path))):
        connection.connect()
    with pytest.raises(TraceError, match="Not connected"):
        connection.send(PING)  # it stays unconnected


def test_connect_raises_trace_error_for_an_inherited_descriptor_that_is_no_socket():
    read_end, write_end = os.pipe()
    try:
        connection = DaemonConnection(socket_fd=read_end)
        with pytest.raises(TraceError, match=f"descriptor {read_end}"):
            connection.connect()
    finally:
        os.close(read_end)
        os.close(write_end)


@pytest.mark.parametrize("handed_over_blocking", [True, False], ids=["blocking", "non-blocking"])
def test_an_inherited_descriptor_is_used_in_blocking_mode(handed_over_blocking):
    # receive() blocks until a message arrives. On a non-blocking descriptor it
    # would raise BlockingIOError whenever it reads before the daemon has
    # answered; watching receive() wait would take a timer, so the test reads
    # the descriptor's mode, which is what makes it wait.
    daemon, script_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    script_end.setblocking(handed_over_blocking)
    descriptor = script_end.detach()
    connection = DaemonConnection(socket_fd=descriptor)
    try:
        connection.connect()
        assert os.get_blocking(descriptor)
    finally:
        connection.close()
        daemon.close()


def test_close_ends_the_connection_and_may_be_repeated(connect_inherited):
    connection, daemon = connect_inherited()
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        connection.close()
        connection.close()
    # The daemon sees the connection end...
    assert drain(daemon) == (b"", True)
    # ...because close() closed the socket, not the garbage collector, which
    # would have warned that the socket was left unclosed.
    assert [w.message for w in caught if issubclass(w.category, ResourceWarning)] == []
    with pytest.raises(TraceError, match="Not connected"):
        connection.send(PING)


def test_a_connection_opened_again_drops_what_it_had_read_ahead(listener):
    path, server = listener
    connection = DaemonConnection(socket_path=path)
    try:
        connection.connect()
        first, _ = server.accept()
        with first:
            # Both arrive in one read: the second waits in the connection.
            first.sendall(frame(output_event(1, "old 1\n")) + frame(output_event(2, "old 2\n")))
            first.shutdown(socket.SHUT_WR)
            assert connection.receive() == output_event(1, "old 1\n")
            connection.close()
        connection.connect()
        second, _ = server.accept()
        with second:
            second.sendall(frame(output_event(1, "new\n")))
            second.shutdown(socket.SHUT_WR)
            assert connection.receive() == output_event(1, "new\n")
    finally:
        connection.close()


# ---------------------------------------------------------------------------
# default_daemon_socket_path: what a Linux host does not exercise
# ---------------------------------------------------------------------------


def resolved_on(platform: str) -> Path:
    """``default_daemon_socket_path()`` as the module resolves it on *platform*.

    Only ``sys.platform`` changes, for this one call; pathlib keeps the host's
    path flavour, so the expected paths are built with the same ``Path``.
    """
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(sys, "platform", platform)
        return default_daemon_socket_path()


@pytest.mark.parametrize("byte", ["\udc80", "\udcff"], ids=["0x80", "0xff"])
def test_a_variable_that_is_not_valid_unicode_counts_as_unset(env, tmp_path, byte):
    # Python decodes an undecodable byte to a lone surrogate (surrogateescape;
    # 0x80 and 0xff are the ends of that range). The daemon's
    # `std::env::var` refuses such a value, so for it the variable is unset
    # and the next source decides; the client must agree.
    env.setenv("CODETRACER_DAEMON_SOCKET", f"/run/codetracer/{byte}.sock")
    env.setenv("CODETRACER_HOME", str(tmp_path / "ct-home"))
    assert default_daemon_socket_path() == tmp_path / "ct-home" / "tmp" / "daemon.sock"


def test_only_a_config_line_that_starts_with_a_hash_is_a_comment(env, tmp_path):
    # `parse_config_file` has no trailing comments: a '#' anywhere else on the
    # line, even last, belongs to the value.
    config = tmp_path / "daemon.conf"
    config.write_text("socket_path = /run/codetracer/sock#\n", encoding="utf-8")
    env.setenv("CODETRACER_DAEMON_CONFIG", str(config))
    assert default_daemon_socket_path() == Path("/run/codetracer/sock#")


@pytest.mark.parametrize(
    "variables",
    [
        ("TMP", "TEMP", "USERPROFILE", "SystemRoot"),
        ("TEMP", "USERPROFILE", "SystemRoot"),
        ("USERPROFILE", "SystemRoot"),
        ("SystemRoot",),
    ],
    ids=["TMP", "TEMP", "USERPROFILE", "SystemRoot"],
)
def test_on_windows_the_default_is_daemon_port_in_the_first_temp_directory(
    env, tmp_path, variables
):
    # Rust's `std::env::temp_dir()` on Windows is GetTempPath2W: %TMP%,
    # %TEMP%, %USERPROFILE%, then the Windows directory (%SystemRoot%).
    for name in ("TMP", "TEMP", "USERPROFILE", "SystemRoot"):
        env.delenv(name, raising=False)
    for name in variables:
        env.setenv(name, str(tmp_path / name.lower()))
    chosen = variables[0].lower()
    assert resolved_on("win32") == tmp_path / chosen / "codetracer" / "daemon.port"


def test_on_macos_the_default_is_under_the_users_library_caches(tmp_path):
    assert resolved_on("darwin") == (
        tmp_path / "user-home" / "Library" / "Caches" / "com.codetracer.CodeTracer"
        / "daemon.sock"
    )
