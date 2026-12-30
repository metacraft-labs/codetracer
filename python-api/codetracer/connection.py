"""Low-level connection to the CodeTracer backend daemon.

:class:`DaemonConnection` manages a Unix-domain socket connection and the
DAP-like message framing (``Content-Length`` header + JSON body) used by the
backend-manager daemon.

The framing follows the DAP wire format:

.. code-block:: text

    Content-Length: <byte-count>\\r\\n
    \\r\\n
    <JSON body>

See: https://microsoft.github.io/debug-adapter-protocol/overview#base-protocol
"""

from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable, Optional, Union

from codetracer.exceptions import TraceError


def _peer_uid(sock: socket.socket) -> int:
    """Return the user id of the process at the other end of a connected Unix socket.

    On Linux this is ``SO_PEERCRED`` on the client socket, which the kernel
    fills in with the credentials of the listening process.  On macOS and the
    BSDs it is ``getpeereid(2)``.  The daemon makes the same check on its side
    (``src/backend-manager/src/backend_manager.rs``).  The client talks only to a
    process of its own user, and checks this before the first request.

    It is a separate function so that tests can substitute the peer's uid
    without a second user account.
    """
    if sys.platform.startswith("linux"):
        import struct

        raw = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        _pid, uid, _gid = struct.unpack("3i", raw)
        return uid
    import ctypes
    import ctypes.util

    libc = ctypes.CDLL(ctypes.util.find_library("c") or None, use_errno=True)
    uid = ctypes.c_uint(0)
    gid = ctypes.c_uint(0)
    if libc.getpeereid(sock.fileno(), ctypes.byref(uid), ctypes.byref(gid)) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))
    return int(uid.value)


def _verify_peer(sock: socket.socket, where: str) -> None:
    """Raise :class:`TraceError` unless the peer of a connected socket is this user.

    Shared by every site that trusts a Unix socket: the daemon path, the
    inherited descriptor, and the headless ViewModel RPC socket.
    ``where`` names the socket in the error message.  The caller owns
    ``sock`` and must close it when this raises.
    """
    try:
        peer = _peer_uid(sock)
    except OSError as e:
        raise TraceError(f"Cannot verify the peer of {where}: {e}") from e
    if peer != os.geteuid():
        raise TraceError(
            f"Refusing {where}: its peer runs as uid {peer}, "
            f"not as this user (uid {os.geteuid()})"
        )


# ---------------------------------------------------------------------------
# Where the daemon listens
# ---------------------------------------------------------------------------
#
# The daemon (``session-manager``, ``src/backend-manager``) resolves its socket
# in ONE function, ``DaemonConfig::daemon_paths`` (``src/backend-manager/src/
# config.rs``), fed by ``DaemonConfig::load`` and ``Paths::default``
# (``src/backend-manager/src/paths.rs``) and ``ct_home::tmp_dir``
# (``libs/ct-home/src/lib.rs``).  This module cannot call it, so
# :func:`default_daemon_socket_path` mirrors it step for step.  A change to
# the Rust precedence must be made here too; backend-manager's
# ``python_daemon_socket_agreement_test`` starts the real daemon under each
# override and fails when the two disagree.

#: The socket the daemon itself handed to this process.  The daemon sets it
#: for the Python process that runs an ``exec_script`` / ``ct trace query``
#: script (``script_executor.rs``); the MCP server reads it the same way.
_ENV_HANDED_SOCKET = "CODETRACER_DAEMON_SOCK"
#: ``config.rs`` ``ENV_SOCKET``: overrides the socket for daemon and clients.
_ENV_SOCKET = "CODETRACER_DAEMON_SOCKET"
#: ``config.rs`` ``ENV_CONFIG``: an alternative daemon config file.
_ENV_CONFIG = "CODETRACER_DAEMON_CONFIG"
#: ``paths.rs``: the Electron main process's per-run tmp directory.
_ENV_TMP_PATH = "CODETRACER_TMP_PATH"
#: ``ct_home::CODETRACER_HOME_ENV``: relocates every per-user location.
_ENV_HOME = "CODETRACER_HOME"

#: The characters Rust's ``str::trim`` removes (``char::is_whitespace``, the
#: Unicode ``White_Space`` property).  ``str.strip()`` with no argument uses
#: ``str.isspace``, which also strips U+001C..U+001F, so the config parser
#: names the set explicitly.
#: https://doc.rust-lang.org/std/primitive.char.html#method.is_whitespace
_RUST_WHITESPACE = (
    "\t\n\x0b\x0c\r \x85\xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005"
    "\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
)


def _env_var(name: str) -> Optional[str]:
    """``std::env::var(name).ok()``: the value when set and valid Unicode.

    An empty value counts as set, as it does in Rust.  On POSIX, Python
    decodes undecodable environment bytes to lone surrogates
    (``surrogateescape``); Rust's ``env::var`` refuses such a value, which
    the call sites mirrored here treat as unset.
    """
    value = os.environ.get(name)
    if value is None or any("\udc80" <= c <= "\udcff" for c in value):
        return None
    return value


def _codetracer_home() -> Optional[Path]:
    """``ct_home::codetracer_home``: ``$CODETRACER_HOME`` made absolute.

    Unset or empty is ``None``; a relative value is resolved against the
    current directory.
    """
    raw = os.environ.get(_ENV_HOME)
    if not raw:
        return None
    path = Path(raw)
    return path if path.is_absolute() else Path.cwd() / path


def _rust_temp_dir() -> Path:
    """``std::env::temp_dir()``.

    On Unix it is ``$TMPDIR`` when set (even empty), else ``/tmp``.  On
    Windows it is ``GetTempPath2W``: ``%TMP%``, ``%TEMP%``, ``%USERPROFILE%``,
    then the Windows directory.
    https://doc.rust-lang.org/std/env/fn.temp_dir.html
    """
    if sys.platform == "win32":
        for name in ("TMP", "TEMP", "USERPROFILE"):
            value = os.environ.get(name)
            if value:
                return Path(value)
        return Path(os.environ.get("SystemRoot", r"C:\Windows"))
    tmpdir = os.environ.get("TMPDIR")
    return Path(tmpdir) if tmpdir is not None else Path("/tmp")


def _codetracer_tmp_dir() -> Path:
    """``Paths::default().tmp_path``: where the socket goes without an override.

    ``$CODETRACER_TMP_PATH``, else ``ct_home::tmp_dir()``:
    ``$CODETRACER_HOME/tmp``, else (macOS)
    ``$HOME/Library/Caches/com.codetracer.CodeTracer``, else
    ``<temp dir>/codetracer``.
    """
    tmp_path = _env_var(_ENV_TMP_PATH)
    if tmp_path is not None:
        return Path(tmp_path)
    home = _codetracer_home()
    if home is not None:
        return home / "tmp"
    if sys.platform == "darwin":
        user_home = _env_var("HOME")
        return Path(user_home if user_home is not None else "/") / (
            "Library/Caches/com.codetracer.CodeTracer"
        )
    return _rust_temp_dir() / "codetracer"


def _daemon_config_path() -> Optional[Path]:
    """The daemon config file ``DaemonConfig::load`` reads, if any.

    ``$CODETRACER_DAEMON_CONFIG``, else ``default_config_path()``:
    ``$CODETRACER_HOME/config/daemon.conf``, else
    ``$HOME/.codetracer/daemon.conf``.
    """
    explicit = _env_var(_ENV_CONFIG)
    if explicit is not None:
        return Path(explicit)
    home = _codetracer_home()
    if home is not None:
        return home / "config" / "daemon.conf"
    user_home = _env_var("HOME")
    if user_home is not None:
        return Path(user_home) / ".codetracer" / "daemon.conf"
    return None


def _configured_socket_path() -> Optional[str]:
    """``socket_path`` from the daemon config file, as ``config.rs`` parses it.

    ``KEY = VALUE`` lines, ``#`` comments, keys and values trimmed, a later
    key overriding an earlier one (``parse_config_file``).  A file that is
    missing, unreadable or not UTF-8 is ignored, as the daemon ignores it.
    """
    path = _daemon_config_path()
    if path is None:
        return None
    try:
        # `Path::exists` is false for a path it cannot stat; so is this.
        if not path.exists():
            return None
        contents = path.read_bytes().decode("utf-8")
    except (OSError, UnicodeDecodeError):
        return None
    socket_path: Optional[str] = None
    # `str::lines` splits on "\n" only (a trailing "\r" is trimmed below);
    # `str.splitlines` would also split on "\x0b", "\x1c", "\u2028", ...
    for line in contents.split("\n"):
        trimmed = line.strip(_RUST_WHITESPACE)
        if not trimmed or trimmed.startswith("#") or "=" not in trimmed:
            continue
        key, value = trimmed.split("=", 1)
        if key.strip(_RUST_WHITESPACE) == "socket_path":
            socket_path = value.strip(_RUST_WHITESPACE)
    return socket_path


def default_daemon_socket_path() -> Path:
    """Return the socket of the daemon this process should talk to.

    In order:

    1. ``$CODETRACER_DAEMON_SOCK``: the socket the daemon handed to this
       process (it sets it for the scripts it runs).  Nothing is guessed.
    2. Otherwise the daemon's own resolution (``DaemonConfig::daemon_paths``
       in ``src/backend-manager/src/config.rs``), mirrored exactly:
       ``$CODETRACER_DAEMON_SOCKET``; else ``socket_path`` in the daemon
       config file (``$CODETRACER_DAEMON_CONFIG``, else
       ``$CODETRACER_HOME/config/daemon.conf``, else
       ``~/.codetracer/daemon.conf``); else ``daemon.sock`` (``daemon.port``
       on Windows) in ``$CODETRACER_TMP_PATH``, else in
       ``$CODETRACER_HOME/tmp``, else in the per-OS default
       (``~/Library/Caches/com.codetracer.CodeTracer`` on macOS,
       ``$TMPDIR/codetracer`` -- ``/tmp/codetracer`` without ``TMPDIR`` --
       elsewhere).

    Returns:
        A :class:`Path` pointing to the expected daemon socket file.
    """
    handed = _env_var(_ENV_HANDED_SOCKET)
    if handed is not None:
        return Path(handed)
    override = _env_var(_ENV_SOCKET)
    if override is None:
        override = _configured_socket_path()
    if override is not None:
        return Path(override)
    name = "daemon.port" if sys.platform == "win32" else "daemon.sock"
    return _codetracer_tmp_dir() / name


class DaemonConnection:
    """A connection to the CodeTracer backend-manager daemon.

    Uses Unix domain sockets with Content-Length framed JSON messages
    (the DAP wire format).

    Parameters:
        socket_path: Path to the daemon's Unix socket.  When *None*, the
            path returned by :func:`default_daemon_socket_path`
            (the one the daemon itself resolves) is used.
        socket_fd: A connected socket this process inherited from the daemon,
            used instead of connecting to ``socket_path``.  A script the
            daemon runs confined is handed its connection this way.
        host_source_reads: Whether the trace sessions this connection opens
            may read a recording's listed sources from the replay host.  The
            daemon keeps one session per trace AND setting, so every request
            that names a trace (``tracePath``) carries the setting as
            ``hostSourceReads``.  Off by default: the backend then reads
            source text only from the recording's own copies.
    """

    def __init__(
        self,
        socket_path: Optional[Union[str, Path]] = None,
        host_source_reads: bool = False,
        socket_fd: Optional[int] = None,
    ) -> None:
        if socket_fd is not None and socket_path is not None:
            raise ValueError("pass socket_path or socket_fd, not both")
        # A connection the process inherited (a confined script's, which may
        # open no socket of its own): it is adopted, not connected.
        self._socket_fd = socket_fd
        if socket_path is None:
            self._socket_path = default_daemon_socket_path()
        else:
            self._socket_path = Path(socket_path)
        self._host_source_reads = bool(host_source_reads)
        self._sock: Optional[socket.socket] = None
        self._buffer = b""
        self._seq_counter = 0

    @property
    def host_source_reads(self) -> bool:
        """Whether this connection's trace sessions may read host sources."""
        return self._host_source_reads

    @property
    def socket_path(self) -> Path:
        """The filesystem path of the daemon socket this connection targets."""
        return self._socket_path

    def next_seq(self) -> int:
        """Return the next unique sequence number for outgoing requests."""
        self._seq_counter += 1
        return self._seq_counter

    def connect(self) -> None:
        """Establish the socket connection to the daemon.

        If already connected, this method is a no-op.

        Raises:
            TraceError: If the daemon is not reachable.
        """
        if self._sock is not None:
            return
        if self._socket_fd is not None:
            # Adopt the inherited, already connected socket; ``fileno`` makes
            # Python read its family and type from the descriptor.
            try:
                self._sock = socket.socket(fileno=self._socket_fd)
            except OSError as e:
                raise TraceError(
                    f"Cannot use the daemon connection on descriptor "
                    f"{self._socket_fd}: {e}"
                ) from e
            # The client talks only to a process of its own user, on an
            # inherited descriptor too.
            try:
                _verify_peer(self._sock, f"the daemon connection on descriptor {self._socket_fd}")
            except TraceError:
                self._sock.close()
                self._sock = None
                raise
            self._sock.setblocking(True)
            return
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self._sock.connect(str(self._socket_path))
        except (ConnectionRefusedError, FileNotFoundError) as e:
            self._sock = None
            raise TraceError(
                f"Cannot connect to daemon at {self._socket_path}: {e}"
            ) from e
        # The client talks only to a process of its own user, and checks this
        # before the first request.
        try:
            _verify_peer(self._sock, f"the daemon socket {self._socket_path}")
        except TraceError:
            self._sock.close()
            self._sock = None
            raise

    def send(self, message: dict) -> None:
        """Send a Content-Length framed JSON message to the daemon.

        Parameters:
            message: A JSON-serialisable dictionary.

        Raises:
            TraceError: If not connected.
        """
        if self._sock is None:
            raise TraceError("Not connected to daemon")
        body = json.dumps(message).encode("utf-8")
        header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
        self._sock.sendall(header + body)

    def receive(self) -> dict:
        """Block until a complete Content-Length framed JSON message arrives.

        Returns:
            The decoded JSON message as a dictionary.

        Raises:
            TraceError: If not connected or the connection is closed
                before a complete message is received.
        """
        if self._sock is None:
            raise TraceError("Not connected to daemon")

        # Read until we find the Content-Length header.
        while True:
            # Check if we already have a complete header in the buffer.
            header_end = self._buffer.find(b"\r\n\r\n")
            if header_end >= 0:
                header = self._buffer[:header_end].decode("ascii")
                self._buffer = self._buffer[header_end + 4:]

                # Parse Content-Length from the header lines.
                content_length = None
                for line in header.split("\r\n"):
                    if line.lower().startswith("content-length:"):
                        content_length = int(line.split(":", 1)[1].strip())
                        break

                if content_length is None:
                    raise TraceError("Missing Content-Length header")

                # Read body bytes until we have enough.
                while len(self._buffer) < content_length:
                    chunk = self._sock.recv(8192)
                    if not chunk:
                        raise TraceError(
                            "Connection closed while reading message body"
                        )
                    self._buffer += chunk

                body = self._buffer[:content_length]
                self._buffer = self._buffer[content_length:]
                return json.loads(body.decode("utf-8"))

            # Need more data from the socket.
            chunk = self._sock.recv(8192)
            if not chunk:
                raise TraceError(
                    "Connection closed while reading message header"
                )
            self._buffer += chunk

    def send_request(
        self, command: str, arguments: Optional[dict] = None
    ) -> dict:
        """Send a request and wait for the matching response.

        Builds a DAP-style request message with a unique ``seq`` number,
        sends it, then reads messages until the response with the matching
        ``request_seq`` arrives.  Intermediate events or unrelated responses
        are silently discarded.

        Parameters:
            command:   The DAP command name (e.g., ``"ct/open-trace"``).
            arguments: Optional arguments dictionary.

        Returns:
            The response message dictionary.
        """
        seq = self.next_seq()
        msg: dict = {
            "type": "request",
            "command": command,
            "seq": seq,
        }
        if arguments is not None:
            if "tracePath" in arguments:
                # The session a trace request names is the trace and this
                # connection's host-read setting.  Only requests the daemon
                # answers itself carry ``tracePath``; requests it forwards to
                # a backend do not get the field, as some backend argument
                # schemas refuse unknown fields.
                arguments = {
                    **arguments,
                    "hostSourceReads": self._host_source_reads,
                }
            msg["arguments"] = arguments
        self.send(msg)

        # Read messages until we get the response matching our seq.
        while True:
            response = self.receive()
            if (
                response.get("type") == "response"
                and response.get("request_seq") == seq
            ):
                return response
            # Otherwise it's an event or unrelated response -- skip it.

    def close(self) -> None:
        """Close the socket connection.

        Safe to call multiple times or when not connected.
        """
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
            self._buffer = b""


class VmHostConnection:
    """JSON-RPC 2.0 connection to the shared Headless ViewModel RPC host.

    Routes every agentic Python API call exclusively through ``headless_vm_rpc``
    (``DebuggerSession`` -> ``SessionViewModel`` -> ``SequenceDiagramVM`` /
    ``EventLogVM`` / ``CalltraceVM`` / ``FlowVM`` / ``StateVM`` / ``OriginChainVM``),
    never bypassing ViewModels to speak raw ``db-backend`` DAP.

    Supports three transport modes:

    1. ``command``: spawns the native ``headless_vm_rpc_cli`` binary over stdio
       newline-delimited JSON-RPC 2.0.
    2. ``socket_path``: connects to a Unix domain socket speaking newline-delimited
       JSON-RPC 2.0.
    3. ``handler``: calls an in-process JSON-RPC 2.0 callable directly (for
       deterministic unit tests and embedded hosts).
    """

    def __init__(
        self,
        *,
        socket_path: Optional[Union[str, Path]] = None,
        command: Optional[list[str]] = None,
        handler: Optional[Callable[[dict[str, Any]], dict[str, Any]]] = None,
        host_source_reads: bool = False,
    ) -> None:
        specified = sum(x is not None for x in (socket_path, command, handler))
        if specified > 1:
            raise ValueError(
                "VmHostConnection accepts at most one of socket_path, command, or handler"
            )
        self._socket_path: Optional[Path] = (
            Path(socket_path) if socket_path is not None else None
        )
        self._command: Optional[list[str]] = list(command) if command is not None else None
        self._handler = handler
        self._host_source_reads = bool(host_source_reads)
        self._sock: Optional[socket.socket] = None
        self._sock_file: Any = None
        self._proc: Optional[subprocess.Popen[str]] = None
        self._req_id = 0
        self._session_id: str = ""
        self._rpc_log: list[tuple[str, dict[str, Any]]] = []

    @property
    def is_vm_host(self) -> bool:
        """Always ``True`` for headless ViewModel RPC connections."""
        return True

    @property
    def host_source_reads(self) -> bool:
        return self._host_source_reads

    @property
    def socket_path(self) -> Optional[Path]:
        return self._socket_path

    @property
    def session_id(self) -> str:
        return self._session_id

    @session_id.setter
    def session_id(self, value: str) -> None:
        self._session_id = str(value)

    @property
    def rpc_log(self) -> list[tuple[str, dict[str, Any]]]:
        """Ordered audit trail of ``(method, params)`` JSON-RPC calls sent."""
        return list(self._rpc_log)

    def connect(self) -> None:
        """Connect to the configured headless ViewModel RPC host."""
        if self._handler is not None:
            return
        if self._command is not None:
            if self._proc is not None and self._proc.poll() is None:
                return
            try:
                self._proc = subprocess.Popen(
                    self._command,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    encoding="utf-8",
                    bufsize=1,
                )
            except OSError as e:
                raise TraceError(
                    f"Cannot spawn headless ViewModel RPC host {self._command!r}: {e}"
                ) from e
            return
        if self._socket_path is not None:
            if self._sock is not None:
                return
            self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                self._sock.connect(str(self._socket_path))
            except OSError as e:
                self._sock = None
                self._sock_file = None
                raise TraceError(
                    f"Cannot connect to headless ViewModel RPC host at "
                    f"{self._socket_path}: {e}"
                ) from e
            # Same peer check as the daemon socket, before any RPC.
            try:
                _verify_peer(
                    self._sock, f"the headless ViewModel RPC socket {self._socket_path}"
                )
            except TraceError:
                self._sock.close()
                self._sock = None
                raise
            self._sock_file = self._sock.makefile("rwb")
            return
        raise TraceError(
            "VmHostConnection requires one of socket_path=, command=, or handler="
        )

    def call(
        self, method: str, params: Optional[dict[str, Any]] = None
    ) -> dict[str, Any]:
        """Invoke a canonical ``vm/*`` JSON-RPC 2.0 method and return its result."""
        if not method.startswith("vm/"):
            raise ValueError(
                f"VmHostConnection only permits 'vm/*' headless ViewModel RPC methods, "
                f"got {method!r}"
            )
        self._req_id += 1
        payload_params: dict[str, Any] = dict(params or {})
        if (
            self._session_id
            and "sessionId" not in payload_params
            and method != "vm/open-session"
        ):
            payload_params["sessionId"] = self._session_id
        self._rpc_log.append((method, payload_params))

        request = {
            "jsonrpc": "2.0",
            "id": self._req_id,
            "method": method,
            "params": payload_params,
        }

        if self._handler is not None:
            response = self._handler(request)
        elif self._proc is not None:
            if self._proc.stdin is None or self._proc.stdout is None:
                raise TraceError("Headless ViewModel RPC host stdio pipes closed")
            self._proc.stdin.write(json.dumps(request) + "\n")
            self._proc.stdin.flush()
            raw_line = self._proc.stdout.readline()
            if not raw_line:
                stderr_out = (
                    self._proc.stderr.read() if self._proc.stderr is not None else ""
                )
                raise TraceError(
                    f"Headless ViewModel RPC host exited unexpectedly: {stderr_out.strip()}"
                )
            response = json.loads(raw_line)
        elif self._sock_file is not None:
            self._sock_file.write((json.dumps(request) + "\n").encode("utf-8"))
            self._sock_file.flush()
            raw_bytes = self._sock_file.readline()
            if not raw_bytes:
                raise TraceError("Headless ViewModel RPC socket closed unexpectedly")
            response = json.loads(raw_bytes.decode("utf-8"))
        else:
            raise TraceError("VmHostConnection is not connected")

        if not isinstance(response, dict):
            raise TraceError(f"Malformed JSON-RPC response from vm_host: {response!r}")
        if "error" in response and response["error"] is not None:
            err = response["error"]
            msg = err.get("message", str(err)) if isinstance(err, dict) else str(err)
            raise TraceError(f"{method} failed: {msg}")
        result = response.get("result")
        if not isinstance(result, dict):
            result = {}
        if method == "vm/open-session" and result.get("sessionId"):
            self._session_id = str(result["sessionId"])
        return result

    def send_request(
        self, command: str, arguments: Optional[dict[str, Any]] = None
    ) -> dict[str, Any]:
        """Translate a CodeTracer command into its canonical ``vm/*`` ViewModel RPC call.

        This keeps :class:`Session` and :class:`Trace` 100% ViewModel-backed
        without duplicating any client-side state or DAP parsing.
        """
        args = dict(arguments or {})
        if command.startswith("vm/"):
            res = self.call(command, args)
            return {"success": True, "body": res}

        mapping: dict[str, str] = {
            "ct/py-open-session": "vm/open-session",
            "ct/py-select-session-role": "vm/select-process",
            "ct/sequence-diagram-load": "vm/sequence-diagram",
            "ct/sequence-diagram-jump-match": "vm/sequence-jump-match",
            "ct/event-load": "vm/chronology",
            "ct/py-events": "vm/chronology",
            "ct/py-calltrace": "vm/calltrace",
            "ct/load-calltrace": "vm/calltrace",
            "ct/py-locals": "vm/locals",
            "ct/load-locals": "vm/locals",
            "ct/load-history": "vm/locals",
            "ct/py-load-history": "vm/locals",
            "ct/py-flow": "vm/flow",
            "ct/py-origin-chain": "vm/origin",
            "ct/originChain": "vm/origin",
            "ct/py-close-session": "vm/close-session",
        }
        if command in mapping:
            vm_method = mapping[command]
            if vm_method == "vm/sequence-diagram":
                if "topicFilter" in args and "topics" not in args:
                    args["topics"] = args["topicFilter"]
                if "participantFilter" in args and "participants" not in args:
                    args["participants"] = args["participantFilter"]
            elif vm_method == "vm/locals" and "variableName" in args:
                args["historyVar"] = args["variableName"]
            elif vm_method == "vm/origin" and "variableName" in args:
                args["expression"] = args["variableName"]
            res = self.call(vm_method, args)
            if (
                vm_method == "vm/chronology"
                and "items" in res
                and "events" not in res
            ):
                res = {**res, "events": res["items"]}
            return {"success": True, "body": res}

        nav_actions = {
            "ct/py-step-over": "step_over",
            "ct/py-step-in": "step_in",
            "ct/py-step-out": "step_out",
            "ct/py-step-back": "step_back",
            "ct/py-reverse-step-in": "reverse_step_in",
            "ct/py-reverse-step-out": "reverse_step_out",
            "ct/py-continue": "continue_forward",
            "ct/py-reverse-continue": "continue_reverse",
            "ct/py-goto-ticks": "goto_ticks",
            "ct/goto-ticks": "goto_ticks",
            "ct/py-goto-step": "goto_step",
        }
        if command in nav_actions:
            nav_args = {**args, "action": nav_actions[command]}
            res = self.call("vm/navigate", nav_args)
            return {"success": True, "body": res}

        raise TraceError(
            f"Command {command!r} is not mapped to a headless ViewModel RPC method "
            f"(VmHostConnection forbids bypassing ViewModels)"
        )

    def close(self) -> None:
        """Close the subprocess or socket connection."""
        if self._proc is not None:
            try:
                if self._proc.stdin is not None:
                    self._proc.stdin.close()
            except OSError:
                pass
            try:
                self._proc.wait(timeout=2.0)
            except Exception:
                self._proc.kill()
            self._proc = None
        if self._sock_file is not None:
            try:
                self._sock_file.close()
            except OSError:
                pass
            self._sock_file = None
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
