"""Trace navigation and inspection API.

The :class:`Trace` class is the primary entry point for interacting with a
recorded program execution.  Use :func:`open_trace` as a convenient
constructor.

Navigation methods (``step_over``, ``step_in``, etc.) translate into
``ct/py-navigate`` requests sent to the daemon, which in turn sends
DAP commands to the backend replay process.  The daemon handles the
multi-step DAP interaction (command -> stopped event -> stackTrace)
and returns a simplified location response.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import TYPE_CHECKING, Any, Optional, Union

from codetracer.connection import DaemonConnection
from codetracer.origin import OriginChain, OriginHop
from codetracer.session import (
    DEFAULT_PAGE_COUNT,
    VALID_CHRONOLOGY_PRESETS,
    BranchCoverage,
    BranchRecord,
    ChronologyEvent,
    GeneratedCodeView,
    MacroExpansion,
    Page,
    ValueChange,
    _parse_location,
    _raise_if_anchor_drift,
    _raise_if_refusal,
    _validate_paging,
)
from codetracer.types import (
    Call,
    Event,
    Flow,
    FlowStep,
    Frame,
    Location,
    Loop,
    MemoryDiffResult,
    MemoryPageDiff,
    Process,
    ValueTrace,
    Variable,
)
from codetracer.exceptions import (
    AnchorDriftError,
    ExpressionError,
    NavigationError,
    RefusalError,
    TraceError,
    TraceNotFoundError,
)

if TYPE_CHECKING:
    from codetracer.session import Session



_REQUIRED = object()
"""Marks a parameter a caller must pass explicitly (``run_tracepoints``)."""

def open_trace(
    path: Union[str, Path],
    *,
    daemon_socket: Optional[Union[str, Path]] = None,
    host_source_reads: bool = False,
    daemon_fd: Optional[int] = None,
) -> "Trace":
    """Open a recorded trace for inspection.

    Connects to the daemon, sends ``ct/open-trace``, and returns a
    :class:`Trace` handle with the initial execution position already
    populated.

    Parameters:
        path: Filesystem path to the trace directory or file.
        daemon_socket: Optional explicit path to the daemon's Unix socket.
            When *None*, :func:`codetracer.connection.default_daemon_socket_path`
            decides: the socket the daemon handed to this process, else the
            one the daemon resolves for itself.
        host_source_reads: Whether the trace session may read the
            recording's listed sources from the replay host (its working
            tree).  Off by default: source text, line text and source-derived
            names then come only from the copies the recording carries.  A
            source list is recording content and can name any file on the
            machine that replays it, so turn this on only for recordings of
            your own programs.
        daemon_fd: A connected socket to the daemon this process inherited,
            used instead of ``daemon_socket``.  The daemon hands one to a
            script it runs confined, which may not open a socket itself.

    Returns:
        A :class:`Trace` instance connected to the backend daemon.

    Raises:
        TraceNotFoundError: If *path* does not exist or is not a valid trace.
        TraceError: If the daemon is not reachable or returns an error.
    """
    conn = DaemonConnection(
        socket_path=daemon_socket,
        host_source_reads=host_source_reads,
        socket_fd=daemon_fd,
    )
    conn.connect()

    # Resolve the path if it exists on disk; otherwise pass it as-is
    # (the daemon may resolve it internally).
    trace_path = str(Path(path).resolve()) if Path(path).exists() else str(path)

    response = conn.send_request("ct/open-trace", {"tracePath": trace_path})
    if not response.get("success"):
        conn.close()
        message = response.get("message", "unknown error")
        if "not found" in message.lower() or "cannot read" in message.lower():
            raise TraceNotFoundError(message)
        raise TraceError(message)

    body = response.get("body", {})
    return Trace(
        path=trace_path,
        connection=conn,
        language=body.get("language", ""),
        source_files=body.get("sourceFiles", []),
        total_events=body.get("totalEvents", 0),
        initial_location=body.get("initialLocation"),
        backend_id=body.get("backendId", 0),
    )


class Trace:
    """Handle for a single recorded program execution.

    Instances are normally created via :func:`open_trace` rather than by
    calling the constructor directly.

    The trace maintains a *current position* (file, line, column, ticks)
    that is updated by navigation methods.  The position is available
    through the :attr:`location` and :attr:`ticks` properties.

    Parameters:
        path: Filesystem path to the trace.
        connection: An established :class:`DaemonConnection` to the backend.
        language: The detected source language.
        source_files: List of source files in the trace.
        total_events: Total number of execution events.
        initial_location: Initial location from the open-trace response.
        backend_id: The backend process ID assigned by the daemon.
    """

    def __init__(
        self,
        path: Union[str, Path],
        connection: DaemonConnection,
        language: str = "",
        source_files: Optional[list[str]] = None,
        total_events: int = 0,
        initial_location: Optional[dict] = None,
        backend_id: int = 0,
    ) -> None:
        self._path = str(path)
        self._connection = connection
        self._language = language
        self._source_files = source_files or []
        self._total_events = total_events
        self._backend_id = backend_id
        self._session: Optional["Session"] = None
        self._role: Optional[str] = None

        # Set initial location from open-trace response.
        if initial_location:
            self._location = Location(
                path=initial_location.get("path", ""),
                line=initial_location.get("line", 0),
                column=initial_location.get("column", 0),
            )
            self._ticks = initial_location.get("ticks", 0)
        else:
            self._location = Location(path="", line=0, column=0)
            self._ticks = 0

    def _bind_session(self, session: "Session", role: str) -> None:
        """Associate this trace with an owning multi-process :class:`Session`."""
        self._session = session
        self._role = role

    # --- Properties ---

    @property
    def location(self) -> Location:
        """Current execution location (path, line, column).

        Updated automatically by navigation methods such as
        :meth:`step_over`, :meth:`goto_ticks`, etc.

        Returns:
            A :class:`Location` representing the current source position.
        """
        return self._location

    @property
    def ticks(self) -> int:
        """Current execution timestamp (rr ticks).

        The ticks value is the current thread's rr tick count: a counter
        of retired conditional branches (approximated in rr's
        soft-counter mode) that never decreases as execution moves
        forward.  It does not identify a single stop: consecutive stops
        with no counted branch between them, often several lines, share
        one value.  :meth:`goto_ticks` returns to the earliest point that
        has it.

        Returns:
            An integer tick value.
        """
        return self._ticks

    @property
    def source_files(self) -> list[str]:
        """Source files present in the trace.

        Returns the list of source file paths that were captured when
        the trace was recorded.  These paths can be passed to
        :meth:`read_source` to retrieve file contents.

        Returns:
            A list of file path strings.
        """
        return self._source_files

    @property
    def total_events(self) -> int:
        """Total number of events in the trace.

        Events include I/O operations (stdout/stderr), signals, and
        other observable side effects.

        Returns:
            A non-negative integer event count.
        """
        return self._total_events

    @property
    def language(self) -> str:
        """Detected source language of the traced program.

        Examples: ``"nim"``, ``"rust"``, ``"c"``, ``"go"``.

        Returns:
            A lowercase language identifier string.
        """
        return self._language

    # --- Navigation ---

    def _navigate(self, method: str, **kwargs: object) -> Location:
        """Send a navigation request to the daemon.

        Builds a ``ct/py-navigate`` request with the given method name
        and optional extra arguments (e.g., ``ticks=12345``), sends it
        to the daemon, and updates the trace's current position from
        the response.

        Parameters:
            method: The navigation method name (e.g., ``"step_over"``).
            **kwargs: Extra arguments to include in the request.

        Returns:
            The new :class:`Location` after navigation.

        Raises:
            StopIteration: If the navigation reached the end (or start)
                of the trace.
            NavigationError: If the daemon reports an error.
        """
        args: dict = {
            "tracePath": self._path,
            "method": method,
        }
        args.update(kwargs)

        response = self._connection.send_request("ct/py-navigate", args)

        if not response.get("success"):
            message = response.get("message", f"{method} failed")
            raise NavigationError(message)

        body = response.get("body", {})

        # Update location to the new position.
        self._location = Location(
            path=body.get("path", ""),
            line=body.get("line", 0),
            column=body.get("column", 0),
        )
        self._ticks = body.get("ticks", 0)

        # Check for end-of-trace boundary.
        if body.get("endOfTrace", False):
            raise StopIteration("Reached end of trace")

        return self._location

    def step_over(self) -> Location:
        """Step to the next line (over function calls).

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At end of trace.
        """
        return self._navigate("step_over")

    def step_in(self) -> Location:
        """Step into the next function call.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At end of trace.
        """
        return self._navigate("step_in")

    def step_out(self) -> Location:
        """Step out of the current function.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At end of trace.
        """
        return self._navigate("step_out")

    def step_back(self) -> Location:
        """Step backwards one line.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At start of trace.
        """
        return self._navigate("step_back")

    def reverse_step_in(self) -> Location:
        """Reverse step into.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At start of trace.
        """
        return self._navigate("reverse_step_in")

    def reverse_step_out(self) -> Location:
        """Reverse step out.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At start of trace.
        """
        return self._navigate("reverse_step_out")

    def continue_forward(self) -> Location:
        """Continue forward until breakpoint or end of trace.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At end of trace.
        """
        return self._navigate("continue_forward")

    def continue_reverse(self) -> Location:
        """Continue reverse until breakpoint or start of trace.

        Returns:
            The new :class:`Location`.

        Raises:
            StopIteration: At start of trace.
        """
        return self._navigate("continue_reverse")

    def goto_ticks(self, ticks: int) -> Location:
        """Jump to a specific execution point by ticks.

        On an rr recording the replay goes to the first point at which the
        current thread's tick count equals *ticks*, and :attr:`ticks` then
        reads *ticks* (one more when the instruction there is itself a
        counted branch: after the seek the debugger is resynchronised with
        one instruction step).  Since consecutive stops can share a tick value
        (see :attr:`ticks`), that point can be lines before the stop the
        value was read at, and can be in code without source
        (``location.line == 0``).

        Parameters:
            ticks: The target rr tick value.

        Returns:
            The new :class:`Location`.

        Raises:
            NavigationError: When the recording never reaches *ticks*.
        """
        return self._navigate("goto_ticks", ticks=ticks)

    def goto_geid(self, geid: int) -> Location:
        """Jump to the event with global event id *geid* in a native recording.

        A geid is the recorder's global event id: the ``ct.mcr.geid`` a span
        marker carries and the ``geid`` parameter of a dive-in link.  The
        replay stops right after that event (after a span marker, right after
        the recorder call that wrote it), and :attr:`location`,
        :meth:`locals`, :meth:`evaluate` and :meth:`stack_trace` describe the
        program there.  A geid behind the current position replays from the
        recording's start, so geids can be visited in any order.  The
        forward steps and :meth:`continue_forward` execute the program from
        the restored position; the reverse steps (:meth:`step_back`,
        :meth:`reverse_step_in`, :meth:`reverse_step_out`) raise
        :class:`NavigationError` naming ``E0C``, as the replay of these
        recordings does not execute backward.

        It wraps the backend's ``ct/seek-to-geid`` request and is available
        for native (MCR) recordings only.

        Parameters:
            geid: The global event id to go to, a positive integer (geid 0
                names no event).

        Returns:
            The new :class:`Location`.

        Raises:
            ValueError: If *geid* is not a positive integer.  Nothing is sent
                to the daemon.
            NavigationError: If the replay refuses the geid or cannot seek by
                geid.  The message carries the replay's reason, for example
                ``E02`` for a geid beyond the recording, ``E09`` for a geid
                that names no position the replay can stop after (a lock
                release, the thread's start).  A recording the replay cannot
                serve (a multi-threaded one) is refused when it is opened.
        """
        # ``bool`` is an ``int`` subclass; ``goto_geid(True)`` is a caller
        # mistake, not geid 1.
        if isinstance(geid, bool) or not isinstance(geid, int) or geid < 1:
            raise ValueError(f"geid must be a positive integer, got {geid!r}")
        return self._navigate("goto_geid", geid=geid)

    # --- Inspection ---

    def current_location(self) -> Location:
        """Return the source location at the current execution point.

        Equivalent to reading the :attr:`location` property.

        Returns:
            A :class:`Location` representing the current source position.
        """
        return self._location

    def locals(self, depth: int = 3, count_budget: int = 3000) -> list[Variable]:
        """Return the local variables at the current execution point.

        Sends ``ct/py-locals`` to the daemon, which translates it to
        ``ct/load-locals`` on the backend.  Variables are returned with
        their children expanded up to *depth* levels.

        Parameters:
            depth: How many levels of nested children to expand.
                   ``1`` returns top-level variables with empty children;
                   ``3`` (the default) provides three levels of nesting.
            count_budget: Maximum total number of variable nodes to return.

        Returns:
            A list of :class:`Variable` instances.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-locals", {
            "tracePath": self._path,
            "depth": depth,
            "countBudget": count_budget,
        })
        if not response.get("success"):
            raise TraceError(response.get("message", "locals() failed"))
        body = response.get("body", {})
        return [self._parse_variable(v) for v in body.get("variables", [])]

    def evaluate(self, expression: str) -> str:
        """Evaluate *expression* in the current scope.

        Sends ``ct/py-evaluate`` to the daemon, which translates it to
        the DAP ``evaluate`` command on the backend.

        Parameters:
            expression: The expression to evaluate (e.g., ``"x + y"``).

        Returns:
            The string representation of the result.

        Raises:
            ExpressionError: If the expression cannot be evaluated.
        """
        response = self._connection.send_request("ct/py-evaluate", {
            "tracePath": self._path,
            "expression": expression,
        })
        if not response.get("success"):
            raise ExpressionError(
                response.get("message", f"evaluate({expression!r}) failed")
            )
        body = response.get("body", {})
        return body.get("result", "")

    def _goto_origin_hop(self, hop: OriginHop) -> Location:
        """Navigate to an :class:`OriginHop`, switching process if cross-process."""
        target_trace: Trace = self
        if (
            self._session is not None
            and hop.recording_id
            and hop.recording_id in self._session
        ):
            target_trace = self._session.select(hop.recording_id)
        if hop.ticks is not None and hop.ticks > 0:
            return target_trace.goto_ticks(hop.ticks)
        if hop.step_id > 0:
            return target_trace._navigate("goto_step", stepId=hop.step_id)
        return target_trace.goto_ticks(hop.ticks or 0)

    def value_origin(
        self,
        expression: str,
        *,
        step: Optional[int] = None,
        frame: Optional[int] = None,
        max_hops: int = 16,
        lazy: bool = False,
        continuation_token: Optional[str] = None,
        cross_process: bool = False,
    ) -> OriginChain:
        """Walk the backward dataflow chain for *expression*.

        Sends a ``ct/py-origin-chain`` request to the daemon, which
        forwards it to the backend's ``ct/originChain`` handler.  The
        backward search follows trivial copies / parameter passes /
        return captures / field-or-index accesses until it hits a
        computational expression, a literal, a parameter at the
        recording boundary, or another terminator (see spec §4.1).

        Parameters:
            expression: The identifier to query.  V1 is identifier-only;
                dotted paths are reserved for a future milestone.
            step: Optional step id at which to query.  Defaults to the
                trace's current execution point.
            frame: Optional DAP frame id.  Defaults to the topmost frame.
            max_hops: Maximum hops to walk in a single request
                (default 16).  Bumping this above ~32 is rarely useful;
                use *lazy* + the response's ``continuation_token``
                instead.
            lazy: When *True*, the server may return early with a
                continuation token so the chain can be lazily extended.
            continuation_token: Opaque cursor previously returned in
                ``OriginChain.continuation_token`` — resumes the walk
                from where the prior request stopped.
            cross_process: When *True*, follow correlation-marker boundaries
                across sibling processes in a multi-process session.

        Returns:
            An :class:`~codetracer.origin.OriginChain` whose attributes
            mirror the wire fields documented in the spec §4.1 table, with
            fluent ``.goto()`` bound on every hop.

        Raises:
            TraceError: When the daemon reports an error.
        """
        args: dict = {
            "tracePath": self._path,
            "variableName": expression,
            "maxHops": max_hops,
            "lazy": bool(lazy),
        }
        if cross_process:
            args["crossProcess"] = True
            if self._session is not None:
                args["sessionPath"] = self._session.path
        if step is not None:
            args["stepId"] = int(step)
        if frame is not None:
            args["frameId"] = int(frame)
        if continuation_token is not None:
            args["continuationToken"] = str(continuation_token)

        response = self._connection.send_request("ct/py-origin-chain", args)
        if not response.get("success"):
            raise TraceError(
                response.get("message", f"value_origin({expression!r}) failed")
            )

        body = response.get("body", {}) or {}
        # The daemon returns the OriginChain JSON verbatim (camelCase).
        return OriginChain.from_wire(body).bind_navigator(self._goto_origin_hop)

    def origin(
        self,
        expr: str,
        *,
        cross_process: bool = True,
        max_hops: int = 20,
        step: Optional[int] = None,
        frame: Optional[int] = None,
        lazy: bool = False,
        continuation_token: Optional[str] = None,
    ) -> OriginChain:
        """Trace the backward dataflow origin of *expr* (cross-process by default).

        Ergonomic wrapper around :meth:`value_origin` with
        ``cross_process=True`` and ``max_hops=20`` by default, returning an
        :class:`~codetracer.origin.OriginChain` with fluent ``.goto()`` on
        every hop (automatically switching processes across
        ``correlation_transition`` boundaries when bound to a :class:`Session`).
        """
        return self.value_origin(
            expr,
            step=step,
            frame=frame,
            max_hops=max_hops,
            lazy=lazy,
            continuation_token=continuation_token,
            cross_process=cross_process,
        )

    def stack_trace(self) -> list[Frame]:
        """Return the full call stack at the current execution point.

        Sends ``ct/py-stack-trace`` to the daemon, which translates it to
        the DAP ``stackTrace`` command on the backend.

        Returns:
            A list of :class:`Frame` instances, ordered from innermost
            (current function) to outermost (entry point).

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-stack-trace", {
            "tracePath": self._path,
        })
        if not response.get("success"):
            raise TraceError(response.get("message", "stack_trace() failed"))
        body = response.get("body", {})
        return [self._parse_frame(f) for f in body.get("frames", [])]

    def current_frame(self) -> Frame:
        """Return the topmost call frame at the current execution point.

        This is a convenience method equivalent to ``stack_trace()[0]``.

        Returns:
            A :class:`Frame` for the currently executing function.

        Raises:
            TraceError: If the daemon reports an error.
        """
        frames = self.stack_trace()
        if frames:
            return frames[0]
        return Frame(function_name="", location=self._location)

    def backtrace(self) -> list[Frame]:
        """Return the full call stack at the current execution point.

        Alias for :meth:`stack_trace`.

        Returns:
            A list of :class:`Frame` instances, ordered from innermost
            (current function) to outermost (entry point).

        Raises:
            TraceError: If the daemon reports an error.
        """
        return self.stack_trace()

    # --- Parse helpers ---

    @staticmethod
    def _parse_variable(data: dict) -> Variable:
        """Parse a variable dict from the daemon response into a
        :class:`Variable` instance, recursively parsing children."""
        children = [Trace._parse_variable(c) for c in data.get("children", [])]
        value = data.get("value", "")
        # A compound value can arrive as the backend's serialised ``Value``
        # object rather than as display text; render it the way the backend
        # renders values (``Value::text_repr``).
        if isinstance(value, dict):
            value = Trace._render_value(value)
        elif isinstance(value, str) and value.startswith('{"activeVariant"'):
            try:
                value = Trace._render_value(json.loads(value))
            except ValueError:
                pass
        return Variable(
            name=data.get("name", ""),
            value=value,
            type_name=data.get("type", None),
            children=children,
        )

    @staticmethod
    def _parse_frame(data: dict) -> Frame:
        """Parse a frame dict from the daemon response into a
        :class:`Frame` instance."""
        loc_data = data.get("location", {})
        location = Location(
            path=loc_data.get("path", ""),
            line=loc_data.get("line", 0),
            column=loc_data.get("column", 0),
        )
        return Frame(
            function_name=data.get("name", ""),
            location=location,
        )

    @staticmethod
    def _render_value(value) -> str:
        """Render a backend ``Value`` (a dict) as short text.

        Call arguments and return values come from the backend as
        structured values, not the display strings locals carry.  This
        mirrors the backend's own ``Value::text_repr``: strings quoted,
        sequences in brackets, structs in parentheses.
        """
        if value is None:
            return ""
        if not isinstance(value, dict):
            return str(value)
        kind = value.get("kind")
        elements = value.get("elements") or []
        if kind in ("Bool", 12):
            return "true" if value.get("b") else "false"
        if kind in ("Struct", 6) and elements:
            return "(" + ", ".join(Trace._render_value(e) for e in elements[:8]) + \
                (", …" if len(elements) > 8 else "") + ")"
        if elements:
            return "[" + ", ".join(Trace._render_value(e) for e in elements[:8]) + \
                (", …" if len(elements) > 8 else "") + "]"
        if kind in ("Seq", "Array", 0, 4):
            return "[]"
        if value.get("text") or kind in ("String", 9):
            return '"' + str(value.get("text", "")) + '"'
        if value.get("cText"):
            return '"' + str(value["cText"]) + '"'
        if value.get("c"):
            return "'" + str(value["c"]) + "'"
        for key in ("i", "f", "r"):
            if value.get(key) not in (None, ""):
                return str(value[key])
        if value.get("msg"):
            return f"<error: {value['msg']}>"
        if value.get("refValue"):
            return Trace._render_value(value["refValue"])
        if value.get("activeVariant"):
            inner = Trace._render_value(value.get("activeVariantValue"))
            return value["activeVariant"] + (f"({inner})" if inner else "")
        if kind in ("None", "none"):
            return "nil"
        return ""

    @staticmethod
    def _parse_call(data: dict) -> Call:
        """Parse a call dict from the daemon response into a
        :class:`Call` instance.

        The wire format uses ``name`` for the function name, ``location``
        for the source position (``rrTicks`` is the call's moment, the
        value :meth:`goto_ticks` takes), ``args`` for the arguments
        (``name``, ``text``, ``value``), ``returnValue`` for the return
        value, ``childrenCount`` for the number of child calls, and
        ``depth`` for the call-tree nesting level.
        """
        loc_data = data.get("location", {}) or {}
        location = Location(
            path=loc_data.get("path", ""),
            line=loc_data.get("line", 0),
            column=loc_data.get("column", 0) or 0,
        )

        arguments = []
        for arg in data.get("args", []) or []:
            text = arg.get("text") or Trace._render_value(arg.get("value"))
            arguments.append(Variable(name=arg.get("name", ""), value=text))

        return_value = None
        rv = data.get("returnValue")
        if rv is not None:
            rendered = Trace._render_value(rv)
            if rendered:
                # ``type_name`` keeps the value's kind where it says more
                # than the text: a recorder reports an exception unwinding
                # through a call as a Raw (or Error) return carrying its
                # message.
                kind = rv.get("kind") if isinstance(rv, dict) else None
                type_name = {16: "Raw", 24: "Error"}.get(kind) if isinstance(kind, int) else (
                    kind if kind in ("Raw", "Error") else None)
                return_value = Variable(name="return", value=rendered, type_name=type_name)

        ticks = loc_data.get("rrTicks")
        return Call(
            # A call search answers raw `Call` objects, which name the function
            # in ``rawName``; call-trace rows say ``name``.
            function_name=data.get("name") or data.get("rawName", ""),
            location=location,
            arguments=arguments,
            return_value=return_value,
            id=data.get("id", 0),
            children_count=data.get("childrenCount", 0),
            depth=data.get("depth", 0),
            ticks=ticks if isinstance(ticks, int) else None,
        )

    #: ``EventLogKind`` ordinals (codetracer_trace_types), as the daemon
    #: sends them in an event's ``kind``, mapped to the names
    #: :attr:`Event.kind` reports.
    EVENT_KINDS = (
        "stdout", "write_file", "write_other", "stdin", "read_file", "read_other",
        "read_dir", "open_dir", "close_dir", "socket", "open", "error",
        "trace_log", "evm", "stderr", "exec", "read_env", "write_env", "stat",
        "create_dir", "remove_dir", "remove_file", "rename", "change_dir",
    )

    @staticmethod
    def _parse_event(data: dict) -> Event:
        """Parse an event dict from the daemon response into an
        :class:`Event` instance.

        The daemon forwards the backend's event-log rows: ``kind`` is the
        ``EventLogKind`` ordinal (named through :attr:`EVENT_KINDS`;
        ``stdout``, ``stderr``, ``error``, ...), ``content`` the text,
        ``directLocationRRTicks`` the event's moment (what
        :meth:`goto_ticks` takes) and ``highLevelPath``/``highLevelLine``
        the source line that produced it.  ``metadata`` is a JSON object
        string (the stream, thread and frame) and becomes :attr:`Event.data`.
        Older wire shapes (``type``, ``ticks``, ``location``) are still read.
        """
        kind = data.get("kind", data.get("type", ""))
        if isinstance(kind, int):
            kinds = Trace.EVENT_KINDS
            kind = kinds[kind] if 0 <= kind < len(kinds) else f"kind{kind}"
        kind = str(kind or "")

        location = None
        loc_data = data.get("location")
        if loc_data:
            location = Location(
                path=loc_data.get("path", ""),
                line=loc_data.get("line", 0),
                column=loc_data.get("column", 0) or 0,
            )
        elif data.get("highLevelPath"):
            location = Location(path=data["highLevelPath"], line=data.get("highLevelLine", 0) or 0)

        ticks = data.get("directLocationRRTicks", data.get("ticks", 0))
        meta = data.get("metadata")
        parsed_meta = None
        if isinstance(meta, dict):
            parsed_meta = meta
        elif isinstance(meta, str) and meta.strip().startswith("{"):
            try:
                parsed_meta = json.loads(meta)
            except ValueError:
                parsed_meta = None

        content = data.get("content", "")
        return Event(
            kind=kind,
            message=content,
            location=location,
            data=parsed_meta,
            id=data.get("eventIndex", data.get("id", 0)) or 0,
            ticks=ticks if isinstance(ticks, int) else 0,
            content=content,
        )

    # --- Multi-process support ---

    def processes(self) -> list[Process]:
        """List processes in the trace.

        Multi-process traces contain multiple recorded processes.
        Single-process traces return a list with exactly one entry.

        Sends ``ct/py-processes`` to the daemon, which queries the
        backend for the list of recorded processes.

        Returns:
            A list of :class:`Process` instances.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-processes", {
            "tracePath": self._path,
        })
        if not response.get("success"):
            raise TraceError(response.get("message", "processes() failed"))
        body = response.get("body", {})
        procs = body.get("processes", [])
        return [
            Process(
                id=p["id"],
                name=p.get("name", ""),
                command=p.get("command", ""),
            )
            for p in procs
        ]

    def select_process(self, process_id: int) -> None:
        """Switch to a different process in a multi-process trace.

        After calling this method, all subsequent navigation and query
        methods (``step_over``, ``locals``, ``evaluate``, etc.) operate
        on the selected process.

        For single-process traces this is a no-op: the only process is
        already selected.

        Sends ``ct/py-select-process`` to the daemon, which issues a
        ``ct/select-replay`` command to the backend.

        Parameters:
            process_id: The :attr:`Process.id` of the process to select.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-select-process", {
            "tracePath": self._path,
            "processId": process_id,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "select_process() failed")
            )

    # --- Breakpoints and Watchpoints ---

    def add_breakpoint(self, path: str, line: int) -> int:
        """Set a breakpoint at the given source location.

        The daemon translates this into a DAP ``setBreakpoints`` command
        containing all breakpoints for the affected file, and waits for
        the backend to say whether the breakpoint actually bound.

        A returned ID therefore means the breakpoint is live in the
        replay engine, not merely that the request was accepted.  If the
        backend cannot place it — most commonly because *path* is not one
        of the paths the trace recorded — this raises rather than handing
        back an ID for a breakpoint that would never be hit.  (It used to
        return an ID regardless; the following
        :meth:`continue_forward` then ran to the end of the trace and
        raised ``StopIteration`` with nothing to explain why.)

        Note that binding is per *file*, not per line: a line inside a
        recorded file that no recorded step ever reached binds
        successfully and simply never fires.

        Parameters:
            path: The source file path where the breakpoint should be set.
                Best taken from :attr:`source_files`, which lists the
                paths exactly as the trace spells them.
            line: The line number for the breakpoint.

        Returns:
            A positive integer breakpoint ID that can be passed to
            :meth:`remove_breakpoint` to remove this breakpoint later.

        Raises:
            TraceError: If the daemon reports an error, or if the backend
                could not bind the breakpoint at *path*.
        """
        response = self._connection.send_request("ct/py-add-breakpoint", {
            "tracePath": self._path,
            "path": path,
            "line": line,
        })
        if not response.get("success"):
            raise TraceError(response.get("message", "add_breakpoint() failed"))
        return response.get("body", {}).get("breakpointId", 0)

    def remove_breakpoint(self, bp_id: int) -> None:
        """Remove a previously set breakpoint by its ID.

        Parameters:
            bp_id: The breakpoint ID returned by :meth:`add_breakpoint`.

        Raises:
            TraceError: If the daemon reports an error (e.g., unknown ID).
        """
        response = self._connection.send_request("ct/py-remove-breakpoint", {
            "tracePath": self._path,
            "breakpointId": bp_id,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "remove_breakpoint() failed")
            )

    def add_watchpoint(self, expression: str) -> int:
        """Set a watchpoint that triggers when the expression's value changes.

        The daemon translates this into a DAP ``setDataBreakpoints``
        command, and waits for the backend to say whether the watchpoint
        was accepted.

        A returned ID therefore means the backend accepted the
        watchpoint, not merely that the request was sent.  (It used to
        return an ID regardless; the following :meth:`continue_forward`
        then ran to the end of the trace and raised ``StopIteration``
        with nothing to explain why.)

        **What a watchpoint means over a recording.** A live debugger
        implements one with a hardware watch register that traps on a
        write to an address.  A recording has no CPU — what it has is
        the value each variable held at each recorded step.  So this is
        a **value-change watchpoint**: the next
        :meth:`continue_forward` stops at the first later step at which
        ``expression``'s recorded value differs from the value it held
        before.  Coming into scope is not a change, and a step that
        does not record the variable leaves the watch undisturbed.

        **What cannot be watched.** The backend refuses these, each
        with a distinct reason carried on the :class:`TraceError`:

        * Anything that is not a plain variable name.  A recording
          indexes values by variable, not by address or expression, so
          ``obj.field``, ``arr[0]``, ``*ptr`` and ``counter + 1``
          cannot be watched.
        * Reads.  A recording samples what a variable *held*; it does
          not record that a value was *read*, and a read leaves no
          trace in the data to recover.  Only value changes (writes)
          can be answered.
        * Conditions.  :meth:`add_breakpoint` supports them; the
          value-change scan does not yet, and honouring the request
          while ignoring the condition would stop in the wrong place
          with nothing to say so.
        * Variables this recording never captured.
        * Recordings held by a backend with no per-step value table —
          MCR/emulator and recreator traces.  Materialized recordings
          (the Python/Ruby/Noir DB backends) are the ones that support
          watchpoints.

        Parameters:
            expression: The variable to watch (e.g., ``"counter"``).
                Must be a plain identifier — see above.

        Returns:
            A positive integer watchpoint ID that can be passed to
            :meth:`remove_watchpoint`.

        Raises:
            TraceError: If the daemon reports an error, or if the
                backend did not accept the watchpoint.  The message
                carries the backend's own reason.
        """
        response = self._connection.send_request("ct/py-add-watchpoint", {
            "tracePath": self._path,
            "expression": expression,
        })
        if not response.get("success"):
            # A refused watchpoint carries a CLOSED-SET reason beside
            # the prose (see the "What cannot be watched" list above).
            # Surface it on the exception so a caller can branch on
            # `err.refusal` instead of matching on English -- "you named
            # something this recording never captured" and "this kind of
            # watchpoint is not possible over a recording at all" have
            # entirely different fixes.
            body = response.get("body") or {}
            refusal = body.get("refusal") or ""
            refusal_code = body.get("refusalCode")
            hint = body.get("hint") or ""
            if refusal or refusal_code is not None:
                raise RefusalError(
                    response.get("message", "add_watchpoint() failed"),
                    code=str(refusal_code or refusal),
                    refusal=str(refusal),
                    hint=str(hint),
                )
            error = TraceError(
                response.get("message", "add_watchpoint() failed")
            )
            error.refusal = body.get("refusal")  # type: ignore[attr-defined]
            error.refusal_code = body.get("refusalCode")  # type: ignore[attr-defined]
            raise error
        return response.get("body", {}).get("watchpointId", 0)

    def remove_watchpoint(self, wp_id: int) -> None:
        """Remove a previously set watchpoint by its ID.

        Parameters:
            wp_id: The watchpoint ID returned by :meth:`add_watchpoint`.

        Raises:
            TraceError: If the daemon reports an error (e.g., unknown ID).
        """
        response = self._connection.send_request("ct/py-remove-watchpoint", {
            "tracePath": self._path,
            "watchpointId": wp_id,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "remove_watchpoint() failed")
            )

    # --- Tracepoints (printf debugging without recompilation) ---

    def add_tracepoint(
        self,
        path: str,
        expr_or_line: Union[str, int],
        expression: Optional[str] = None,
        *,
        anchor: Optional[str] = None,
        before: Optional[list[str]] = None,
        after: Optional[list[str]] = None,
        function: Optional[str] = None,
        line: Optional[int] = None,
    ) -> int:
        """Add a tracepoint that evaluates an expression each time
        execution passes through a source location.

        Supports both calling conventions:

        1. **Legacy line-based form** (100% backward compatible)::

               t.add_tracepoint("src/main.py", 42, "log(x, y)")

        2. **Patch/context-anchored form** (drift-resilient, recommended for agents)::

               t.add_tracepoint(
                   "src/main.py",
                   "log(x, y)",
                   anchor="ship.shield -= damage",
                   before=["if damage > 0:"],
                   after=["if ship.shield <= 0:"],
                   function="applyHit",
                   line=21,
               )

        If context anchoring resolves to ``ambiguous`` or ``unmatched``,
        raises :class:`AnchorDriftError` with candidate lines and an
        actionable hint instead of silently attaching to a stale line.

        No evaluation happens until :meth:`run_tracepoints` is called.
        """
        if isinstance(expr_or_line, int) and not isinstance(expr_or_line, bool):
            # Legacy positional form: add_tracepoint(path, line, expression)
            if expression is None:
                raise TypeError(
                    "add_tracepoint(path, line, expression) requires expression "
                    "when the second argument is a line number"
                )
            resolved_line: Optional[int] = expr_or_line
            resolved_expr = expression
        elif isinstance(expr_or_line, str):
            # New ergonomic form: add_tracepoint(path, expr, *, anchor=, ...)
            if expression is not None:
                raise TypeError(
                    "Pass either add_tracepoint(path, line, expression) or "
                    "add_tracepoint(path, expr, *, anchor=..., line=...)"
                )
            resolved_expr = expr_or_line
            resolved_line = line
            if (
                anchor is None
                and not before
                and not after
                and function is None
                and resolved_line is None
            ):
                raise ValueError(
                    "add_tracepoint(path, expr, ...) requires at least one "
                    "locator: anchor=, before=, after=, function=, or line="
                )
        else:
            raise TypeError(
                f"Second argument must be expr (str) or line (int), got "
                f"{type(expr_or_line).__name__}"
            )

        args: dict[str, Any] = {
            "tracePath": self._path,
            "path": path,
            "expression": resolved_expr,
        }
        if resolved_line is not None:
            args["line"] = int(resolved_line)
        anchor_ctx: dict[str, Any] = {}
        if anchor is not None:
            anchor_ctx["anchor"] = anchor
        if before is not None:
            anchor_ctx["before"] = list(before)
        if after is not None:
            anchor_ctx["after"] = list(after)
        if function is not None:
            anchor_ctx["functionHint"] = function
        if resolved_line is not None and anchor_ctx:
            anchor_ctx["lineHint"] = int(resolved_line)
        if anchor_ctx:
            args["anchorContext"] = anchor_ctx

        response = self._connection.send_request("ct/py-add-tracepoint", args)
        if not response.get("success"):
            _raise_if_anchor_drift(
                response,
                default_path=path,
                default_message=f"add_tracepoint({path!r}) anchor drifted",
            )
            raise TraceError(
                response.get("message", "add_tracepoint() failed")
            )
        body = response.get("body") or {}
        if str(body.get("anchorStatus", "")).lower() in ("ambiguous", "unmatched"):
            _raise_if_anchor_drift(
                response,
                default_path=path,
                default_message=f"add_tracepoint({path!r}) anchor drifted",
            )
        return int(body.get("tracepointId", 0) or 0)

    def remove_tracepoint(self, tp_id: int) -> None:
        """Remove a previously set tracepoint by its ID.

        Parameters:
            tp_id: The tracepoint ID returned by :meth:`add_tracepoint`.

        Raises:
            TraceError: If the daemon reports an error (e.g., unknown ID).
        """
        response = self._connection.send_request("ct/py-remove-tracepoint", {
            "tracePath": self._path,
            "tracepointId": tp_id,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "remove_tracepoint() failed")
            )

    def run_tracepoints(self, limit=_REQUIRED, *, stop_after=None) -> list:
        """Execute all active tracepoints across the trace.

        Replays the recorded execution, evaluating every active tracepoint
        at each matching line, until *limit* hits were collected.

        Parameters:
            limit: Maximum number of hits to collect. REQUIRED, so that a
                script that wants every hit of a long recording says so:
                pass ``limit=None`` for every hit.
            stop_after: The older spelling of *limit* (``-1`` for every
                hit); accepted when *limit* is not given.

        Returns:
            A list of dicts, each with keys:

            - ``tracepointId`` (int): Which tracepoint produced this hit.
            - ``path`` (str): Source file path.
            - ``line`` (int): Line number.
            - ``ticks`` (int): Execution timestamp.
            - ``iteration`` (int): Visit index (0 for first hit, etc.).
            - ``values`` (list[dict]): Evaluated expression results,
              each ``{"name": str, "value": str}``.

        Raises:
            TypeError: If neither *limit* nor *stop_after* is given.
            ValueError: If *limit* is not a non-negative int or None.
            TraceError: If the daemon reports an error.
        """
        if limit is _REQUIRED:
            if stop_after is None:
                raise TypeError(
                    "run_tracepoints() needs an explicit limit: "
                    "run_tracepoints(limit=N), or limit=None for every hit"
                )
            limit = None if stop_after < 0 else stop_after
        if limit is not None and (
            isinstance(limit, bool) or not isinstance(limit, int) or limit < 0
        ):
            raise ValueError("limit must be a non-negative int or None")
        response = self._connection.send_request("ct/py-run-tracepoints", {
            "tracePath": self._path,
            "limit": -1 if limit is None else limit,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "run_tracepoints() failed")
            )
        body = response.get("body", {})
        return body.get("results", [])

    # --- Value Trace (formerly "flow") / structure ---

    def value_trace(self, path: str, line: int, mode: str = "call") -> ValueTrace:
        """Return value-trace (omniscience) data for a code location.

        Shows all variable values across execution of a function or line.
        This is CodeTracer's signature feature.

        Parameters:
            path: Source file path (relative or absolute, as stored in
                  the trace metadata).
            line: Line number to query.
            mode: ``"call"`` to see the full function call containing the
                  line, or ``"line"`` to see only the specific line's
                  executions.

        Returns:
            A :class:`ValueTrace` instance with steps and detected loops.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-flow", {
            "tracePath": self._path,
            "path": path,
            "line": line,
            "mode": mode,
        })
        if not response.get("success"):
            raise TraceError(response.get("message", "value_trace() failed"))

        body = response.get("body", {})

        steps = []
        for s in body.get("steps", []):
            steps.append(FlowStep(
                location=Location(path=path, line=s.get("line", 0)),
                ticks=s.get("ticks", 0),
                loop_id=s.get("loopId", 0),
                iteration=s.get("iteration", 0),
                before_values=s.get("beforeValues", {}),
                after_values=s.get("afterValues", {}),
            ))

        loops = []
        for lp in body.get("loops", []):
            loops.append(Loop(
                id=lp.get("id", 0),
                start_line=lp.get("startLine", 0),
                end_line=lp.get("endLine", 0),
                iteration_count=lp.get("iterationCount", 0),
            ))

        return ValueTrace(steps=steps, loops=loops)

    def flow(self, path: str, line: int, mode: str = "call") -> ValueTrace:
        """Return value-trace data for a code location.

        .. deprecated::
            Use :meth:`value_trace` instead.  This method is retained as
            an alias for backwards compatibility and will be removed in a
            future release.
        """
        import warnings

        warnings.warn(
            "Trace.flow() is deprecated; use Trace.value_trace() instead.",
            DeprecationWarning,
            stacklevel=2,
        )
        return self.value_trace(path, line, mode)

    def loops(self) -> list[Loop]:
        """Return all detected loops in the trace.

        .. note:: Not yet implemented -- will be available in a later milestone.

        Raises:
            NotImplementedError: Always.
        """
        raise NotImplementedError("Will be implemented in a later milestone")

    def calltrace(
        self,
        start: int = 0,
        count: int = 50,
        depth: int = 10,
    ) -> list[Call]:
        """Return a section of the call trace.

        Sends ``ct/py-calltrace`` to the daemon, which translates it to
        ``ct/load-calltrace-section`` on the backend.

        Parameters:
            start: Index of the first call to return (0-based).
            count: Maximum number of calls to return.
            depth: Maximum nesting depth to include.

        Returns:
            A list of :class:`Call` instances.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-calltrace", {
            "tracePath": self._path,
            "start": start,
            "count": count,
            "depth": depth,
        })
        if not response.get("success"):
            raise TraceError(response.get("message", "calltrace() failed"))
        body = response.get("body", {})
        total = body.get("totalCallsCount")
        self._last_total_calls = total if isinstance(total, int) else None
        return [self._parse_call(c) for c in body.get("calls", [])]

    def search_calltrace(
        self,
        query: str,
        limit: int = 100,
    ) -> list[Call]:
        """Search the call trace for functions matching *query*.

        Sends ``ct/py-search-calltrace`` to the daemon, which translates
        it to ``ct/search-calltrace`` on the backend.

        Parameters:
            query: Substring to search for in function names.
            limit: Maximum number of results to return.

        Returns:
            A list of matching :class:`Call` instances.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-search-calltrace", {
            "tracePath": self._path,
            "query": query,
            "limit": limit,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "search_calltrace() failed")
            )
        body = response.get("body", {})
        return [self._parse_call(c) for c in body.get("calls", [])]

    def events(
        self,
        start: int = 0,
        count: int = 100,
        type_filter: Optional[str] = None,
        search: Optional[str] = None,
    ) -> list[Event]:
        """Return recorded trace events.

        Sends ``ct/py-events`` to the daemon, which translates it to
        ``ct/event-load`` on the backend.

        Parameters:
            start: Index of the first event to return (0-based).
            count: Maximum number of events to return.
            type_filter: If provided, only return events of this type
                         (e.g. ``"stdout"``, ``"stderr"``).
            search: If provided, filter events by content matching.

        Returns:
            A list of :class:`Event` instances.

        Raises:
            TraceError: If the daemon reports an error.
        """
        args: dict = {
            "tracePath": self._path,
            "start": start,
            "count": count,
        }
        if type_filter is not None:
            args["typeFilter"] = type_filter
        if search is not None:
            args["search"] = search

        response = self._connection.send_request("ct/py-events", args)
        if not response.get("success"):
            raise TraceError(response.get("message", "events() failed"))
        body = response.get("body", {})
        return [self._parse_event(e) for e in body.get("events", [])]

    def terminal_output(
        self,
        start_line: int = 0,
        end_line: int = -1,
    ) -> str:
        """Return the recorded terminal (stdout) output.

        Sends ``ct/py-terminal`` to the daemon, which translates it to
        ``ct/load-terminal`` on the backend.

        Parameters:
            start_line: First line of output to return (0-based).
            end_line: Last line of output to return (-1 = all lines).

        Returns:
            The terminal output as a string.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-terminal", {
            "tracePath": self._path,
            "startLine": start_line,
            "endLine": end_line,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "terminal_output() failed")
            )
        return response.get("body", {}).get("output", "")

    def read_source(self, path: str) -> str:
        """Read the content of a source file from the trace.

        Sends ``ct/py-read-source`` to the daemon, which translates it
        to a DAP ``source`` request on the backend.  Unless the trace was
        opened with ``host_source_reads=True``, only the recording's own
        copy of the file is read; a file it carries no copy of is refused.

        Parameters:
            path: The source file path (as listed in :attr:`source_files`
                  or in a :class:`Location`).

        Returns:
            The file content as a string.

        Raises:
            TraceError: If the daemon reports an error.
        """
        response = self._connection.send_request("ct/py-read-source", {
            "tracePath": self._path,
            "path": path,
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "read_source() failed")
            )
        return response.get("body", {}).get("content", "")

    def calls(self, function_name: Optional[str] = None) -> list[Call]:
        """Return recorded function calls.

        Convenience wrapper around :meth:`calltrace` and
        :meth:`search_calltrace`.

        Parameters:
            function_name: If provided, only return calls matching this name.

        Returns:
            A list of :class:`Call` instances.
        """
        if function_name is not None:
            return self.search_calltrace(function_name)
        return self.calltrace()

    def process_info(self) -> Process:
        """Return metadata about the recorded process.

        .. note:: Not yet implemented -- will be available in a later milestone.

        Raises:
            NotImplementedError: Always.
        """
        raise NotImplementedError("Will be implemented in a later milestone")

    # --- MCR memory-diff diagnostic (MW47 Phase 2) ---

    def memory_diff(
        self,
        event_a: int,
        event_b: int,
        max_diffs: int = 16,
    ) -> MemoryDiffResult:
        """Diff two ``evMemorySnapshot`` events captured by MCR.

        MCR's MW47 producer (``ct_interpose`` on Windows) emits an
        ``evMemorySnapshot`` event into the calling thread's per-thread
        ring at every event boundary when
        ``CT_MEMORY_SNAPSHOT_AT_EVENT=1`` is set at recording time.
        The event carries page-granularity ``xxh64`` hashes of every
        writable region in the process.

        This method asks the daemon to compute the page-by-page diff
        between snapshot ``event_a`` and snapshot ``event_b`` (referenced
        by Global Event ID).  It also scans every snapshot in the open
        interval ``(event_a, event_b]`` for the *earliest* one whose
        page hashes diverge from snapshot A — returned as
        ``MemoryDiffResult.first_divergence_event_geid``.  Agents binary-
        search on this field to localise the exact event boundary at
        which the missing-capture surface fired.

        See also: ``examples/mcr_memory_diff_bisect.py`` for a worked
        binary-search agent script, and the spec for the agentic
        cascade-peeling workflow in
        ``codetracer-specs/Planned-Features/CodeTracer-MCP-Server.md``.

        Per ``feedback_mcr_divergence_is_a_bug``: this primitive is
        diagnostic-only.  It surfaces divergence; it must NEVER be used
        to normalise it away.

        Parameters:
            event_a:   GEID of the first snapshot to compare.
            event_b:   GEID of the second snapshot to compare.
            max_diffs: Cap on the number of differing pages returned in
                       the response (default 16).  ``differing_pages``
                       always reports the true total; ``truncated`` is
                       set when ``differing_pages > len(diffs)``.

        Returns:
            A :class:`MemoryDiffResult` describing the diff.

        Raises:
            TraceError: If the daemon reports an error (no snapshot
                events recorded, GEIDs not found, decoder failure, etc.).
        """
        response = self._connection.send_request("ct/py-memory-diff", {
            "tracePath": self._path,
            "eventA": int(event_a),
            "eventB": int(event_b),
            "maxDiffs": int(max_diffs),
        })
        if not response.get("success"):
            raise TraceError(
                response.get("message", "memory_diff() failed")
            )
        body = response.get("body", {})
        diffs_raw = body.get("diffs", []) or []
        diffs = [
            MemoryPageDiff(
                page_index=int(d.get("pageIndex", 0)),
                page_va=str(d.get("pageVa", "0x0")),
                region_base=str(d.get("regionBase", "0x0")),
                region_protect=int(d.get("regionProtect", 0)),
                hash_recorded=str(d.get("hashRecorded", "0x0")),
                hash_replayed=str(d.get("hashReplayed", "0x0")),
            )
            for d in diffs_raw
        ]
        return MemoryDiffResult(
            event_a=int(body.get("eventA", event_a)),
            event_b=int(body.get("eventB", event_b)),
            snapshots_in_range=int(body.get("snapshotsInRange", 0)),
            pages_compared=int(body.get("pagesCompared", 0)),
            differing_pages=int(body.get("differingPages", 0)),
            truncated=bool(body.get("truncated", False)),
            first_divergence_event_geid=int(
                body.get("firstDivergenceEventGeid", -1)
            ),
            diffs=diffs,
        )

    def memory_diff_record_vs_replay(
        self,
        replay_snapshot_path: Union[str, Path],
        geid: int,
        max_diffs: int = 16,
    ) -> MemoryDiffResult:
        """Diff the recorded memory snapshot at ``geid`` against the
        replayer's single-shot snapshot at the same GEID (MW47 Phase 3).

        Use this when you need to localise where the replay diverges
        from the recording, NOT where two snapshots inside a single
        recording diverge (that's :meth:`memory_diff`).  The Phase 3
        wire produces ONE matched pair per call: the recorded
        ``evMemorySnapshot`` event at ``geid`` plus the replayer's
        standalone snapshot file written by
        ``CT_REPLAY_SNAPSHOT_AT_GEID=geid``.

        **Setup**: record the program with
        ``CT_MEMORY_SNAPSHOT_AT_GEID=N``; replay it with the verify
        harness and ``CT_REPLAY_SNAPSHOT_AT_GEID=N`` plus
        ``CT_REPLAY_SNAPSHOT_OUT_PATH=<some path>``; then call this
        method with the same ``N`` and the same ``<some path>``.  The
        worked example
        ``examples/mcr_record_vs_replay_bisect.py`` shows the full
        binary search.

        **Algorithm** (the user's 2026-06-01 description, verbatim):

        > "We can do something like binary search.  Capture snapshot at
        > event X.  If the snapshots differ, look for divergence earlier.
        > If the snapshots are the same, look later."

        Each iteration re-records + re-replays at the new midpoint, then
        calls this method; the agent halves the search window until the
        first divergent GEID is pinned.

        **CLR non-determinism caveat**: if successive recordings produce
        diverging event streams (e.g. a CLR fixture whose JIT scheduling
        introduces a different GEID for "the same logical operation"
        across runs), the bisect may not converge — the agent can spot
        this by watching whether the diff at the same GEID changes
        between adjacent iterations.

        Per ``feedback_mcr_divergence_is_a_bug``: this is diagnostic-only.
        Surface divergence; NEVER normalise it away.

        Parameters:
            replay_snapshot_path: Filesystem path to the standalone
                snapshot file produced by the replayer (the value of
                ``CT_REPLAY_SNAPSHOT_OUT_PATH`` for that run).
            geid:      GEID at which both the recorder and the replayer
                       were configured to take their single-shot
                       snapshot.
            max_diffs: Cap on the number of differing pages returned in
                       the response (default 16).  ``differing_pages``
                       always reports the true total; ``truncated`` is
                       set when ``differing_pages > len(diffs)``.

        Returns:
            A :class:`MemoryDiffResult` describing the diff.  When the
            recorded and replayed snapshots agree on every page hash,
            ``differing_pages == 0`` and
            ``first_divergence_event_geid == -1``.  Otherwise
            ``first_divergence_event_geid == geid``.

        Raises:
            TraceError: If the daemon reports an error (recorded
                snapshot not found at ``geid``, replay snapshot file
                missing / corrupt, GEIDs mismatched, etc.).
        """
        response = self._connection.send_request(
            "ct/py-memory-diff-record-vs-replay",
            {
                "recordTrace": self._path,
                "replaySnapshot": str(replay_snapshot_path),
                "geid": int(geid),
                "maxDiffs": int(max_diffs),
            },
        )
        if not response.get("success"):
            raise TraceError(
                response.get("message", "memory_diff_record_vs_replay() failed")
            )
        body = response.get("body", {})
        diffs_raw = body.get("diffs", []) or []
        diffs = [
            MemoryPageDiff(
                page_index=int(d.get("pageIndex", 0)),
                page_va=str(d.get("pageVa", "0x0")),
                region_base=str(d.get("regionBase", "0x0")),
                region_protect=int(d.get("regionProtect", 0)),
                hash_recorded=str(d.get("hashRecorded", "0x0")),
                hash_replayed=str(d.get("hashReplayed", "0x0")),
            )
            for d in diffs_raw
        ]
        return MemoryDiffResult(
            event_a=int(body.get("eventA", geid)),
            event_b=int(body.get("eventB", geid)),
            snapshots_in_range=int(body.get("snapshotsInRange", 2)),
            pages_compared=int(body.get("pagesCompared", 0)),
            differing_pages=int(body.get("differingPages", 0)),
            truncated=bool(body.get("truncated", False)),
            first_divergence_event_geid=int(
                body.get("firstDivergenceEventGeid", -1)
            ),
            diffs=diffs,
        )

    # --- Unified Chronology, Value History, Macro/Sourcemap & Coverage ---

    def _goto_ticks_or_step(
        self, ticks: Optional[int], step_id: Optional[int]
    ) -> Location:
        if ticks is not None and ticks > 0:
            return self.goto_ticks(ticks)
        if step_id is not None and step_id > 0:
            return self._navigate("goto_step", stepId=step_id)
        return self.goto_ticks(ticks or 0)

    def chronology(
        self,
        preset: str = "high_level",
        *,
        category: Optional[Union[str, list[str]]] = None,
        schema_id: Optional[str] = None,
        search: Optional[str] = None,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
    ) -> Page[ChronologyEvent]:
        """Return a lazily paged slice of Unified Chronology events.

        Backed by ``ct/event-load`` with unified chronology presets:

        - ``"high_level"`` (default): high-level milestones (HTTP, tx, P2P, errors, custom)
        - ``"http"``: HTTP request spans (``category="http"``, ``schema_id="http"``)
        - ``"transactions"``: on-chain/EVM transaction spans (``category="tx"``, ``schema_id="tx"``)
        - ``"all"``: both high-level and detail I/O events
        """
        start, count = _validate_paging(start, count)
        if preset not in VALID_CHRONOLOGY_PRESETS:
            raise ValueError(
                f"Unknown chronology preset {preset!r}; expected one of "
                f"{VALID_CHRONOLOGY_PRESETS}"
            )

        args: dict[str, Any] = {
            "tracePath": self._path,
            "start": start,
            "count": count,
            "includeSpans": True,
        }
        if preset == "high_level":
            args["importance"] = "high_level"
        elif preset == "http":
            args["importance"] = "high_level"
            args["categories"] = ["http"]
            args["schemaId"] = "http"
        elif preset == "transactions":
            args["importance"] = "high_level"
            args["categories"] = ["tx"]
            args["schemaId"] = "tx"

        if category is not None:
            cats = [category] if isinstance(category, str) else list(category)
            args["categories"] = cats
        if schema_id is not None:
            args["schemaId"] = schema_id
        if search is not None:
            args["search"] = search

        response = self._connection.send_request("ct/event-load", args)
        if not response.get("success"):
            raise TraceError(
                response.get("message", "chronology() failed")
            )

        body = response.get("body") or {}
        raw_events = body.get("events") or []
        items: list[ChronologyEvent] = []
        for idx, ev in enumerate(raw_events):
            parsed_ev = self._parse_event(ev)
            ticks = int(
                ev.get(
                    "directLocationRRTicks",
                    ev.get("ticks", parsed_ev.ticks),
                )
                or 0
            )
            step_raw = ev.get("stepId", ev.get("step_id"))
            step_id = int(step_raw) if step_raw is not None else None
            dur_raw = ev.get("durationNs", ev.get("duration_ns"))
            duration_ns = int(dur_raw) if dur_raw is not None else None
            fields_raw = ev.get("fields")
            fields_dict = (
                dict(fields_raw)
                if isinstance(fields_raw, dict)
                else (dict(parsed_ev.data) if isinstance(parsed_ev.data, dict) else {})
            )
            loc = _parse_location(ev.get("location")) or parsed_ev.location
            items.append(
                ChronologyEvent(
                    id=int(ev.get("eventIndex", ev.get("id", start + idx)) or 0),
                    kind=parsed_ev.kind,
                    importance=str(
                        ev.get("importance", "high_level" if preset != "all" else "detail")
                    ),
                    category=str(ev.get("category", "io")),
                    schema_id=ev.get("schemaId", ev.get("schema_id")),
                    process_name=str(
                        ev.get("processName", ev.get("process_name", self._role or ""))
                    ),
                    message=str(ev.get("message", ev.get("content", parsed_ev.message))),
                    ticks=ticks,
                    step_id=step_id,
                    duration_ns=duration_ns,
                    status=(
                        str(ev["status"])
                        if ev.get("status") is not None
                        else None
                    ),
                    location=loc,
                    fields=fields_dict,
                    custom_html=ev.get("customHtml", ev.get("custom_html")),
                    _goto_fn=lambda t=ticks, s=step_id: self._goto_ticks_or_step(t, s),
                )
            )

        total_raw = body.get(
            "totalCount", body.get("total", body.get("totalEvents"))
        )
        total = int(total_raw) if total_raw is not None else start + len(items)
        has_more_raw = body.get("hasMore", body.get("has_more"))
        has_more = (
            bool(has_more_raw)
            if has_more_raw is not None
            else (start + len(items)) < total
        )

        return Page(
            items,
            start=start,
            count=count,
            total=total,
            has_more=has_more,
            fetch_next=lambda next_s, next_c: self.chronology(
                preset=preset,
                category=category,
                schema_id=schema_id,
                search=search,
                start=next_s,
                count=next_c,
            ),
        )

    def value_history(
        self,
        var: str,
        start: int = 0,
        count: int = DEFAULT_PAGE_COUNT,
        *,
        frame: Optional[int] = None,
        include_origin: bool = True,
    ) -> Page[ValueChange]:
        """Return a lazily paged history of recorded value changes for *var*.

        Backed by ``ct/load-history``.  When the recording backend lacks a
        per-step value table (DAP refusal ``6206`` /
        ``backendLacksValueHistory``), raises :class:`RefusalError` with
        ``code`` and an actionable ``hint``.
        """
        start, count = _validate_paging(start, count)
        if not isinstance(var, str) or not var.strip():
            raise ValueError("var must be a non-empty variable name")

        args: dict[str, Any] = {
            "tracePath": self._path,
            "variableName": var,
            "start": start,
            "count": count,
            "includeOriginSummary": bool(include_origin),
        }
        if frame is not None:
            args["frameId"] = int(frame)

        response = self._connection.send_request("ct/load-history", args)
        if not response.get("success"):
            body = response.get("body") or {}
            refusal = str(body.get("refusal", ""))
            code = str(body.get("refusalCode", body.get("code", "")))
            message = response.get("message", f"value_history({var!r}) failed")
            if (
                refusal
                or code
                or "backendLacksValueHistory" in message
                or "6206" in message
            ):
                resolved_code = code or ("6206" if "6206" in message or "backendLacksValueHistory" in message else refusal)
                resolved_refusal = refusal or (
                    "backendLacksValueHistory"
                    if "6206" in resolved_code or "backendLacksValueHistory" in message
                    else resolved_code
                )
                hint = str(body.get("hint", "")) or (
                    "This recording backend lacks a per-step value table; use "
                    "trace.add_tracepoint(path, f'log({var})', anchor=...) + "
                    "trace.run_tracepoints(limit=60) instead."
                )
                raise RefusalError(
                    message,
                    code=resolved_code,
                    refusal=resolved_refusal,
                    hint=hint,
                )
            raise TraceError(message)

        body = response.get("body") or {}
        raw_entries = body.get("history", body.get("entries", body.get("changes", []))) or []
        items: list[ValueChange] = []
        prev_val: Optional[str] = None
        for idx, entry in enumerate(raw_entries):
            val_raw = entry.get("value")
            val_str = (
                self._render_value(val_raw)
                if isinstance(val_raw, dict)
                else str("" if val_raw is None else val_raw)
            )
            prev_raw = entry.get("previousValue", entry.get("previous_value"))
            if prev_raw is not None:
                prev_str: Optional[str] = (
                    self._render_value(prev_raw)
                    if isinstance(prev_raw, dict)
                    else str(prev_raw)
                )
            else:
                prev_str = prev_val

            ticks = int(
                entry.get("ticks", entry.get("rrTicks", 0)) or 0
            )
            step_raw = entry.get("stepId", entry.get("step_id"))
            step_id = int(step_raw) if step_raw is not None else None
            loc = _parse_location(entry.get("location"))
            origin_raw = entry.get("originSummary", entry.get("origin_summary"))
            origin_str = (
                str(origin_raw.get("text", origin_raw))
                if isinstance(origin_raw, dict)
                else (str(origin_raw) if origin_raw is not None else None)
            )
            items.append(
                ValueChange(
                    variable=str(entry.get("variable", var)),
                    value=val_str,
                    previous_value=prev_str,
                    ticks=ticks,
                    step_id=step_id,
                    location=loc,
                    origin_summary=origin_str,
                    index=int(entry.get("index", start + idx) or 0),
                    _goto_fn=lambda t=ticks, s=step_id: self._goto_ticks_or_step(t, s),
                )
            )
            prev_val = val_str

        total_raw = body.get("total", body.get("totalCount"))
        total = int(total_raw) if total_raw is not None else start + len(items)
        has_more_raw = body.get("hasMore", body.get("has_more"))
        has_more = (
            bool(has_more_raw)
            if has_more_raw is not None
            else (start + len(items)) < total
        )

        return Page(
            items,
            start=start,
            count=count,
            total=total,
            has_more=has_more,
            fetch_next=lambda next_s, next_c: self.value_history(
                var,
                start=next_s,
                count=next_c,
                frame=frame,
                include_origin=include_origin,
            ),
        )

    def macro_expansions(self, path: str, line: int) -> list[MacroExpansion]:
        """Inspect macro expansions originating at *path*:*line*."""
        response = self._connection.send_request(
            "ct/py-macro-expansions",
            {"tracePath": self._path, "path": path, "line": int(line)},
        )
        if not response.get("success"):
            _raise_if_refusal(
                response, default_message=f"macro_expansions({path!r}, {line}) refused"
            )
            raise TraceError(
                response.get(
                    "message", f"macro_expansions({path!r}, {line}) failed"
                )
            )
        body = response.get("body") or {}
        out: list[MacroExpansion] = []
        for item in body.get("expansions") or []:
            call_site = _parse_location(
                item.get("callSite", item.get("call_site"))
            ) or Location(path=path, line=int(line))
            exp_loc = _parse_location(
                item.get("expandedLocation", item.get("expanded_location"))
            )
            ticks_raw = item.get("ticks")
            ticks = int(ticks_raw) if isinstance(ticks_raw, int) else None
            out.append(
                MacroExpansion(
                    name=str(item.get("name", "")),
                    call_site=call_site,
                    expanded_code=str(
                        item.get("expandedCode", item.get("expanded_code", ""))
                    ),
                    expanded_location=exp_loc,
                    depth=int(item.get("depth", 0) or 0),
                    ticks=ticks,
                    _goto_fn=(
                        (lambda t=ticks: self.goto_ticks(t))
                        if ticks is not None
                        else None
                    ),
                )
            )
        return out

    def generated_code(self, path: str, line: int) -> GeneratedCodeView:
        """Inspect generated code / sourcemap mappings for *path*:*line*."""
        response = self._connection.send_request(
            "ct/py-generated-code",
            {"tracePath": self._path, "path": path, "line": int(line)},
        )
        if not response.get("success"):
            _raise_if_refusal(
                response, default_message=f"generated_code({path!r}, {line}) refused"
            )
            raise TraceError(
                response.get(
                    "message", f"generated_code({path!r}, {line}) failed"
                )
            )
        body = response.get("body") or {}
        src_loc = _parse_location(
            body.get("sourceLocation", body.get("source_location"))
        ) or Location(path=path, line=int(line))
        ticks_raw = body.get("ticks")
        ticks = int(ticks_raw) if isinstance(ticks_raw, int) else None
        return GeneratedCodeView(
            source_location=src_loc,
            generated_path=str(
                body.get("generatedPath", body.get("generated_path", ""))
            ),
            generated_line=int(
                body.get("generatedLine", body.get("generated_line", 0)) or 0
            ),
            generated_text=str(
                body.get("generatedText", body.get("generated_text", ""))
            ),
            language=str(body.get("language", self._language)),
            mappings=list(body.get("mappings") or []),
            ticks=ticks,
            _goto_fn=(
                (lambda t=ticks: self.goto_ticks(t))
                if ticks is not None
                else None
            ),
        )

    def branch_coverage(
        self, path: str, func: Optional[str] = None
    ) -> BranchCoverage:
        """Inspect recorded branch coverage for *path* (optionally scoped to *func*)."""
        args: dict[str, Any] = {"tracePath": self._path, "path": path}
        if func is not None:
            args["function"] = func
        response = self._connection.send_request(
            "ct/py-branch-coverage", args
        )
        if not response.get("success"):
            _raise_if_refusal(
                response, default_message=f"branch_coverage({path!r}) refused"
            )
            raise TraceError(
                response.get("message", f"branch_coverage({path!r}) failed")
            )
        body = response.get("body") or {}
        branches = [
            BranchRecord(
                line=int(b.get("line", 0) or 0),
                branch_id=str(b.get("branchId", b.get("branch_id", ""))),
                taken_count=int(
                    b.get("takenCount", b.get("taken_count", 0)) or 0
                ),
                not_taken_count=int(
                    b.get("notTakenCount", b.get("not_taken_count", 0)) or 0
                ),
                condition=str(b.get("condition", "")),
            )
            for b in (body.get("branches") or [])
        ]
        total_b = int(
            body.get("totalBranches", body.get("total_branches", len(branches)))
            or 0
        )
        covered_b = int(
            body.get(
                "coveredBranches",
                body.get(
                    "covered_branches",
                    sum(1 for b in branches if b.taken_count > 0),
                ),
            )
            or 0
        )
        missed = [
            int(ln)
            for ln in (
                body.get("missedLines", body.get("missed_lines"))
                if body.get("missedLines") is not None
                or body.get("missed_lines") is not None
                else [b.line for b in branches if b.taken_count == 0]
            )
        ]
        return BranchCoverage(
            path=str(body.get("path", path)),
            function=body.get("function", func),
            total_branches=total_b,
            covered_branches=covered_b,
            missed_lines=missed,
            branches=branches,
        )

    # --- Lifecycle ---

    def digest(
        self,
        question: Optional[str] = None,
        focus: Optional[str] = None,
        budget_tokens: int = 1500,
        fmt: str = "text",
    ):
        """Summarise this recording within *budget_tokens*.

        Returns a :class:`codetracer.digest.Digest`: ``.text`` to read,
        ``.to_json()`` to parse.  *question* ranks the sections and may
        name a focus; *focus* is ``function:<name>``, ``line:<path>:<line>``
        or ``variable:<name>``.  Raises ``ValueError`` for a budget outside
        200..8000 or a malformed focus.
        """
        from codetracer.digest import digest as _digest
        return _digest(self, question=question, focus=focus,
                       budget_tokens=budget_tokens, fmt=fmt)

    def failure_path(
        self,
        symptom: Optional[dict] = None,
        max_hops: int = 12,
        budget_tokens: int = 1500,
    ):
        """Trace a symptom back to its cause.

        *symptom* is ``{"kind": "error", "index": 0}`` (the default),
        ``{"kind": "value", "path": ..., "line": ..., "variable": ..., "hit": 1}``
        or ``{"kind": "output", "text": ...}``.  Returns a
        :class:`codetracer.failure_path.FailurePath` with ``.hops``,
        ``.root_candidates``, ``.text`` and ``.to_json()``.  Raises
        ``ValueError`` when the symptom cannot be resolved.
        """
        from codetracer.failure_path import failure_path as _failure_path
        return _failure_path(self, symptom=symptom, max_hops=max_hops,
                             budget_tokens=budget_tokens)

    def close(self) -> None:
        """Release resources associated with this trace.

        Sends ``ct/close-trace`` to the daemon and closes the socket.
        """
        try:
            self._connection.send_request(
                "ct/close-trace", {"tracePath": self._path}
            )
        except Exception:
            pass
        self._connection.close()

    def __enter__(self) -> "Trace":
        """Enter the context manager; returns *self*.

        Enables the ``with open_trace(...) as t:`` idiom.
        """
        return self

    def __exit__(self, *args: object) -> None:
        """Exit the context manager; closes the trace via :meth:`close`."""
        self.close()
