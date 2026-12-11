"""Collecting a recording digest's facts from a live trace.

``collect_facts`` (and ``digest``, which builds on it) only composes existing
``Trace`` queries: the call trace, the events, the terminal output, the stack
and locals at the first failure, and the focus the question names.  These
tests check what it gathers, and where ``goto_raise_point`` leaves the trace,
through the digest text an agent reads or the collected ``Facts``.

WHY A FAKE TRACE: collection from real recordings is tested end to end by
``src/backend-manager/tests/mcp_digest_test.rs``, which needs the recorders,
``rr`` and a replay server.  ``FakeTrace`` below implements just the public
``Trace`` surface the collectors call, returning the package's own types,
over a small recording written out step by step.  It models these facts of
real recordings ("Agent digest tools" in ``.agents/codebase-insights.txt``,
and the collectors' comments):

* a position is its ``ticks``: on a DB recording, the step index;
  ``goto_ticks`` refuses a step that is not a source line;
* ``step_over`` never descends into a call; onto the recording's last step it
  moves there AND raises ``StopIteration``, as at the end of the recording;
* ``stack_trace`` lists the frames innermost first, a caller's frame at its
  call site;
* a Python recording keeps no traceback or error event for an uncaught
  exception, only ``Raw`` return values carrying its message on every call
  the exception unwound;
* an rr (native) recording can carry a write's newlines as the two
  characters ``\\n``.
"""

from __future__ import annotations

from typing import NamedTuple, Optional

import pytest

from codetracer.digest import CallFact, collect_facts, digest, goto_raise_point
from codetracer.exceptions import NavigationError, TraceError
from codetracer.types import Call, Event, FlowStep, Frame, Location, ValueTrace, Variable


def _abs(path: str) -> str:
    return path if path.startswith("/") else "/w/" + path


class Step(NamedTuple):
    #: The stack, innermost first, as (function, path, line); ``None`` for a
    #: moment that is not a source step (no stack, and ``goto_ticks`` refuses it).
    frames: Optional[tuple]
    values: dict


#: The process after its last line ran: a moment with no frames left.
EXIT = Step((), {})
#: A moment that is not a source step.
NO_SOURCE = Step(None, {})


def outline(*entries) -> list[Step]:
    """Steps from an indented outline, one entry per step: ``"function
    file:line"`` indented two spaces per call depth, optionally paired with the
    step's locals.  Each step's stack is the calls open at that point."""
    steps: list[Step] = []
    open_frames: list[tuple] = []
    for entry in entries:
        if isinstance(entry, Step):
            steps.append(entry)
            continue
        spec, values = entry if isinstance(entry, tuple) else (entry, {})
        depth = (len(spec) - len(spec.lstrip())) // 2
        function, where = spec.split()
        path, line = where.rsplit(":", 1)
        del open_frames[depth:]
        open_frames.append((function, _abs(path), int(line)))
        steps.append(Step(tuple(reversed(open_frames)), {k: str(v) for k, v in values.items()}))
    return steps


def call(function: str, where: str, depth: int, ticks: int, returned: Optional[str] = None,
         /, raised: bool = False, **args: str) -> Call:
    """A call-trace row; ``raised`` makes the return value ``Raw``, as a
    recorder reports an exception unwinding through the call."""
    path, line = where.rsplit(":", 1)
    rv = None if returned is None else Variable("return", returned, "Raw" if raised else None)
    return Call(function, Location(_abs(path), int(line)),
                [Variable(k, v) for k, v in args.items()], rv, depth=depth, ticks=ticks)


def write(kind: str, text: str, ticks: int, where: Optional[str] = None) -> Event:
    """An event as ``Trace.events`` parses one: its text is both content and message."""
    loc = None
    if where:
        path, line = where.rsplit(":", 1)
        loc = Location(_abs(path), int(line))
    return Event(kind, text, loc, ticks=ticks, content=text)


class FakeTrace:
    """A small recording behind the public ``Trace`` surface."""

    def __init__(self, steps: list[Step], *, language: str = "python",
                 sources: Optional[dict] = None, calls=(), events=(), terminal: str = "",
                 total_events: int = 0, unsupported=()) -> None:
        self.language = language
        self._sources = dict(sources or {})  # path -> text, or None: no copy recorded
        self.source_files = list(self._sources)
        self.total_events = total_events
        self.ticks = 0  # a freshly opened trace is at the recording's start
        self._steps = list(steps)
        self._calls = list(calls)
        self._events = list(events)
        self._terminal = terminal
        self._unsupported = set(unsupported)  # queries this recording cannot answer
        self._breakpoints: dict[int, tuple] = {}

    def _check(self, query: str) -> None:
        if query in self._unsupported:
            raise TraceError(f"{query}() failed: not supported by this recording")

    def _depth(self, ticks: int) -> int:
        return len(self._steps[ticks].frames or ())

    @property
    def location(self) -> Location:
        frames = self._steps[self.ticks].frames
        return Location(frames[0][1], frames[0][2]) if frames else Location("", 0)

    def goto_ticks(self, ticks: int) -> Location:
        if not 0 <= ticks < len(self._steps) or self._steps[ticks].frames is None:
            raise NavigationError(f"no source step at ticks {ticks}")
        self.ticks = ticks
        return self.location

    def step_over(self) -> Location:
        depth = self._depth(self.ticks)
        later = [t for t in range(self.ticks + 1, len(self._steps)) if self._depth(t) <= depth]
        last = len(self._steps) - 1
        self.ticks = later[0] if later else last
        if self.ticks == last:
            raise StopIteration("Reached end of trace")
        return self.location

    def reverse_step_out(self) -> Location:
        depth = self._depth(self.ticks)
        earlier = [t for t in range(self.ticks - 1, -1, -1) if self._depth(t) < depth]
        if not earlier:
            raise StopIteration("Reached start of trace")
        self.ticks = earlier[0]
        return self.location

    def add_breakpoint(self, path: str, line: int) -> int:
        self._check("add_breakpoint")
        self._breakpoints[len(self._breakpoints) + 1] = (path, line)
        return len(self._breakpoints)

    def remove_breakpoint(self, bp: int) -> None:
        self._breakpoints.pop(bp, None)

    def _run_to_breakpoint(self, order, end: int) -> Location:
        for t in order:
            frames = self._steps[t].frames
            if frames and frames[0][1:] in self._breakpoints.values():
                self.ticks = t
                return self.location
        self.ticks = end
        raise StopIteration("Reached the end of the trace")

    def continue_reverse(self) -> Location:
        return self._run_to_breakpoint(range(self.ticks - 1, -1, -1), 0)

    def continue_forward(self) -> Location:
        return self._run_to_breakpoint(range(self.ticks + 1, len(self._steps)),
                                       len(self._steps) - 1)

    def stack_trace(self) -> list[Frame]:
        self._check("stack_trace")
        frames = self._steps[self.ticks].frames
        if frames is None:
            raise TraceError("stack_trace() failed: no stack at this moment")
        return [Frame(fn, Location(path, line)) for fn, path, line in frames]

    def locals(self, depth: int = 3, count_budget: int = 3000) -> list[Variable]:
        return [Variable(n, v) for n, v in self._steps[self.ticks].values.items()]

    def read_source(self, path: str) -> str:
        if self._sources.get(path) is None:
            raise TraceError(f"read_source() failed: no copy of {path}")
        return self._sources[path]

    def value_trace(self, path: str, line: int, mode: str = "call") -> ValueTrace:
        """Each time ``path:line`` ran: the locals before it, and after it
        when its frame ran another line."""
        self._check("value_trace")
        steps = []
        for t, s in enumerate(self._steps):
            if not s.frames or s.frames[0][1:] != (path, line):
                continue
            depth = len(s.frames)
            nxt = next((u for u in range(t + 1, len(self._steps)) if self._depth(u) <= depth), None)
            same = (nxt is not None and self._depth(nxt) == depth
                    and self._steps[nxt].frames[0][0] == s.frames[0][0])
            after = dict(self._steps[nxt].values) if same else {}
            steps.append(FlowStep(Location(path, line), ticks=t, before_values=dict(s.values),
                                  after_values=after))
        return ValueTrace(steps=steps)

    def calltrace(self, start: int = 0, count: int = 50, depth: int = 10) -> list[Call]:
        self._check("calltrace")
        return self._calls[start:start + count]

    def events(self, start: int = 0, count: int = 100, type_filter=None, search=None):
        self._check("events")
        return self._events[start:start + count]

    def terminal_output(self, start_line: int = 0, end_line: int = -1) -> str:
        self._check("terminal_output")
        return self._terminal


# ---------------------------------------------------------------------------
# The recording most tests read: the digest fixture's program, as a Python
# recorder records it.  `summarize` asks `mean` for the mean of an empty
# group, which divides by zero on main.py:11, uncaught.
# ---------------------------------------------------------------------------

MAIN_PY = '''from fmt import fmt_row


def count(values):
    return len(values)


def mean(values):
    total = sum(values)
    n = count(values)
    return total / n


def summarize(groups):
    out = {}
    for key, values in groups.items():
        out[key] = mean(values)
    return out


def main():
    print(fmt_row("rows", 5))
    groups = {"a": [1, 3], "d": []}
    print(summarize(groups))


main()
'''

FMT_PY = '''def fmt_row(name, value):
    return f"{name}: {value}"
'''

GROUPS = "{'a': [1, 3], 'd': []}"
MESSAGE = "division by zero"

PROGRAM = outline(
    "<module> py/main.py:27",
    "  main py/main.py:22",
    ("    fmt_row py/fmt.py:2", {"name": "'rows'", "value": 5}),
    "  main py/main.py:23",
    "  main py/main.py:24",
    "    summarize py/main.py:15",
    "    summarize py/main.py:16",
    "    summarize py/main.py:17",
    ("      mean py/main.py:9", {"values": "[1, 3]"}),
    ("      mean py/main.py:10", {"values": "[1, 3]", "total": 4}),
    ("        count py/main.py:5", {"values": "[1, 3]"}),
    ("      mean py/main.py:11", {"values": "[1, 3]", "total": 4, "n": 2}),
    "    summarize py/main.py:16",
    "    summarize py/main.py:17",
    ("      mean py/main.py:9", {"values": "[]"}),
    ("      mean py/main.py:10", {"values": "[]", "total": 0}),
    ("        count py/main.py:5", {"values": "[]"}),
    ("      mean py/main.py:11", {"values": "[]", "total": 0, "n": 0}),  # raises
)

CALLS = [
    call("<module>", "py/main.py:1", 0, 0),
    call("main", "py/main.py:21", 1, 1, MESSAGE, raised=True),
    call("fmt_row", "py/fmt.py:1", 2, 2, "'rows: 5'", name="'rows'", value="5"),
    call("summarize", "py/main.py:14", 2, 5, MESSAGE, raised=True, groups=GROUPS),
    call("mean", "py/main.py:8", 3, 8, "2.0", values="[1, 3]"),
    call("count", "py/main.py:4", 4, 10, "2", values="[1, 3]"),
    call("mean", "py/main.py:8", 3, 14, MESSAGE, raised=True, values="[]"),
    call("count", "py/main.py:4", 4, 16, "0", values="[]"),
]

SOURCES = {"/w/py/main.py": MAIN_PY, "/w/py/fmt.py": FMT_PY}

TRACEBACK = '''Traceback (most recent call last):
  File "/w/py/main.py", line 27, in <module>
    main()
  File "/w/py/main.py", line 24, in main
    print(summarize(groups))
  File "/w/py/main.py", line 17, in summarize
    out[key] = mean(values)
  File "/w/py/main.py", line 11, in mean
    return total / n
ZeroDivisionError: division by zero
'''


def python_program(**overrides) -> FakeTrace:
    kw = dict(sources=SOURCES, calls=CALLS, total_events=len(PROGRAM),
              events=[write("stdout", "rows: 5\n", 1, "py/main.py:22")])
    kw.update(overrides)
    return FakeTrace(PROGRAM, **kw)


def traceback_at_exit(**overrides) -> FakeTrace:
    """The same run with its traceback written to stderr at exit, after the
    failing frame is gone, as a recorder that keeps stderr writes has it."""
    kw = dict(sources=SOURCES, calls=CALLS, total_events=len(PROGRAM) + 1,
              events=[write("stdout", "rows: 5\n", 1, "py/main.py:22"),
                      write("stderr", TRACEBACK, len(PROGRAM))])
    kw.update(overrides)
    return FakeTrace(PROGRAM + [EXIT], **kw)


def section(text: str, head: str) -> list[str]:
    """The digest's section that starts with ``head``: its first line and the
    indented lines under it."""
    lines = text.splitlines()
    start = next(i for i, ln in enumerate(lines) if ln.startswith(head))
    out = [lines[start]]
    for ln in lines[start + 1:]:
        if not ln.startswith("  "):
            break
        out.append(ln)
    return out


MAIN_C = "int ratio(int n);\n\nint main(void) { return ratio(0); }\n"
LIB_C = "int ratio(int n) { return 10 / n; }\n"


def c_program(**overrides) -> FakeTrace:
    """A native C run where ``ratio(0)`` divides by zero, signalled as an
    error event inside ``ratio``'s outlined part, which the debugger places in
    lib.c at no line (DWARF line 0: compiler-generated code)."""
    kw = dict(language="c", sources={"/w/c/main.c": MAIN_C, "/w/c/lib.c": LIB_C},
              calls=[call("main", "c/main.c:3", 0, 0), call("ratio", "c/lib.c:1", 1, 1, n="0")],
              events=[write("error", "SIGFPE: integer divide by zero", 2)])
    kw.update(overrides)
    return FakeTrace(outline("main c/main.c:3", ("  ratio c/lib.c:1", {"n": 0}),
                             ("    ratio.part.0 c/lib.c:0", {"n": 0})), **kw)


def ratio_program(n: int) -> FakeTrace:
    """Python's ``print(ratio(n))``, ``ratio`` being the only line of lib.py:
    with n=0 it raises, uncaught; otherwise the run prints the result."""
    message = "integer division or modulo by zero" if n == 0 else None
    calls = [call("<module>", "py/app.py:1", 0, 0, message, raised=n == 0),
             call("ratio", "py/lib.py:1", 1, 1, message or str(10 // n), raised=n == 0, n=str(n))]
    events = [] if n == 0 else [write("stdout", f"{10 // n}\n", 1, "py/app.py:3")]
    return FakeTrace(outline("<module> py/app.py:3", ("  ratio py/lib.py:1", {"n": n})),
                     sources={"/w/py/app.py": f"from lib import ratio\n\nprint(ratio({n}))\n",
                              "/w/py/lib.py": "def ratio(n): return 10 // n\n"},
                     calls=calls, events=events)


# ---------------------------------------------------------------------------
# The failure
# ---------------------------------------------------------------------------


def test_an_uncaught_exception_is_reported_on_the_line_that_raised_it():
    # No error event and no stderr: the exception is only the Raw return of
    # mean, summarize and main.  The failure is the last line the raising
    # call of mean ran, with the stack and locals there.
    d = digest(python_program(), "Why does the program fail?", budget_tokens=8000)
    assert d.text.splitlines()[1] == (
        "overview: python · 2 source files · 8 calls · 18 events · failed")
    assert "outcome: FAILED — uncaught exception raised in mean: division by zero" in d.text
    assert section(d.text, "failure @ ") == [
        "failure @ py/main.py:11 in mean (ticks=17)",
        "  line: return total / n",
        "  stack: <module> (py/main.py:27) > main (py/main.py:24) > summarize (py/main.py:17)"
        " > mean (py/main.py:11)",
        "  locals: values=[] total=0 n=0"]
    assert "keeps no call tree" not in d.text


def test_the_raising_line_is_shown_when_it_is_its_file_s_only_line():
    d = digest(ratio_program(0), budget_tokens=8000)
    assert section(d.text, "failure @ ")[:2] == [
        "failure @ py/lib.py:1 in ratio (ticks=1)",
        "  line: def ratio(n): return 10 // n"]


def test_a_run_without_a_failure_has_no_failure_section():
    d = digest(ratio_program(5), budget_tokens=8000)
    assert d.text.splitlines()[1] == (
        "overview: python · 2 source files · 2 calls · 1 events · no failure signal")
    assert "outcome: completed; no error event and no stderr output" in d.text
    assert "failure @" not in d.text


def test_a_traceback_written_at_exit_is_placed_where_its_line_last_ran():
    # The traceback names main.py:11; it is written after the failing frame
    # is gone, so the stack, the locals and the moment are those of the
    # line's last run before the write, not of the write.
    d = digest(traceback_at_exit(), "why does it fail?", budget_tokens=8000)
    assert "outcome: FAILED — ZeroDivisionError: division by zero" in d.text
    assert section(d.text, "failure @ ") == [
        "failure @ py/main.py:11 in mean (ticks=17)",
        "  line: return total / n",
        "  stack: <module> (py/main.py:27) > main (py/main.py:24) > summarize (py/main.py:17)"
        " > mean (py/main.py:11)",
        "  locals: values=[] total=0 n=0"]


@pytest.mark.parametrize("unsupported", ["add_breakpoint", "stack_trace"])
def test_a_failure_the_recording_cannot_show_stays_on_the_line_the_traceback_names(unsupported):
    # Without a breakpoint the failing line cannot be reached; without a
    # stack nothing at the write can be read.  Either way the failure is the
    # traceback's line, at the write's moment, with no stack or locals from
    # a frame that is not the failing one.
    d = digest(traceback_at_exit(unsupported={unsupported}), "why?", budget_tokens=8000)
    assert section(d.text, "failure @ ") == [
        "failure @ py/main.py:11 in mean (ticks=18)",
        "  line: return total / n"]


def test_an_error_event_is_placed_in_the_deepest_frame_that_has_a_source_line():
    # The error names no location: the failure is where the trace stands at
    # the event, in the innermost frame with a file and a line.
    d = digest(c_program(), "why does it crash?", budget_tokens=8000)
    assert "outcome: FAILED — SIGFPE: integer divide by zero" in d.text
    assert section(d.text, "failure @ ") == [
        "failure @ c/lib.c:1 in ratio (ticks=2)",
        "  line: int ratio(int n) { return 10 / n; }",
        "  stack: main (c/main.c:3) > ratio (c/lib.c:1) > ratio.part.0 (c/lib.c:0)",
        "  locals: n=0"]


# ---------------------------------------------------------------------------
# goto_raise_point: where the walk over the raising call leaves the trace
# ---------------------------------------------------------------------------

#: A Rust function as the debugger names it; the call trace shows ``app::f``.
F_RAW = "app::f::h0123456789abcdef"
G_RAW = "app::g::h1111111111111111"


@pytest.mark.parametrize("steps, name, entry, raised_at", [
    # The body runs three lines and a nested call; its last line is the
    # recording's last step, where step_over moves AND reports the end.  The
    # frame is recognised by its stack, whatever the call trace calls it.
    pytest.param(outline("run py/app.rs:10", f"  {F_RAW} py/app.rs:2", f"  {F_RAW} py/app.rs:3",
                         f"    {G_RAW} py/app.rs:7", f"    {G_RAW} py/app.rs:8",
                         f"  {F_RAW} py/app.rs:4"),
                 "app::f", 1, 5, id="raises-on-the-recording-s-last-step"),
    # The exception returns to the caller, whose finally clause runs on.
    pytest.param(outline("run py/app.py:10", "  f py/app.py:2", "  f py/app.py:3",
                         "    g py/app.py:7", "    g py/app.py:8", "  f py/app.py:4",
                         "run py/app.py:11", "run py/app.py:12"),
                 "f", 1, 5, id="the-caller-runs-on"),
    # The caller's line after the raise is the recording's last step.
    pytest.param(outline("run py/app.py:10", "  f py/app.py:2", "  f py/app.py:4",
                         "run py/app.py:11"),
                 "f", 1, 2, id="the-caller-s-line-is-the-last-step"),
    # The module's code raises; an exit handler at the same depth is the
    # recording's last step.
    pytest.param(outline("<module> py/app.py:1", "<module> py/app.py:2", "  g py/app.py:7",
                         "<module> py/app.py:3", "flush py/log.py:5"),
                 "<module>", 0, 3, id="an-exit-handler-is-the-last-step"),
    # The caller retries; the recording ends inside the second call of f.
    pytest.param(outline("run py/app.py:10", "  f py/app.py:2", "  f py/app.py:4",
                         "run py/app.py:11", "run py/app.py:12", "  f py/app.py:2",
                         "  f py/app.py:3"),
                 "f", 1, 2, id="a-later-call-of-the-same-function"),
    # The recording ends where no stack can be read (the process is gone).
    pytest.param(outline("run py/app.py:10", "  f py/app.py:2", "  f py/app.py:4", NO_SOURCE),
                 "f", 1, 2, id="the-end-has-no-stack"),
])
def test_the_raise_point_is_the_last_line_the_raising_frame_ran(steps, name, entry, raised_at):
    trace = FakeTrace(steps)
    assert goto_raise_point(trace, CallFact(name, ticks=entry)) is True
    assert trace.ticks == raised_at


@pytest.mark.parametrize("entry", [None, 1], ids=["moment-unknown", "moment-not-a-source-step"])
def test_a_call_whose_moment_cannot_be_reached_has_no_raise_point(entry):
    trace = FakeTrace(outline("run py/app.py:10", NO_SOURCE, "  f py/app.py:2"))
    assert goto_raise_point(trace, CallFact("f", ticks=entry)) is False


# ---------------------------------------------------------------------------
# Events, output and calls
# ---------------------------------------------------------------------------


def test_each_event_keeps_its_text_source_line_and_moment():
    facts = collect_facts(python_program(events=[
        write("stdout", "rows: 5\n", 1, "py/main.py:22"),
        write("stderr", "warning: group 'd' is empty\n", 13)]))
    assert [(e.kind, e.text, e.path, e.line, e.ticks) for e in facts.events] == [
        ("stdout", "rows: 5\n", "/w/py/main.py", 22, 1),
        ("stderr", "warning: group 'd' is empty\n", "", 0, 13)]
    assert facts.stdout_lines == ["rows: 5"]
    assert facts.stderr_lines == ["warning: group 'd' is empty"]


# A write to stdout arrives as "stdout" (``Trace.EVENT_KINDS``) or under the
# trace format's own name for the kind, "Write" (README, "runtime_tracing
# events"), which the collector also reads in lower case; one to stderr as
# "stderr" or "WriteStderr".
@pytest.mark.parametrize("kind, stream", [
    ("stdout", "stdout"), ("Write", "stdout"), ("write", "stdout"),
    ("stderr", "stderr"), ("WriteStderr", "stderr")])
def test_a_write_is_program_output_or_stderr_by_its_kind(kind, stream):
    facts = collect_facts(python_program(events=[write(kind, "rows: 5\nmean: 2.0\n", 1)]))
    lines = {"stdout": facts.stdout_lines, "stderr": facts.stderr_lines}
    assert lines.pop(stream) == ["rows: 5", "mean: 2.0"]
    assert lines.popitem()[1] == []


@pytest.mark.parametrize("language, written, lines", [
    # An rr recording carries the write's newlines as the two characters \n.
    ("c", "rows: 5\\nmean: 2.0\\n", ["rows: 5", "mean: 2.0"]),
    # A Python program that prints a backslash and an n printed just that.
    ("python", "C:\\new\\table\n", ["C:\\new\\table"]),
])
def test_only_a_native_recording_s_literal_newlines_split_its_writes(language, written, lines):
    trace = FakeTrace(PROGRAM, language=language, events=[write("stdout", written, 1)])
    assert collect_facts(trace).stdout_lines == lines


def test_the_event_count_is_the_recording_s_own_else_the_events_read():
    assert collect_facts(python_program(total_events=118)).total_events == 118
    assert collect_facts(python_program(total_events=0)).total_events == 1


def test_stdout_falls_back_to_the_terminal_output():
    assert collect_facts(python_program(events=[], terminal="rows: 5\n")).stdout_lines == [
        "rows: 5"]
    # A recording that keeps neither has no output; the digest still builds.
    d = digest(python_program(events=[], unsupported={"terminal_output"}), budget_tokens=8000)
    assert "output: no stdout" in d.text
    assert "failure @ py/main.py:11 in mean (ticks=17)" in d.text


def test_the_call_trace_is_read_from_its_first_call():
    facts = collect_facts(python_program())
    assert [c.name for c in facts.calls] == [
        "<module>", "main", "fmt_row", "summarize", "mean", "count", "mean", "count"]
    # The trace reports no total, so the count is the calls read.
    assert facts.total_calls == 8
    assert facts.calls_note == ""


def test_a_recording_without_a_call_trace_says_so():
    d = digest(python_program(calls=[]), budget_tokens=8000)
    assert d.text.splitlines()[-1] == "next: calls: this recording carries no call trace"


def test_an_unreadable_call_trace_leaves_a_note_not_an_error():
    d = digest(python_program(unsupported={"calltrace"}), budget_tokens=8000)
    assert d.text.splitlines()[-1] == (
        "next: calls: call trace unavailable (calltrace() failed: not supported by this recording)")
    assert "output (stdout, 1 line):\n  rows: 5" in d.text


def test_a_native_call_chain_is_noted_as_the_stack_not_the_program_s_calls():
    d = digest(c_program(), budget_tokens=8000)
    assert d.text.splitlines()[-1].startswith(
        "next: get_failure_path(symptom={'kind':'error'}) · calls: this native recording keeps"
        " no call tree")


# ---------------------------------------------------------------------------
# The focus
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("ask", [{"focus": "function:mean"}, {"question": "why does mean fail?"}])
def test_a_function_focus_lists_its_calls_with_arguments_and_returns(ask):
    d = digest(python_program(), budget_tokens=8000, **ask)
    assert section(d.text, "focus ") == [
        "focus function mean: 2 hits",
        "  mean(values=[1, 3]) → 2.0  @ py/main.py:8 (ticks=8)",
        "  mean(values=[]) → division by zero  @ py/main.py:8 (ticks=14)"]


def test_a_line_focus_shows_the_values_each_time_the_line_ran():
    d = digest(python_program(), "what happens at main.py:10?", budget_tokens=8000)
    assert section(d.text, "focus ") == [
        "focus line main.py:10: 2 hits",
        "  values=[1, 3] total=4 n=2  @ py/main.py:10 (ticks=9)",
        "  values=[] total=0 n=0  @ py/main.py:10 (ticks=15)"]
    # A file named by the end of its path, not the first file recorded.
    d = digest(python_program(), focus="line:fmt.py:2", budget_tokens=8000)
    assert section(d.text, "focus ") == [
        "focus line fmt.py:2: 1 hit",
        "  name='rows' value=5  @ py/fmt.py:2 (ticks=2)"]


def test_a_variable_focus_finds_it_in_call_arguments_and_the_failure_s_locals():
    d = digest(python_program(), focus="variable:values", budget_tokens=8000)
    assert section(d.text, "focus ") == [
        "focus variable values: 5 hits",
        "  mean(values=[1, 3])  @ py/main.py:8 (ticks=8)",
        "  count(values=[1, 3])  @ py/main.py:4 (ticks=10)",
        "  mean(values=[])  @ py/main.py:8 (ticks=14)",
        "  count(values=[])  @ py/main.py:4 (ticks=16)",
        "  at the failure: values=[]  @ py/main.py:11 (ticks=17)"]


@pytest.mark.parametrize("focus, unsupported, note", [
    ("function:median", (), "no recorded call of this function"),
    ("line:main.py:18", (), "line never reached"),
    ("line:main.py:10", ("value_trace",),
     "value trace unavailable (value_trace() failed: not supported by this recording)"),
    ("variable:width", (), "not seen as a call argument or at the failure"),
])
def test_a_focus_with_nothing_to_show_says_why(focus, unsupported, note):
    d = digest(python_program(unsupported=unsupported), focus=focus, budget_tokens=8000)
    kind, _, target = focus.partition(":")
    assert section(d.text, "focus ") == [f"focus {kind} {target}: {note}"]


# ---------------------------------------------------------------------------
# digest(): its arguments are checked before the recording is read
# ---------------------------------------------------------------------------


class _Closed:
    """A trace whose daemon connection is gone: reading anything fails."""

    def __getattr__(self, name):
        raise ConnectionError("the daemon connection is closed")


@pytest.mark.parametrize("kwargs, refused", [
    ({"budget_tokens": 100}, "budget_tokens"), ({"focus": "fn:mean"}, "focus")])
def test_a_bad_budget_or_focus_is_refused_before_the_recording_is_read(kwargs, refused):
    with pytest.raises(ValueError, match=refused):
        digest(_Closed(), **kwargs)
