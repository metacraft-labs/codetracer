"""Peer-credential check on the client side of the daemon socket.

The client talks only to a process of its own user, and checks this before the
first request.

Mocks, justified: the foreign-uid case cannot be produced without a second
user account, so :func:`codetracer.connection._peer_uid` is substituted to
report a different uid.  Everything else is real: a real AF_UNIX listener in
a real temporary directory, a real ``connect(2)``, and the kernel's own
``SO_PEERCRED`` answer in the same-user case (where nothing is substituted).
"""

from __future__ import annotations

import os
import socket
import tempfile
import threading
from pathlib import Path

import pytest

from codetracer import connection
from codetracer.exceptions import TraceError


@pytest.fixture
def listener():
    """A real Unix listener at a short path, accepting and holding connections."""
    directory = Path(tempfile.mkdtemp(prefix="ctpeer", dir="/tmp"))
    path = directory / "daemon.sock"
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(str(path))
    server.listen(4)
    held: list[socket.socket] = []
    stop = threading.Event()

    def accept_loop() -> None:
        server.settimeout(0.2)
        while not stop.is_set():
            try:
                conn, _ = server.accept()
            except (socket.timeout, OSError):
                continue
            held.append(conn)

    thread = threading.Thread(target=accept_loop, daemon=True)
    thread.start()
    try:
        yield path
    finally:
        stop.set()
        thread.join(timeout=5)
        for conn in held:
            conn.close()
        server.close()
        try:
            path.unlink()
        except FileNotFoundError:
            pass
        directory.rmdir()


def test_peer_uid_of_same_user_listener_is_our_uid(listener: Path) -> None:
    """Control: the kernel reports the listener's uid, which is ours here."""
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        client.connect(str(listener))
        assert connection._peer_uid(client) == os.geteuid()
    finally:
        client.close()


def test_connect_refuses_a_listener_of_another_user(
    listener: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A socket served by another uid must be refused, not used."""
    foreign_uid = os.geteuid() + 1
    monkeypatch.setattr(connection, "_peer_uid", lambda sock: foreign_uid)

    conn = connection.DaemonConnection(socket_path=listener)
    with pytest.raises(TraceError, match="peer"):
        conn.connect()


def test_connect_accepts_a_listener_of_the_same_user(listener: Path) -> None:
    """The real same-user case connects and stays usable."""
    conn = connection.DaemonConnection(socket_path=listener)
    conn.connect()
    conn.close()


def test_vm_host_refuses_a_listener_of_another_user(
    listener: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The headless ViewModel RPC socket gets the same peer check as the daemon."""
    foreign_uid = os.geteuid() + 1
    monkeypatch.setattr(connection, "_peer_uid", lambda sock: foreign_uid)

    host = connection.VmHostConnection(socket_path=listener)
    with pytest.raises(TraceError, match="peer"):
        host.connect()


def test_vm_host_accepts_a_listener_of_the_same_user(listener: Path) -> None:
    """Control: the same-user RPC socket connects."""
    host = connection.VmHostConnection(socket_path=listener)
    host.connect()
    host.close()


@pytest.fixture
def socket_pair():
    """A real connected AF_UNIX pair; the first end is handed over as an fd."""
    left, right = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    yield left, right
    for sock in (left, right):
        try:
            sock.close()
        except OSError:
            pass


def test_inherited_fd_of_another_user_is_refused(
    socket_pair, monkeypatch: pytest.MonkeyPatch
) -> None:
    """An inherited connection gets the same check as one made by path."""
    left, _right = socket_pair
    foreign_uid = os.geteuid() + 1
    monkeypatch.setattr(connection, "_peer_uid", lambda sock: foreign_uid)

    fd = left.detach()  # ownership moves to the connection, which closes it on refusal
    conn = connection.DaemonConnection(socket_fd=fd)
    with pytest.raises(TraceError, match="peer"):
        conn.connect()


def test_inherited_fd_of_the_same_user_is_adopted(socket_pair) -> None:
    """Control: a same-user inherited connection is adopted and stays usable."""
    left, _right = socket_pair
    fd = left.detach()
    conn = connection.DaemonConnection(socket_fd=fd)
    conn.connect()
    conn.close()
