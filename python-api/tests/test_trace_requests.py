"""What :class:`codetracer.trace.Trace` asks the daemon, and what it makes of the answer.

Each ``Trace`` method is one request over the daemon connection: a ``ct/py-*``
command (``ct/open-trace``, ``ct/close-trace``) that names the trace
(``tracePath``) and carries the method's arguments under their wire names.
These tests pin, method group by method group:

* the REQUEST: the command, the argument names and values, the defaults the
  signatures and docstrings state (``locals`` depth 3, ``value_origin``
  ``max_hops`` 16, ``memory_diff`` ``max_diffs`` 16, ``terminal_output``
  ``end_line=-1`` for all lines, ...), and that an optional argument the
  caller did not give is left out rather than sent as ``null``;
* how the ANSWER becomes the return value, including what a field the daemon
  leaves out reads as: the value types' own defaults (a value-trace step
  with no ``loopId`` is "not in a loop"), ``-1`` for "no divergent snapshot"
  in a memory diff, one agreeing pair of snapshots at ``geid`` for a
  record-vs-replay diff, and line 0 for a stop in code without source;
* the ERRORS: a ``success: false`` answer raises ``TraceError`` carrying the
  daemon's message (``NavigationError`` for navigation, ``ExpressionError``
  for ``evaluate``); ``open_trace`` raises ``TraceNotFoundError`` for a
  trace the daemon cannot find or read, and closes its connection either
  way; a refused watchpoint carries the closed-set ``refusal`` and
  ``refusal_code`` (``docs/book/src/reference/watchpoints.md``); the end of
  the trace is ``StopIteration``, raised after the trace moved to the last
  stop (a DB recording's last source step is reached that way).

How the answers to call-trace, event, locals and stack requests are parsed
into ``Call``/``Event``/``Variable``/``Frame`` is tested in
``test_trace_answers.py``; ``run_tracepoints``' limit in
``test_run_tracepoints_limit.py``.

WHY A FAKE CONNECTION: the properties under test are the request a method
writes and what it does with a given answer, which need neither a daemon nor
a recording; the daemon's handling of these requests is covered by the
backend-manager's tests. ``FakeDaemon`` records each request and answers it
from a per-command table (an empty ``success: true`` answer otherwise), as
the daemon's responses do. ``open_trace`` builds its own connection, so its
tests replace ``codetracer.trace.DaemonConnection`` with a fake that, like
the real one, sends nothing before ``connect()``. No test opens a socket.
``Trace.digest`` and ``Trace.failure_path`` are run through the real
builders over such a fake daemon, to see the defaults
``docs/book/src/reference/mcp-tools.md`` documents for them
(``budget_tokens=1500``, ``max_hops=12``) in what they return.
"""

from __future__ import annotations

from pathlib import Path

import pytest

import codetracer.trace as trace_module
from codetracer.exceptions import (
    ExpressionError,
    NavigationError,
    TraceError,
    TraceNotFoundError,
)
from codetracer.trace import Trace, open_trace
from codetracer.types import (
    FlowStep,
    Frame,
    Location,
    Loop,
    MemoryDiffResult,
    MemoryPageDiff,
    Process,
    ValueTrace,
)

TRACE = "/rec/app.ct"


def ok(body: dict | None = None) -> dict:
    """A successful answer, as the daemon sends it (``body`` left out if None)."""
    answer: dict = {"type": "response", "success": True}
    if body is not None:
        answer["body"] = body
    return answer


def refused(message: str, **extra: object) -> dict:
    """A refusal, as the daemon sends it: ``success: false`` and the reason."""
    return {"type": "response", "success": False, "message": message, **extra}


class FakeDaemon:
    """Stands in for :class:`codetracer.connection.DaemonConnection`.

    Records each request; answers a command from ``answers``, else with
    ``default`` (an empty successful answer). Like the real connection, it
    refuses to send before ``connect()`` when it starts unconnected.
    """

    def __init__(self, answers: dict | None = None, default: dict | None = None,
                 connected: bool = True) -> None:
        self.answers = dict(answers or {})
        self.default = default if default is not None else ok({})
        self.connected = connected
        self.closed = False
        self.sent: list[tuple[str, dict]] = []

    def connect(self) -> None:
        self.connected = True

    def send_request(self, command: str, arguments: dict | None = None) -> dict:
        if not self.connected:
            raise TraceError("Not connected to daemon")
        self.sent.append((command, arguments))
        return self.answers.get(command, self.default)

    def close(self) -> None:
        self.closed = True


def trace_with(answers: dict | None = None, **kwargs) -> tuple[Trace, FakeDaemon]:
    daemon = FakeDaemon(answers)
    return Trace(TRACE, daemon, **kwargs), daemon  # type: ignore[arg-type]


# ---------------------------------------------------------------------------
# open_trace
# ---------------------------------------------------------------------------


class ConnectionFactory:
    """Replaces ``DaemonConnection`` in ``codetracer.trace``.

    Each connection ``open_trace`` makes is an unconnected ``FakeDaemon`` that
    answers ``ct/open-trace`` with ``open_answer`` and remembers the options
    it was made with.
    """

    def __init__(self, open_answer: dict) -> None:
        self.open_answer = open_answer
        self.made: list[FakeDaemon] = []

    def __call__(self, socket_path=None, host_source_reads=False, socket_fd=None):
        connection = FakeDaemon({"ct/open-trace": self.open_answer}, connected=False)
        connection.options = {"socket_path": socket_path,
                              "host_source_reads": host_source_reads,
                              "socket_fd": socket_fd}
        self.made.append(connection)
        return connection


@pytest.fixture
def daemon_answering_open(monkeypatch):
    def install(answer: dict) -> ConnectionFactory:
        factory = ConnectionFactory(answer)
        monkeypatch.setattr(trace_module, "DaemonConnection", factory)
        return factory
    return install


OPENED = {
    "language": "python",
    "sourceFiles": ["/w/app.py", "/w/stats.py"],
    "totalEvents": 113,
    "initialLocation": {"path": "/w/app.py", "line": 1, "column": 4, "ticks": 6},
    "backendId": 2,
}


def test_open_trace_connects_asks_for_the_trace_and_returns_it_as_answered(
        daemon_answering_open):
    factory = daemon_answering_open(ok(OPENED))
    trace = open_trace("/no/such/dir/app.ct")
    (connection,) = factory.made
    # Host source reads are off by default (open_trace's docstring).
    assert connection.options == {"socket_path": None, "host_source_reads": False,
                                  "socket_fd": None}
    assert connection.sent == [("ct/open-trace", {"tracePath": "/no/such/dir/app.ct"})]
    assert (trace.language, trace.source_files, trace.total_events) == (
        "python", ["/w/app.py", "/w/stats.py"], 113)
    assert (trace.location, trace.ticks) == (Location("/w/app.py", 1, 4), 6)
    # The trace talks to the daemon over that same connection.
    trace.close()
    assert connection.sent[-1] == ("ct/close-trace", {"tracePath": "/no/such/dir/app.ct"})
    assert connection.closed


def test_open_trace_hands_its_socket_options_to_the_connection(daemon_answering_open):
    factory = daemon_answering_open(ok(OPENED))
    open_trace("/no/such/dir/app.ct", daemon_socket="/run/ct/daemon.sock",
               host_source_reads=True)
    open_trace("/no/such/dir/app.ct", daemon_fd=7)
    assert [c.options for c in factory.made] == [
        {"socket_path": "/run/ct/daemon.sock", "host_source_reads": True, "socket_fd": None},
        {"socket_path": None, "host_source_reads": False, "socket_fd": 7},
    ]


def test_an_existing_trace_path_is_sent_resolved_and_a_missing_one_as_given(
        daemon_answering_open, tmp_path):
    factory = daemon_answering_open(ok(OPENED))
    (tmp_path / "app.ct").mkdir()
    (tmp_path / "sub").mkdir()
    existing = tmp_path / "sub" / ".." / "app.ct"
    # The daemon may resolve a path that does not exist here itself.
    missing = str(tmp_path / "gone" / ".." / "other.ct")
    open_trace(existing)
    open_trace(missing)
    sent = [c.sent[0][1]["tracePath"] for c in factory.made]
    assert sent == [str((tmp_path / "app.ct").resolve()), missing]


@pytest.mark.parametrize("answer", [ok({}), ok()], ids=["empty-body", "no-body"])
def test_an_open_answer_without_details_gives_the_constructors_defaults(
        daemon_answering_open, answer):
    daemon_answering_open(answer)
    trace = open_trace("/no/such/dir/app.ct")
    assert (trace.language, trace.source_files, trace.total_events) == ("", [], 0)
    assert (trace.location, trace.ticks) == (Location("", 0, 0), 0)


@pytest.mark.parametrize("message", [
    "Trace not found: /no/such/dir/app.ct",
    "trace directory NOT FOUND",
    "Cannot read trace metadata: permission denied",
    "cannot read /no/such/dir/app.ct/trace.json",
])
def test_a_trace_the_daemon_cannot_find_or_read_raises_trace_not_found(
        daemon_answering_open, message):
    factory = daemon_answering_open(refused(message))
    with pytest.raises(TraceNotFoundError) as info:
        open_trace("/no/such/dir/app.ct")
    assert str(info.value) == message
    assert factory.made[0].closed


def test_any_other_refused_open_raises_trace_error_and_closes_the_connection(
        daemon_answering_open):
    factory = daemon_answering_open(refused("the replay server exited during startup"))
    with pytest.raises(TraceError) as info:
        open_trace("/no/such/dir/app.ct")
    assert type(info.value) is TraceError
    assert str(info.value) == "the replay server exited during startup"
    assert factory.made[0].closed


# ---------------------------------------------------------------------------
# The starting position and the properties
# ---------------------------------------------------------------------------


def test_a_trace_starts_where_the_open_answer_put_it():
    trace, _ = trace_with(language="nim", source_files=["/w/main.nim"], total_events=113,
                          initial_location={"path": "/w/main.nim", "line": 12, "column": 3,
                                            "ticks": 77})
    assert (trace.language, trace.source_files, trace.total_events) == (
        "nim", ["/w/main.nim"], 113)
    assert trace.location == trace.current_location() == Location("/w/main.nim", 12, 3)
    assert trace.ticks == 77


def test_a_trace_without_a_starting_point_starts_nowhere():
    trace, _ = trace_with()
    assert (trace.language, trace.source_files, trace.total_events) == ("", [], 0)
    assert (trace.location, trace.ticks) == (Location("", 0, 0), 0)
    # A starting point that leaves fields out: an unknown line, column and moment.
    trace, _ = trace_with(initial_location={"path": "/w/main.nim"})
    assert (trace.location, trace.ticks) == (Location("/w/main.nim", 0, 0), 0)


# ---------------------------------------------------------------------------
# Requests and refusals of every method
# ---------------------------------------------------------------------------

#: What the caller does, and the command and arguments (besides ``tracePath``)
#: the daemon receives.
REQUESTS = [
    pytest.param(lambda t: t.locals(), "ct/py-locals", {"depth": 3, "countBudget": 3000},
                 id="locals"),
    pytest.param(lambda t: t.locals(depth=1, count_budget=200), "ct/py-locals",
                 {"depth": 1, "countBudget": 200}, id="locals-given"),
    pytest.param(lambda t: t.evaluate("x + y"), "ct/py-evaluate", {"expression": "x + y"},
                 id="evaluate"),
    pytest.param(lambda t: t.value_origin("total"), "ct/py-origin-chain",
                 {"variableName": "total", "maxHops": 16, "lazy": False}, id="value_origin"),
    pytest.param(lambda t: t.value_origin("total", step=12, frame=3, max_hops=4, lazy=True,
                                          continuation_token="cursor-1"),
                 "ct/py-origin-chain",
                 {"variableName": "total", "maxHops": 4, "lazy": True, "stepId": 12,
                  "frameId": 3, "continuationToken": "cursor-1"}, id="value_origin-given"),
    pytest.param(lambda t: t.stack_trace(), "ct/py-stack-trace", {}, id="stack_trace"),
    pytest.param(lambda t: t.backtrace(), "ct/py-stack-trace", {}, id="backtrace"),
    pytest.param(lambda t: t.processes(), "ct/py-processes", {}, id="processes"),
    pytest.param(lambda t: t.select_process(2), "ct/py-select-process", {"processId": 2},
                 id="select_process"),
    pytest.param(lambda t: t.add_breakpoint("/w/app.py", 14), "ct/py-add-breakpoint",
                 {"path": "/w/app.py", "line": 14}, id="add_breakpoint"),
    pytest.param(lambda t: t.remove_breakpoint(3), "ct/py-remove-breakpoint",
                 {"breakpointId": 3}, id="remove_breakpoint"),
    pytest.param(lambda t: t.add_watchpoint("counter"), "ct/py-add-watchpoint",
                 {"expression": "counter"}, id="add_watchpoint"),
    pytest.param(lambda t: t.remove_watchpoint(4), "ct/py-remove-watchpoint",
                 {"watchpointId": 4}, id="remove_watchpoint"),
    pytest.param(lambda t: t.add_tracepoint("/w/app.py", 9, "log(x)"), "ct/py-add-tracepoint",
                 {"path": "/w/app.py", "line": 9, "expression": "log(x)"}, id="add_tracepoint"),
    pytest.param(lambda t: t.remove_tracepoint(5), "ct/py-remove-tracepoint",
                 {"tracepointId": 5}, id="remove_tracepoint"),
    pytest.param(lambda t: t.value_trace("/w/app.py", 9), "ct/py-flow",
                 {"path": "/w/app.py", "line": 9, "mode": "call"}, id="value_trace"),
    pytest.param(lambda t: t.value_trace("/w/app.py", 9, mode="line"), "ct/py-flow",
                 {"path": "/w/app.py", "line": 9, "mode": "line"}, id="value_trace-line"),
    pytest.param(lambda t: t.calltrace(), "ct/py-calltrace",
                 {"start": 0, "count": 50, "depth": 10}, id="calltrace"),
    pytest.param(lambda t: t.calltrace(start=5, count=2, depth=1), "ct/py-calltrace",
                 {"start": 5, "count": 2, "depth": 1}, id="calltrace-given"),
    pytest.param(lambda t: t.calls(), "ct/py-calltrace",
                 {"start": 0, "count": 50, "depth": 10}, id="calls"),
    pytest.param(lambda t: t.search_calltrace("mean"), "ct/py-search-calltrace",
                 {"query": "mean", "limit": 100}, id="search_calltrace"),
    pytest.param(lambda t: t.search_calltrace("mean", limit=3), "ct/py-search-calltrace",
                 {"query": "mean", "limit": 3}, id="search_calltrace-given"),
    pytest.param(lambda t: t.calls("mean"), "ct/py-search-calltrace",
                 {"query": "mean", "limit": 100}, id="calls-named"),
    pytest.param(lambda t: t.events(), "ct/py-events", {"start": 0, "count": 100},
                 id="events"),
    pytest.param(lambda t: t.events(start=10, count=5, type_filter="stderr", search="Error"),
                 "ct/py-events",
                 {"start": 10, "count": 5, "typeFilter": "stderr", "search": "Error"},
                 id="events-given"),
    pytest.param(lambda t: t.terminal_output(), "ct/py-terminal",
                 {"startLine": 0, "endLine": -1}, id="terminal_output"),
    pytest.param(lambda t: t.terminal_output(2, 4), "ct/py-terminal",
                 {"startLine": 2, "endLine": 4}, id="terminal_output-given"),
    pytest.param(lambda t: t.read_source("/w/app.py"), "ct/py-read-source",
                 {"path": "/w/app.py"}, id="read_source"),
    pytest.param(lambda t: t.memory_diff(7, 42), "ct/py-memory-diff",
                 {"eventA": 7, "eventB": 42, "maxDiffs": 16}, id="memory_diff"),
    pytest.param(lambda t: t.memory_diff(7, 42, max_diffs=2), "ct/py-memory-diff",
                 {"eventA": 7, "eventB": 42, "maxDiffs": 2}, id="memory_diff-given"),
    pytest.param(lambda t: t.close(), "ct/close-trace", {}, id="close"),
]


@pytest.mark.parametrize("call, command, arguments", REQUESTS)
def test_each_method_sends_its_command_and_arguments(call, command, arguments):
    trace, daemon = trace_with()
    call(trace)
    assert daemon.sent == [(command, {"tracePath": TRACE, **arguments})]


def test_record_vs_replay_names_the_recording_and_the_replays_snapshot_file():
    # This request names the recording as ``recordTrace``, not ``tracePath``.
    trace, daemon = trace_with()
    trace.memory_diff_record_vs_replay(Path("/snapshots/replay-42.bin"), 42)
    trace.memory_diff_record_vs_replay("/snapshots/replay-42.bin", 42, max_diffs=4)
    command = "ct/py-memory-diff-record-vs-replay"
    request = {"recordTrace": TRACE, "replaySnapshot": "/snapshots/replay-42.bin", "geid": 42}
    assert daemon.sent == [(command, {**request, "maxDiffs": 16}),
                           (command, {**request, "maxDiffs": 4})]


#: What the caller does, and what a refusal of its request raises.
REFUSABLE = [
    pytest.param(lambda t: t.step_over(), NavigationError, id="step_over"),
    pytest.param(lambda t: t.goto_ticks(5), NavigationError, id="goto_ticks"),
    pytest.param(lambda t: t.goto_geid(5), NavigationError, id="goto_geid"),
    pytest.param(lambda t: t.evaluate("x"), ExpressionError, id="evaluate"),
    pytest.param(lambda t: t.locals(), TraceError, id="locals"),
    pytest.param(lambda t: t.value_origin("total"), TraceError, id="value_origin"),
    pytest.param(lambda t: t.stack_trace(), TraceError, id="stack_trace"),
    pytest.param(lambda t: t.current_frame(), TraceError, id="current_frame"),
    pytest.param(lambda t: t.processes(), TraceError, id="processes"),
    pytest.param(lambda t: t.select_process(2), TraceError, id="select_process"),
    pytest.param(lambda t: t.add_breakpoint("/w/app.py", 14), TraceError, id="add_breakpoint"),
    pytest.param(lambda t: t.remove_breakpoint(3), TraceError, id="remove_breakpoint"),
    pytest.param(lambda t: t.add_watchpoint("counter"), TraceError, id="add_watchpoint"),
    pytest.param(lambda t: t.remove_watchpoint(4), TraceError, id="remove_watchpoint"),
    pytest.param(lambda t: t.add_tracepoint("/w/app.py", 9, "log(x)"), TraceError,
                 id="add_tracepoint"),
    pytest.param(lambda t: t.remove_tracepoint(5), TraceError, id="remove_tracepoint"),
    pytest.param(lambda t: t.value_trace("/w/app.py", 9), TraceError, id="value_trace"),
    pytest.param(lambda t: t.calltrace(), TraceError, id="calltrace"),
    pytest.param(lambda t: t.search_calltrace("mean"), TraceError, id="search_calltrace"),
    pytest.param(lambda t: t.events(), TraceError, id="events"),
    pytest.param(lambda t: t.terminal_output(), TraceError, id="terminal_output"),
    pytest.param(lambda t: t.read_source("/w/app.py"), TraceError, id="read_source"),
    pytest.param(lambda t: t.memory_diff(7, 42), TraceError, id="memory_diff"),
    pytest.param(lambda t: t.memory_diff_record_vs_replay("/snapshots/replay-42.bin", 42),
                 TraceError, id="memory_diff_record_vs_replay"),
]


@pytest.mark.parametrize("call, error", REFUSABLE)
def test_a_refused_request_raises_with_the_daemons_reason(call, error):
    reason = "ct/py request failed: no replay is loaded for /rec/app.ct"
    daemon = FakeDaemon(default=refused(reason))
    trace = Trace(TRACE, daemon)  # type: ignore[arg-type]
    with pytest.raises(error) as info:
        call(trace)
    assert str(info.value) == reason


# ---------------------------------------------------------------------------
# Navigation
# ---------------------------------------------------------------------------

#: What the caller does, and the arguments (besides ``tracePath``) of its
#: ``ct/py-navigate`` request.
NAVIGATIONS = [
    pytest.param(lambda t: t.step_over(), {"method": "step_over"}, id="step_over"),
    pytest.param(lambda t: t.step_in(), {"method": "step_in"}, id="step_in"),
    pytest.param(lambda t: t.step_out(), {"method": "step_out"}, id="step_out"),
    pytest.param(lambda t: t.step_back(), {"method": "step_back"}, id="step_back"),
    pytest.param(lambda t: t.reverse_step_in(), {"method": "reverse_step_in"},
                 id="reverse_step_in"),
    pytest.param(lambda t: t.reverse_step_out(), {"method": "reverse_step_out"},
                 id="reverse_step_out"),
    pytest.param(lambda t: t.continue_forward(), {"method": "continue_forward"},
                 id="continue_forward"),
    pytest.param(lambda t: t.continue_reverse(), {"method": "continue_reverse"},
                 id="continue_reverse"),
    pytest.param(lambda t: t.goto_ticks(1180), {"method": "goto_ticks", "ticks": 1180},
                 id="goto_ticks"),
    # geid 1 is the first event: a positive integer, so it is sent.
    pytest.param(lambda t: t.goto_geid(1), {"method": "goto_geid", "geid": 1}, id="goto_geid"),
]


@pytest.mark.parametrize("call, arguments", NAVIGATIONS)
def test_a_navigation_moves_the_trace_to_where_the_daemon_stopped(call, arguments):
    stop = {"path": "/w/app.py", "line": 14, "column": 5, "ticks": 1180}
    trace, daemon = trace_with({"ct/py-navigate": ok(stop)})
    new = call(trace)
    assert daemon.sent == [("ct/py-navigate", {"tracePath": TRACE, **arguments})]
    assert new == trace.location == trace.current_location() == Location("/w/app.py", 14, 5)
    assert trace.ticks == 1180


def test_a_stop_in_code_without_source_reads_as_line_zero():
    # goto_ticks' docstring: the point can be in code without source
    # (``location.line == 0``); the daemon then sends no line, column or ticks.
    trace, daemon = trace_with(initial_location={"path": "/w/app.py", "line": 7, "column": 2,
                                                 "ticks": 40})
    daemon.answers["ct/py-navigate"] = ok({"path": "/usr/lib/libc.so.6"})
    assert trace.goto_ticks(40) == Location("/usr/lib/libc.so.6", 0, 0)
    assert trace.ticks == 0


def test_the_end_of_the_trace_raises_stop_iteration_after_moving_to_the_last_stop():
    last = {"path": "/w/app.py", "line": 30, "column": 1, "ticks": 2048, "endOfTrace": True}
    trace, _ = trace_with({"ct/py-navigate": ok(last)})
    with pytest.raises(StopIteration):
        trace.step_over()
    # The last stop is where the trace now is: read it after the StopIteration.
    assert (trace.location, trace.ticks) == (Location("/w/app.py", 30, 1), 2048)


def test_a_refused_navigation_names_the_reason_and_leaves_the_position():
    reason = "E0C: the replay of this recording does not execute backward"
    trace, _ = trace_with({"ct/py-navigate": refused(reason)},
                          initial_location={"path": "/w/app.py", "line": 7, "ticks": 40})
    with pytest.raises(NavigationError) as info:
        trace.step_back()
    assert str(info.value) == reason
    assert (trace.location, trace.ticks) == (Location("/w/app.py", 7, 0), 40)


@pytest.mark.parametrize("geid", [0, -3, True, 1.5, "7", None])
def test_goto_geid_refuses_what_is_not_a_positive_integer_without_asking(geid):
    trace, daemon = trace_with()
    with pytest.raises(ValueError, match="positive integer"):
        trace.goto_geid(geid)
    assert daemon.sent == []


# ---------------------------------------------------------------------------
# Inspection
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("call, command, field", [
    pytest.param(lambda t: t.evaluate("x + y"), "ct/py-evaluate", "result", id="evaluate"),
    pytest.param(lambda t: t.terminal_output(), "ct/py-terminal", "output",
                 id="terminal_output"),
    pytest.param(lambda t: t.read_source("/w/app.py"), "ct/py-read-source", "content",
                 id="read_source"),
])
def test_a_text_answer_is_returned_as_sent_and_a_missing_one_is_empty(call, command, field):
    trace, _ = trace_with({command: ok({field: "total: -3\n"})})
    assert call(trace) == "total: -3\n"
    trace, _ = trace_with({command: ok({})})
    assert call(trace) == ""


def test_the_current_frame_is_the_innermost_one_and_backtrace_is_the_whole_stack():
    frames = [{"name": "mean", "location": {"path": "/w/stats.py", "line": 14}},
              {"name": "main", "location": {"path": "/w/app.py", "line": 30}}]
    trace, _ = trace_with({"ct/py-stack-trace": ok({"frames": frames})})
    assert trace.current_frame() == Frame("mean", Location("/w/stats.py", 14))
    assert trace.backtrace() == trace.stack_trace() == [
        Frame("mean", Location("/w/stats.py", 14)), Frame("main", Location("/w/app.py", 30))]


def test_with_no_stack_the_current_frame_is_an_unnamed_frame_at_the_current_location():
    trace, _ = trace_with({"ct/py-stack-trace": ok({"frames": []})},
                          initial_location={"path": "/w/app.py", "line": 7})
    assert trace.current_frame() == Frame("", Location("/w/app.py", 7, 0))


def test_value_origin_returns_the_chain_the_daemon_answered():
    # The daemon returns the OriginChain JSON verbatim (camelCase).
    chain = {
        "queryVariable": "total", "queryStepId": 40,
        "hops": [{"kind": "literal", "targetExpr": "total", "sourceExpr": "0",
                  "location": {"path": "/w/app.py", "line": 3}, "stepId": 2}],
        "terminator": {"kind": "literal", "expression": "0"},
    }
    trace, _ = trace_with({"ct/py-origin-chain": ok(chain)})
    origin = trace.value_origin("total")
    assert (origin.query_variable, origin.query_step_id) == ("total", 40)
    assert [(h.location.line, h.step_id) for h in origin.hops] == [(3, 2)]
    assert origin.terminator.terminator_expr == "0"


def test_processes_are_read_from_the_answer():
    listed = [{"id": 1, "name": "main", "command": "python app.py"}, {"id": 2}]
    trace, _ = trace_with({"ct/py-processes": ok({"processes": listed})})
    assert trace.processes() == [Process(1, "main", "python app.py"), Process(2, "", "")]


# ---------------------------------------------------------------------------
# Breakpoints, watchpoints and tracepoints
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("call, command, field", [
    pytest.param(lambda t: t.add_breakpoint("/w/app.py", 14), "ct/py-add-breakpoint",
                 "breakpointId", id="breakpoint"),
    pytest.param(lambda t: t.add_watchpoint("counter"), "ct/py-add-watchpoint",
                 "watchpointId", id="watchpoint"),
    pytest.param(lambda t: t.add_tracepoint("/w/app.py", 9, "log(x)"), "ct/py-add-tracepoint",
                 "tracepointId", id="tracepoint"),
])
def test_an_added_point_returns_the_id_the_daemon_assigned(call, command, field):
    trace, _ = trace_with({command: ok({field: 7})})
    assert call(trace) == 7
    # An answer naming no id gives 0, which no point has (ids are positive).
    trace, _ = trace_with({command: ok({})})
    assert call(trace) == 0


def test_a_refused_watchpoint_carries_the_closed_set_reason():
    # docs/book/src/reference/watchpoints.md, "Refusals": the code and token
    # ride beside the message, as ``err.refusal_code`` and ``err.refusal``.
    message = "obj.field is not a plain variable name"
    answer = refused(message, body={"refusal": "expressionNotAWatchableVariable",
                                    "refusalCode": 6202})
    trace, _ = trace_with({"ct/py-add-watchpoint": answer})
    with pytest.raises(TraceError) as info:
        trace.add_watchpoint("obj.field")
    assert str(info.value) == message
    assert (info.value.refusal, info.value.refusal_code) == (
        "expressionNotAWatchableVariable", 6202)


@pytest.mark.parametrize("answer", [
    pytest.param(refused("the daemon lost the replay"), id="no-body"),
    pytest.param(refused("the daemon lost the replay", body=None), id="null-body"),
])
def test_a_watchpoint_refused_without_a_closed_set_reason_has_none(answer):
    trace, _ = trace_with({"ct/py-add-watchpoint": answer})
    with pytest.raises(TraceError, match="the daemon lost the replay") as info:
        trace.add_watchpoint("counter")
    assert (info.value.refusal, info.value.refusal_code) == (None, None)


def test_a_limit_of_zero_is_a_limit_and_not_every_hit():
    # limit is "a non-negative int or None"; stop_after is its older
    # spelling, where only -1 means every hit.
    trace, daemon = trace_with()
    trace.run_tracepoints(limit=0)
    trace.run_tracepoints(stop_after=0)
    assert [arguments["limit"] for _, arguments in daemon.sent] == [0, 0]


def test_the_sweeps_hits_are_returned_as_the_daemon_sent_them():
    hits = [{"tracepointId": 1, "path": "/w/app.py", "line": 9, "ticks": 120, "iteration": 0,
             "values": [{"name": "x", "value": "3"}]}]
    trace, _ = trace_with({"ct/py-run-tracepoints": ok({"results": hits})})
    assert trace.run_tracepoints(limit=10) == hits


# ---------------------------------------------------------------------------
# Value trace, call trace and the not-yet-implemented queries
# ---------------------------------------------------------------------------

FLOW = {
    "steps": [{"line": 10, "ticks": 300, "loopId": 1, "iteration": 2,
               "beforeValues": {"i": "1"}, "afterValues": {"i": "2"}},
              {}],
    "loops": [{"id": 1, "startLine": 9, "endLine": 11, "iterationCount": 4}, {}],
}


def test_a_value_trace_is_read_step_by_step_and_loop_by_loop():
    trace, _ = trace_with({"ct/py-flow": ok(FLOW)})
    assert trace.value_trace("/w/app.py", 10) == ValueTrace(
        steps=[FlowStep(Location("/w/app.py", 10), ticks=300, loop_id=1, iteration=2,
                        before_values={"i": "1"}, after_values={"i": "2"}),
               # A step that says nothing: on the queried file, not in a loop
               # (loop_id 0), with no values.
               FlowStep(Location("/w/app.py", 0))],
        loops=[Loop(id=1, start_line=9, end_line=11, iteration_count=4), Loop()],
    )


def test_flow_is_the_deprecated_spelling_of_value_trace():
    trace, _ = trace_with({"ct/py-flow": ok(FLOW)})
    with pytest.warns(DeprecationWarning, match="value_trace") as warned:
        old = trace.flow("/w/app.py", 10, "line")
    assert old == trace.value_trace("/w/app.py", 10, "line")
    # The warning names the caller's line, so a script is shown where it
    # calls flow().
    assert warned.pop(DeprecationWarning).filename == __file__


def test_a_call_search_and_calls_return_the_matching_calls():
    # A call search answers raw calls, named in ``rawName``.
    trace, daemon = trace_with({
        "ct/py-calltrace": ok({"calls": [{"name": "main"}]}),
        "ct/py-search-calltrace": ok({"calls": [{"rawName": "mean", "depth": 5}]}),
    })
    assert [(c.function_name, c.depth) for c in trace.search_calltrace("mean")] == [("mean", 5)]
    assert [c.function_name for c in trace.calls("mean")] == ["mean"]
    assert [c.function_name for c in trace.calls()] == ["main"]


@pytest.mark.parametrize("call", [
    pytest.param(lambda t: t.loops(), id="loops"),
    pytest.param(lambda t: t.process_info(), id="process_info"),
])
def test_the_not_yet_implemented_queries_always_raise(call):
    trace, daemon = trace_with()
    with pytest.raises(NotImplementedError):
        call(trace)
    assert daemon.sent == []


# ---------------------------------------------------------------------------
# Memory diffs (MCR snapshots)
# ---------------------------------------------------------------------------

PAGE = {"pageIndex": 3, "pageVa": "0x7f0000003000", "regionBase": "0x7f0000000000",
        "regionProtect": 4, "hashRecorded": "0x1111", "hashReplayed": "0x2222"}


@pytest.mark.parametrize("call, command", [
    pytest.param(lambda t: t.memory_diff(10, 33), "ct/py-memory-diff", id="memory_diff"),
    pytest.param(lambda t: t.memory_diff_record_vs_replay("/snapshots/replay-33.bin", 33),
                 "ct/py-memory-diff-record-vs-replay", id="record_vs_replay"),
])
def test_a_memory_diff_reports_the_snapshots_as_the_daemon_resolved_them(call, command):
    body = {"eventA": 12, "eventB": 41, "snapshotsInRange": 5, "pagesCompared": 256,
            "differingPages": 20, "truncated": True, "firstDivergenceEventGeid": 18,
            "diffs": [PAGE, {}]}
    trace, _ = trace_with({command: ok(body)})
    assert call(trace) == MemoryDiffResult(
        event_a=12, event_b=41, snapshots_in_range=5, pages_compared=256, differing_pages=20,
        truncated=True, first_divergence_event_geid=18,
        diffs=[MemoryPageDiff(3, "0x7f0000003000", "0x7f0000000000", 4, "0x1111", "0x2222"),
               MemoryPageDiff(0, "0x0", "0x0", 0, "0x0", "0x0")],
    )


@pytest.mark.parametrize("body", [{}, {"diffs": None}], ids=["empty", "null-diffs"])
def test_a_memory_diff_answer_without_details_reports_nothing_found(body):
    trace, _ = trace_with({"ct/py-memory-diff": ok(body)})
    # The endpoints stay the ones asked for; -1 is "no divergent snapshot".
    assert trace.memory_diff(7, 42) == MemoryDiffResult(7, 42, 0, 0, 0, False, -1, [])


def test_record_vs_replay_without_details_is_one_agreeing_pair_at_the_geid():
    # Its docstring: one matched pair per call, both at ``geid``; agreeing
    # snapshots give differing_pages == 0 and first_divergence_event_geid == -1.
    trace, _ = trace_with({"ct/py-memory-diff-record-vs-replay": ok({})})
    assert trace.memory_diff_record_vs_replay("/snapshots/replay-42.bin", 42) == (
        MemoryDiffResult(42, 42, 2, 0, 0, False, -1, []))


# ---------------------------------------------------------------------------
# Digest and failure path (the real builders over a fake daemon)
# ---------------------------------------------------------------------------


def test_a_digest_defaults_to_the_documented_1500_token_budget():
    trace, _ = trace_with()
    digest = trace.digest()
    assert digest.budget == 1500
    assert digest.text.startswith("# Recording digest — budget 1500 tokens")


def test_the_digest_counts_the_recordings_calls_from_the_daemons_total():
    # A call-trace section holds at most the rows asked for; the answer's
    # ``totalCallsCount`` is how many calls the recording has.
    row = {"name": "main", "location": {"path": "/w/app.py", "line": 1}}
    trace, _ = trace_with({"ct/py-calltrace": ok({"calls": [row], "totalCallsCount": 40})},
                          language="python", source_files=["/w/app.py"])
    text = trace.digest().text
    assert "40 calls" in text and "1 calls" not in text


def test_a_failure_path_of_a_recording_without_an_error_signal_is_refused():
    # Trace.failure_path: "Raises ValueError when the symptom cannot be resolved."
    trace, _ = trace_with()
    with pytest.raises(ValueError, match="no error signal"):
        trace.failure_path()


def _recording_with_a_long_chain(hops: int) -> Trace:
    """A recording that printed ``total: -3`` at app.py:20 (``report(total)``),
    where ``total`` came through ``hops`` plain copies from a literal."""
    source = "\n".join([f"v{n} = v{n + 1}" for n in range(1, 20)] + ["report(total)"])
    chain = {
        "queryVariable": "total",
        "hops": [{"kind": "trivialCopy", "targetExpr": f"v{n}", "sourceExpr": f"v{n + 1}",
                  "location": {"path": "/w/app.py", "line": 19 - n}, "stepId": 100 - n}
                 for n in range(hops)],
        "terminator": {"kind": "literal", "expression": "-3"},
    }
    trace, _ = trace_with({
        "ct/py-events": ok({"events": [{"kind": 0, "content": "total: -3\n",
                                        "directLocationRRTicks": 50,
                                        "highLevelPath": "/w/app.py", "highLevelLine": 20}]}),
        "ct/py-navigate": ok({"path": "/w/app.py", "line": 20, "ticks": 50}),
        "ct/py-stack-trace": ok({"frames": [{"name": "main",
                                             "location": {"path": "/w/app.py", "line": 20}}]}),
        "ct/py-locals": ok({"variables": [{"name": "total", "value": "-3"}]}),
        "ct/py-read-source": ok({"content": source}),
        "ct/py-origin-chain": ok(chain),
    }, language="python", source_files=["/w/app.py"])
    return trace


def test_a_failure_path_keeps_the_documented_twelve_hops_within_1500_tokens():
    # The symptom, 14 copies and the literal's root: 16 hops, of which the
    # documented default ``max_hops=12`` keeps 12 and counts 4 as truncated.
    path = _recording_with_a_long_chain(14).failure_path(
        symptom={"kind": "output", "text": "total: -3"})
    assert (len(path.hops), path.truncated) == (12, 4)
    assert path.hops[0].kind == "symptom"
    assert path.budget == 1500


# ---------------------------------------------------------------------------
# Closing
# ---------------------------------------------------------------------------


def test_close_tells_the_daemon_and_closes_the_connection():
    trace, daemon = trace_with()
    trace.close()
    assert daemon.sent == [("ct/close-trace", {"tracePath": TRACE})]
    assert daemon.closed


def test_close_still_closes_the_connection_when_the_daemon_is_gone():
    class GoneDaemon(FakeDaemon):
        def send_request(self, command: str, arguments: dict | None = None) -> dict:
            raise TraceError("Connection closed while reading message header")

    daemon = GoneDaemon()
    Trace(TRACE, daemon).close()  # type: ignore[arg-type]
    assert daemon.closed


def test_a_with_block_hands_out_the_trace_and_closes_it_at_the_end():
    trace, daemon = trace_with()
    with trace as entered:
        assert entered is trace
        assert daemon.sent == []
    assert daemon.sent == [("ct/close-trace", {"tracePath": TRACE})]
    assert daemon.closed
