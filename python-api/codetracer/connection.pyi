"""Type stubs for codetracer.connection -- low-level daemon connection."""

from pathlib import Path
from typing import Any, Callable, Optional, Union

def default_daemon_socket_path() -> Path:
    """Return the socket of the daemon this process should talk to.

    $CODETRACER_DAEMON_SOCK when the daemon handed one over, else the
    daemon's own resolution (backend-manager `DaemonConfig::daemon_paths`).
    """
    ...

class DaemonConnection:
    """A connection to the CodeTracer backend-manager daemon."""

    def __init__(
        self,
        socket_path: Optional[Union[str, Path]] = ...,
        host_source_reads: bool = ...,
        socket_fd: Optional[int] = ...,
    ) -> None: ...

    @property
    def socket_path(self) -> Path: ...

    def next_seq(self) -> int:
        """Return the next unique sequence number for outgoing requests."""
        ...

    def connect(self) -> None:
        """Establish the socket connection to the daemon."""
        ...

    def send(self, message: dict) -> None:  # type: ignore[type-arg]
        """Send a Content-Length framed JSON message to the daemon."""
        ...

    def receive(self) -> dict:  # type: ignore[type-arg]
        """Block until a complete Content-Length framed JSON message arrives."""
        ...

    def send_request(
        self, command: str, arguments: Optional[dict] = ...  # type: ignore[type-arg]
    ) -> dict:  # type: ignore[type-arg]
        """Send a request and wait for the matching response."""
        ...

    def close(self) -> None:
        """Close the socket connection."""
        ...

class VmHostConnection:
    """JSON-RPC 2.0 connection to the shared Headless ViewModel RPC host."""

    def __init__(
        self,
        *,
        socket_path: Optional[Union[str, Path]] = ...,
        command: Optional[list[str]] = ...,
        handler: Optional[Callable[[dict[str, Any]], dict[str, Any]]] = ...,
        host_source_reads: bool = ...,
    ) -> None: ...

    @property
    def is_vm_host(self) -> bool: ...
    @property
    def host_source_reads(self) -> bool: ...
    @property
    def socket_path(self) -> Optional[Path]: ...
    @property
    def session_id(self) -> str: ...
    @session_id.setter
    def session_id(self, value: str) -> None: ...
    @property
    def rpc_log(self) -> list[tuple[str, dict[str, Any]]]: ...
    def connect(self) -> None: ...
    def call(
        self, method: str, params: Optional[dict[str, Any]] = ...
    ) -> dict[str, Any]: ...
    def send_request(
        self, command: str, arguments: Optional[dict[str, Any]] = ...
    ) -> dict[str, Any]: ...
    def close(self) -> None: ...
