"""Unit tests for the recording digest builder's packing and ranking rules.

``build_digest`` is a pure function of the facts a collector gathered, so
these tests hand it facts as plain data. Nothing here stands in for the
trace: collection from real recordings is tested end to end through the
MCP server in ``src/backend-manager/tests/mcp_digest_test.rs``.

The facts below are shaped like a small Python program that fails with a
ZeroDivisionError in ``mean`` after ``summarize`` passed it an empty group,
with enough calls and output to overflow small budgets.
"""

from __future__ import annotations

import json

import pytest

from codetracer.digest import (
    MAX_BUDGET,
    MIN_BUDGET,
    CallFact,
    EventFact,
    FailureFact,
    Facts,
    FocusFact,
    build_digest,
    classify_intent,
    estimate_tokens,
    focus_from_question,
    parse_focus,
)

BUDGETS = (200, 500, 1500, 8000)


def failing_facts() -> Facts:
    calls = [CallFact("<module>", "/w/app.py", 1, 0)]
    calls.append(CallFact("main", "/w/app.py", 18, 1))
    calls.append(CallFact("load_rows", "/w/app.py", 5, 2, [("path", "'rows.csv'")], "[3 rows]"))
    for i in range(120):
        calls.append(CallFact("parse_row", "/w/app.py", 9, 3, [("row", f"'k{i},{i}'")],
                              f"('k{i}', {i})"))
    calls.append(CallFact("summarize", "/w/stats.py", 28, 2, [("groups", "[[1, 2], []]")]))
    calls.append(CallFact("mean", "/w/stats.py", 10, 3, [("values", "[1, 2]")], "1.5"))
    calls.append(CallFact("mean", "/w/stats.py", 10, 3, [("values", "[]")]))
    stdout = [f"row {i} ok" for i in range(40)]
    stderr = ["Traceback (most recent call last):",
              '  File "/w/app.py", line 22, in main',
              '  File "/w/stats.py", line 30, in summarize',
              '  File "/w/stats.py", line 14, in mean',
              "ZeroDivisionError: division by zero"]
    return Facts(
        language="python",
        source_files=["/w/app.py", "/w/stats.py"],
        total_events=45,
        total_calls=len(calls),
        calls=calls,
        events=[EventFact("stdout", s) for s in stdout]
        + [EventFact("stderr", "\n".join(stderr), "/w/stats.py", 14, 1180)],
        stdout_lines=stdout,
        stderr_lines=stderr,
        failure=FailureFact(
            message="ZeroDivisionError: division by zero",
            path="/w/stats.py", line=14, function="mean", ticks=1176,
            stack=[("mean", "/w/stats.py", 14), ("summarize", "/w/stats.py", 30),
                   ("main", "/w/app.py", 22)],
            locals=[("values", "[]"), ("total", "0"), ("n", "0")],
            source_line="    return total / n"),
    )


@pytest.mark.parametrize("budget", BUDGETS)
@pytest.mark.parametrize("fmt", ["text", "json"])
def test_digest_never_exceeds_its_budget(budget, fmt):
    d = build_digest(failing_facts(), "why did it crash?", budget, fmt)
    out = d.text if fmt == "text" else d.to_json()
    assert estimate_tokens(out) <= budget


@pytest.mark.parametrize("budget", BUDGETS)
def test_header_reports_the_tokens_actually_used(budget):
    d = build_digest(failing_facts(), None, budget)
    first = d.text.splitlines()[0]
    assert first == f"# Recording digest — budget {budget} tokens, used {estimate_tokens(d.text)}"
    doc = json.loads(d.to_json())
    assert doc["used"] == estimate_tokens(d.to_json())


def test_a_larger_budget_never_shows_less():
    sizes = [len(build_digest(failing_facts(), None, b).text) for b in BUDGETS]
    assert sizes == sorted(sizes)
    assert sizes[0] < sizes[-1]


@pytest.mark.parametrize("bad", [MIN_BUDGET - 1, MAX_BUDGET + 1, 0, -5, "1500", 1500.0, True])
def test_out_of_range_budgets_are_refused_not_clamped(bad):
    with pytest.raises(ValueError, match="budget_tokens"):
        build_digest(failing_facts(), None, bad)


def test_same_input_gives_the_same_bytes():
    a = build_digest(failing_facts(), "why?", 700)
    b = build_digest(failing_facts(), "why?", 700)
    assert a.text == b.text and a.to_json() == b.to_json()


def test_failure_question_leads_with_the_failure():
    d = build_digest(failing_facts(), "Why does the program crash?", 1500)
    names = [s["name"] for s in d.sections]
    assert names[:3] == ["overview", "outcome", "failure"]
    assert "stats.py:14 in mean (ticks=1176)" in d.text
    # Outermost frame first, like a traceback.
    assert "main (/w/app.py:22) > summarize (/w/stats.py:30) > mean (/w/stats.py:14)" in d.text
    assert "n=0" in d.text


def test_flow_question_leads_with_calls_and_output_question_with_output():
    flow = [s["name"] for s in build_digest(failing_facts(), "Which functions are called?", 1500).sections]
    out = [s["name"] for s in build_digest(failing_facts(), "What does it print to stdout?", 1500).sections]
    assert flow.index("calls") < flow.index("outcome")
    assert out.index("output") < out.index("failure")


def test_repeated_sibling_calls_are_collapsed():
    d = build_digest(failing_facts(), "what calls ran?", 1500)
    assert "parse_row ×120" in d.text
    assert d.text.count("parse_row") <= 3


def test_small_budget_keeps_the_failure_and_lists_what_it_dropped():
    f = failing_facts()
    # Many long-named top-level calls, as a Rust test binary has, so that
    # the lower-priority sections cannot all fit in the smallest budget.
    f.calls = [CallFact(f"crate::tests::case_{i}_checks_a_long_descriptive_property", "/w/lib.rs", 10 + i, 0)
               for i in range(40)] + f.calls
    d = build_digest(f, "why did it fail?", MIN_BUDGET)
    assert "FAILED — ZeroDivisionError" in d.text
    assert "get_failure_path" in d.text
    assert "omitted:" in d.text
    dropped = [o["name"] for o in d.omitted if o["reason"] == "budget"]
    assert dropped and "outcome" not in dropped
    for name in dropped:
        assert name in d.text.splitlines()[-1]


def test_a_recording_without_failure_says_so_and_has_no_failure_section():
    f = failing_facts()
    f.failure = None
    f.stderr_lines = []
    d = build_digest(f, None, 1500)
    assert d.intent == "flow"
    assert "no failure signal" in d.text
    assert all(s["name"] != "failure" for s in d.sections)
    assert "FAILED" not in d.text


def test_focus_function_lists_its_calls_with_arguments_and_returns():
    f = failing_facts()
    hits = [c for c in f.calls if c.name == "mean"]
    f.focus = FocusFact("function", "mean", total=len(hits), entries=[
        {"text": "mean(values=[1, 2]) → 1.5", "path": "/w/stats.py", "line": 10},
        {"text": "mean(values=[])", "path": "/w/stats.py", "line": 10}])
    d = build_digest(f, "what values did mean receive?", 1500)
    assert d.sections[1]["name"] == "focus"
    assert "focus function mean: 2 hits" in d.text
    assert "mean(values=[])" in d.text


def test_long_values_are_elided():
    f = failing_facts()
    f.failure.locals = [("blob", "x" * 500)]
    d = build_digest(f, "why?", 8000)
    assert "x" * 200 not in d.text
    assert "…" in d.text


def test_intent_and_focus_from_the_question():
    assert classify_intent("why does it crash", False) == "failure"
    assert classify_intent(None, True) == "failure"
    assert classify_intent(None, False) == "flow"
    assert classify_intent("what is printed", True) == "output"
    names = ["<module>", "main", "stats.mean", "summarize"]
    assert focus_from_question("why does summarize fail", names, []) == ("function", "summarize")
    assert focus_from_question("is mean wrong?", names, []) == ("function", "stats.mean")
    assert focus_from_question("what happens at stats.py:14", names, ["/w/stats.py"]) == ("line", "stats.py:14")
    assert focus_from_question("nothing here", names, []) is None


@pytest.mark.parametrize("bad", ["mean", "fn:mean", "line:stats.py", "variable:"])
def test_malformed_focus_is_refused(bad):
    with pytest.raises(ValueError, match="focus"):
        parse_focus(bad)


def test_a_write_with_a_strong_marker_is_a_failure_when_no_stream_is_named():
    """An rr recording reports every write as stdout, the failed assertion
    included: the assertion text is still the failure signal."""
    from codetracer.digest import failure_signal
    report = EventFact("stdout", "report at 2023-11-14 22:13\n", ticks=55666)
    abort = EventFact("stdout", "main: /w/main.c:26: mean: Assertion `n > 0' failed.\n", ticks=61235)
    assert failure_signal(Facts(events=[report, abort])) is abort
    # A program that merely prints the word "Error" on stdout has not failed.
    assert failure_signal(Facts(events=[EventFact("stdout", "Error: 0 rows skipped\n")])) is None


def test_a_native_call_chain_is_a_stack_not_a_call_tree():
    from codetracer.digest import is_stack_only
    chain = [CallFact("main", depth=3), CallFact("summarize", depth=4), CallFact("mean", depth=5)]
    assert is_stack_only(chain, "c")
    assert is_stack_only(chain[:1], "rust")
    assert not is_stack_only(chain, "python")
    siblings = [CallFact("main", depth=0), CallFact("a", depth=1), CallFact("b", depth=1)]
    assert not is_stack_only(siblings, "c")


def test_a_native_nim_frame_is_named_as_the_proc_is_written():
    # LLDB names a Nim proc by module and parameter types; Rust and C names
    # have no parameter list and keep their path.
    from codetracer.digest import display_name
    assert display_name("main::summarize(seq[string])") == "summarize"
    assert display_name("system::reportUnhandledError(ref<system::Exception>)") == "reportUnhandledError"
    assert display_name("main::parse_row::h0123456789abcdef") == "main::parse_row"
    assert display_name("mean") == "mean"


class _RaisedThroughTheRuntime:
    """A trace stopped where a Nim assertion's exception is raised: the
    program's frame (``mean`` at main.nim:25) is under the runtime's frames
    that raise it, as an rr replay of a Nim program shows it."""

    def __init__(self):
        from types import SimpleNamespace as NS
        self.NS = NS
        self.depth = 0  # frames left above `mean`
        self.ticks = 0

    def _frames(self):
        NS = self.NS
        frames = [NS(function_name="main::mean(seq[float])",
                     location=NS(path="/w/main.nim", line=25)),
                  NS(function_name="main::summarize(seq[string])",
                     location=NS(path="/w/main.nim", line=30))]
        runtime = [NS(function_name="sysFatal", location=NS(path="/lib/system/fatal.nim", line=62)),
                   NS(function_name="raiseAssert", location=NS(path="/lib/std/assertions.nim", line=40)),
                   NS(function_name="failedAssertImpl", location=NS(path="/lib/std/assertions.nim", line=45))]
        return runtime[3 - self.depth:] + frames if self.depth else frames

    def add_breakpoint(self, path, line):
        return 1

    def remove_breakpoint(self, bp):
        pass

    def goto_ticks(self, ticks):
        self.ticks = ticks

    def continue_reverse(self):
        # The breakpoint on main.nim:25 stops in the runtime the line calls.
        self.depth = 3
        self.ticks = 500

    @property
    def location(self):
        return self.NS(path="/w/main.nim", line=25)

    def stack_trace(self):
        return self._frames()

    def reverse_step_out(self):
        self.depth -= 1
        self.ticks -= 1

    def locals(self, depth=1, count_budget=200):
        name = "n" if self.depth == 0 else "message"
        return [self.NS(name=name, value="0", children=[])]

    def read_source(self, path):
        return "\n".join(f"line {i}" for i in range(1, 40))


def test_a_failure_named_in_the_program_is_reported_at_its_frame_not_the_runtime_s():
    from codetracer.digest import _collect_failure
    message = "Error: unhandled exception: main.nim(25, 3) `n > 0` [AssertionDefect]"
    facts = Facts(language="nim", source_files=["/w/main.nim", "/lib/system/fatal.nim"],
                  events=[EventFact("stderr", message, ticks=900)], stderr_lines=[message])
    fl = _collect_failure(_RaisedThroughTheRuntime(), facts)
    assert (fl.path, fl.line, fl.function) == ("/w/main.nim", 25, "mean")
    assert fl.locals == [("n", "0")]
    assert [f[0] for f in fl.stack] == ["mean", "summarize"]


def test_the_failure_is_the_write_that_carries_the_error_not_the_traceback_above_it():
    # Nim writes its traceback to stderr a line at a time, the runtime's
    # frames last, and then the error line, which names the failing line.
    from codetracer.digest import failure_signal
    lines = ["/w/main.nim(30) summarize", "/w/main.nim(25) mean",
             "/lib/system/fatal.nim(62) sysFatal",
             "Error: unhandled exception: main.nim(25, 3) `n > 0` [AssertionDefect]"]
    facts = Facts(language="nim", events=[EventFact("stderr", ln) for ln in lines], stderr_lines=lines)
    assert failure_signal(facts).text == lines[-1]


def test_a_traceback_s_failure_is_placed_in_the_program_before_the_runtime():
    # A native Nim recording lists the program's sources before the runtime's,
    # and its traceback names both; the failure is the program's innermost
    # frame, not the runtime's that raised it.
    from codetracer.digest import _collect_failure
    trace = _RaisedThroughTheRuntime()
    tb = ("Traceback (most recent call last)\n/w/main.nim(30) summarize\n/w/main.nim(25) mean\n"
          "/lib/system/fatal.nim(62) sysFatal\n")
    facts = Facts(language="nim", source_files=["/w/main.nim", "/lib/system/fatal.nim"],
                  events=[EventFact("stderr", tb, ticks=900)], stderr_lines=tb.splitlines())
    fl = _collect_failure(trace, facts)
    assert (fl.path, fl.line, fl.function) == ("/w/main.nim", 25, "mean")
